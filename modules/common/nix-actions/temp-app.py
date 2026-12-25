#!/usr/bin/env python3
"""Nix Actions -> Temp app: run a package without installing it.

    noid-temp-app start [--json] NAME   fetch it and start it
    noid-temp-app list                  the ones that are running, as JSON
    noid-temp-app stop UNIT
    noid-temp-app host JSON             the main process of each one's systemd unit
"""
import configparser
import contextlib
import difflib
import glob
import json
import os
import re
import shlex
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

SETTINGS = json.loads(r"""@settings@""")  # nix, nixpkgs, expression, systemdRun, systemctl, bash, terminal [...]
NIX = [SETTINGS["nix"], "--extra-experimental-features", "nix-command flakes"]
UNIT_PREFIX = "noid-temp-"


class Problem(Exception):
    def __init__(self, heading, body="", suggestions=(), missing=False):
        super().__init__(heading)
        self.heading, self.body, self.suggestions, self.missing = heading, body, list(suggestions), missing


def nix(command, name, *args):
    return subprocess.run(
        [*NIX, command, "--impure", "--file", SETTINGS["expression"],
         "--argstr", "nixpkgs", SETTINGS["nixpkgs"], "--argstr", "name", name, *args],
        capture_output=True, text=True)


def reason(stderr):
    """What went wrong, in plain words where the cause is a known one."""
    known = [
        ("marked as insecure", "It has known security holes, so it is blocked."),
        ("marked as broken", "It is marked as broken at the moment."),
        ("is not available on the requested hostPlatform", "It does not work on this kind of computer."),
        ("No space left on device", "The drive is full. Run Clean up first."),
        ("Could not resolve host", "It could not be downloaded. Check the internet connection."),
        ("Couldn't connect to server", "It could not be downloaded. Check the internet connection."),
        ("unable to download", "It could not be downloaded. Check the internet connection."),
        ("hash mismatch in fixed-output", "Its download has changed since it was packaged, so it cannot be used right now."),
    ]
    for sign, text in known:
        if sign in stderr:
            return text
    errors = [line.split("error:", 1)[1].strip() for line in stderr.splitlines() if "error:" in line]
    return next((e for e in reversed(errors) if e), stderr.strip()[-300:])


def look_up(name):
    name = name.strip()
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.+' -]*", name):
        raise Problem("That cannot be a package name", "Type a name such as gimp or vlc.")
    result = nix("eval", name, "--json", "info")
    if result.returncode != 0:
        raise Problem(f"{name} cannot be used", reason(result.stderr))
    info = json.loads(result.stdout)
    if info["attr"] is None:
        wanted = name.lower().replace(" ", "-")
        close = [c for c in difflib.get_close_matches(wanted, info["names"], n=30, cutoff=0.7) if c != name]
        close.sort(key=lambda c: sorted(c) != sorted(wanted))  # swapped letters are the usual typo
        raise Problem(f"There is no package called {name}",
                      "Nix search shows every package and its exact name.", close[:3], missing=True)
    return info


def fetch(info):
    result = nix("build", info["attr"], "--no-link", "--print-out-paths", "package")
    if result.returncode != 0:
        raise Problem(f"{info['name']} could not be fetched", reason(result.stderr))
    return result.stdout.split()


def desktop_entries(outputs):
    for path in sorted(p for out in outputs for p in glob.glob(f"{out}/share/applications/*.desktop")):
        parser = configparser.ConfigParser(interpolation=None, strict=False, delimiters=("=",))
        parser.optionxform = str
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                parser.read_file(f)
            entry = dict(parser["Desktop Entry"])
        except (OSError, configparser.Error, KeyError):
            continue
        if (entry.get("Type", "Application") == "Application" and entry.get("Exec")
                and "true" not in (entry.get("NoDisplay", "").lower(), entry.get("Hidden", "").lower())):
            yield path, entry


def find_program(info, outputs):
    """-> (name, commands): what to start, and what to start instead if that shows no window"""
    folders = [f"{out}/bin" for out in outputs if os.path.isdir(f"{out}/bin")]

    def in_package(program):
        return next((f"{d}/{program}" for d in folders if os.access(f"{d}/{program}", os.X_OK)), None)

    main = info["mainProgram"] or info["name"]
    entries = []
    for path, entry in desktop_entries(outputs):
        try:
            words = [w.replace("%%", "%") for w in shlex.split(entry["Exec"]) if not re.fullmatch(r"%[A-Za-z]", w)]
        except ValueError:
            continue
        command = words and (words[0] if words[0].startswith("/") else in_package(words[0]))
        if command:
            stem = os.path.basename(path).removesuffix(".desktop").lower()
            rank = (os.path.basename(command) != main, not stem.endswith(info["name"].lower()))
            entries.append((rank, path, entry, [command, *words[1:]]))
    if entries:
        _, _, entry, command = min(entries, key=lambda e: e[:2])
        if entry.get("Terminal", "").lower() == "true":
            command = terminal_command(info["name"], command, folders)
        return entry.get("Name") or info["name"], [command]

    programs = sorted({p for d in folders for p in os.listdir(d) if not p.startswith(".")})
    if not programs:
        raise Problem(f"{info['name']} is not a program", "There is nothing in it that can be started.")
    program = main if main in programs else programs[0] if len(programs) == 1 else None
    if not program:
        return info["name"], [terminal_command(info["name"], [], folders)]
    # Without a menu entry nothing tells whether it opens a window or belongs in a terminal.
    command = [in_package(program)]
    return info["name"], [command, terminal_command(info["name"], command, folders)]


def terminal_command(name, command, folders):
    programs = sorted({p for d in folders for p in os.listdir(d) if not p.startswith(".")})
    shown = ", ".join(programs[:12]) + (", ..." if len(programs) > 12 else "")
    # A terminal that is already open may run this, with its own environment.
    path = f"export PATH={shlex.quote(':'.join(folders))}:\"$PATH\""
    script = [
        path,
        *([shlex.join(command)] if command else []),
        f"echo; echo {shlex.quote(f'Temporary shell with {name}. What you can type here: {shown}')}",
        "echo 'Close this window when you are done. Nothing was installed.'; echo",
        # Once more after the start-up files, which may set PATH from scratch.
        f"exec {shlex.quote(SETTINGS['bash'])} --rcfile <(echo '[ -f ~/.bashrc ] && . ~/.bashrc'; echo {shlex.quote(path)}) -i"]
    return [*SETTINGS["terminal"], SETTINGS["bash"], "-c", "\n".join(script)]


def start(name, say):
    say(state="looking", name=name)
    info = look_up(name)
    say(state="fetching", name=info["name"], version=info["version"])
    outputs = fetch(info)
    title, commands = find_program(info, outputs)
    slug = re.sub(r"[^a-z0-9]+", "-", info["name"].lower()).strip("-")
    unit = f"{UNIT_PREFIX}{slug}-{os.getpid()}"
    screen = [f"--setenv={v}" for v in ("WAYLAND_DISPLAY", "DISPLAY", "XAUTHORITY") if os.environ.get(v)]
    result = subprocess.run(
        [SETTINGS["systemdRun"], "--user", "--quiet", "--collect", f"--unit={unit}", f"--description={title}",
         "--service-type=exec", f"--property=RuntimeDirectory={unit}", "--property=TimeoutStopSec=10",
         "--expand-environment=no", *screen,
         "--", os.path.realpath(__file__), "host", json.dumps({"commands": commands, "outputs": outputs})],
        capture_output=True, text=True)
    if result.returncode != 0:
        raise Problem(f"{title} could not be started", result.stderr.strip()[-300:])
    say(state="started", name=title, unit=f"{unit}.service")


def running():
    result = subprocess.run([SETTINGS["systemctl"], "--user", "list-units", "--output=json", "--state=active",
                             f"{UNIT_PREFIX}*"], capture_output=True, text=True)
    return [{"unit": u["unit"], "name": u["description"]} for u in json.loads(result.stdout or "[]")]


# The host sits between the program and the desktop: a relay for the Wayland connection that
# passes everything on unchanged and reads just enough of the program's requests to know how
# many windows it has open. No desktop tells other programs that, each has its own private way.
class Client:
    """The windows of one connection. A window is an xdg_toplevel, which is made in steps:
    wl_registry.bind -> xdg_wm_base.get_xdg_surface -> xdg_surface.get_toplevel."""

    DISPLAY, REGISTRY, WM_BASE, SURFACE, TOPLEVEL = range(5)

    def __init__(self):
        self.objects = {1: self.DISPLAY}
        self.pending = b""

    @property
    def windows(self):
        return sum(kind == self.TOPLEVEL for kind in list(self.objects.values()))

    def feed(self, data):
        data = self.pending + data
        at = 0
        while len(data) - at >= 8:
            sender, word = struct.unpack_from("=II", data, at)
            size, opcode = word >> 16, word & 0xffff
            if size < 8 or len(data) - at < size:
                break
            if sender in self.objects:
                self.request(sender, opcode, data[at + 8:at + size])
            at += size
        self.pending = data[at:]

    def request(self, sender, opcode, body):
        kind = self.objects[sender]
        if kind == self.DISPLAY:
            if opcode == 1:  # get_registry(new id)
                self.objects[struct.unpack_from("=I", body)[0]] = self.REGISTRY
        elif kind == self.REGISTRY:
            # bind(name, interface as length + text, version, new id)
            if opcode == 0 and body[8:20] == b"xdg_wm_base\0":
                self.objects[struct.unpack_from("=I", body, len(body) - 4)[0]] = self.WM_BASE
        elif opcode == 0:  # destroy, for the other three
            del self.objects[sender]
        elif (kind, opcode) in ((self.WM_BASE, 2), (self.SURFACE, 1)):
            self.objects[struct.unpack_from("=I", body)[0]] = kind + 1


class Relay:
    def __init__(self):
        runtime = os.environ["XDG_RUNTIME_DIR"]
        self.desktop = os.path.join(runtime, os.environ["WAYLAND_DISPLAY"])  # may be a full path
        path = os.path.join(os.environ["RUNTIME_DIRECTORY"], "wayland")  # systemd removes the folder
        self.name = os.path.relpath(path, runtime)
        self.clients = []
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(path)
        self.server.listen(64)
        threading.Thread(target=self.accept, daemon=True).start()

    @property
    def windows(self):
        return sum(client.windows for client in list(self.clients))

    def accept(self):
        while True:
            program, _ = self.server.accept()
            desktop = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                desktop.connect(self.desktop)
            except OSError:
                program.close()
                continue
            client = Client()
            self.clients.append(client)
            threading.Thread(target=self.pump, args=(program, desktop, client), daemon=True).start()
            threading.Thread(target=self.pump, args=(desktop, program, None), daemon=True).start()

    def pump(self, source, target, client):
        try:
            while True:
                data, files, _, _ = socket.recv_fds(source, 1 << 16, 253)
                if not data:
                    break
                if client:
                    client.feed(data)
                try:
                    sent = socket.send_fds(target, [data], files)
                finally:
                    for file in files:
                        os.close(file)
                target.sendall(data[sent:])
        except OSError:
            pass
        for end in (source, target):
            with contextlib.suppress(OSError):
                end.shutdown(socket.SHUT_RDWR)
        if client:
            self.clients.remove(client)


def x11_windows(processes):
    """How many windows the processes have on the X server: for programs without Wayland."""
    if not os.environ.get("DISPLAY"):
        return 0
    from Xlib import X, display, error
    from Xlib.ext import res
    count = 0
    try:
        server = display.Display()
        root = server.screen().root
        listed = root.get_full_property(server.intern_atom("_NET_CLIENT_LIST"), X.AnyPropertyType)
        for window in listed.value if listed else ():
            answer = server.res_query_client_ids([{"client": window, "mask": res.LocalClientPIDMask}])
            count += any(process in processes for entry in answer.ids for process in entry.value)
        server.close()
    except (error.DisplayError, error.XError, OSError, AttributeError):
        pass
    return count


class Group:
    """Everything the program started: its systemd unit's control group."""

    def __init__(self):
        with open("/proc/self/cgroup", encoding="utf-8") as f:
            path = next(line.strip()[3:] for line in f if line.startswith("0::"))
        self.folder = "/sys/fs/cgroup" + path
        self.used, self.at = self.cpu_time(), time.monotonic()

    def processes(self):
        found = set()
        for folder, _, _ in os.walk(self.folder):
            with contextlib.suppress(OSError), open(f"{folder}/cgroup.procs", encoding="utf-8") as f:
                found |= {int(line) for line in f}
        return found - {os.getpid()}

    def end(self):
        for number in (signal.SIGTERM, signal.SIGKILL):
            for process in self.processes():
                with contextlib.suppress(OSError):
                    os.kill(process, number)
            time.sleep(0.5)

    def cpu_time(self):
        with contextlib.suppress(OSError), open(f"{self.folder}/cpu.stat", encoding="utf-8") as f:
            return int(f.readline().split()[1]) / 1e6
        return 0.0

    def load(self):
        """The share of one processor used since the last call."""
        used, at = self.cpu_time(), time.monotonic()
        share = (used - self.used) / max(at - self.at, 0.1)
        self.used, self.at = used, at
        return share


def host(job):
    """Runs the program until its last window is closed. When this returns, systemd ends
    whatever is still running in the unit."""
    environment = dict(os.environ)
    for variable, folder in (("PATH", "bin"), ("XDG_DATA_DIRS", "share")):
        environment[variable] = ":".join([f"{out}/{folder}" for out in job["outputs"]]
                                         + [environment[variable]] * (variable in environment))
    relay = Relay() if os.environ.get("WAYLAND_DISPLAY") else None
    if relay:
        environment["WAYLAND_DISPLAY"] = relay.name
    group = Group()
    commands = job["commands"]
    while commands:
        program = subprocess.Popen(commands.pop(0), env=environment, stdin=subprocess.DEVNULL)
        if watch(program, group, relay, patience=4 if commands else None):
            return
        group.end()


def watch(program, group, relay, patience):
    """-> True once its windows were closed or it ended, False if it showed none within `patience` seconds."""
    had_window = False
    without = quiet = 0
    while True:
        time.sleep(1)
        left = program.poll() is not None
        processes = group.processes()
        busy = group.load() > 0.1
        if not left or processes:
            # Asking the X server starts it if nothing uses it yet, so only when there is no Wayland window.
            if (relay and relay.windows) or (without >= 1 and x11_windows(processes)):
                had_window = True
                without = quiet = 0
                continue
        elif had_window or patience is None:
            return True
        without += 1
        quiet = 0 if busy else quiet + 1
        if patience and not had_window and (without > patience or not processes):
            return False
        # A loading screen that closes before the real window opens also looks like this, so a
        # busy program gets more time. A command that only starts the real program and leaves
        # gets a while to show a window; one that stays without any (a tray icon) is left alone.
        if had_window and (quiet >= 8 or without >= 90):
            return True
        if not had_window and left and without >= 60:
            return True


def main(argv):
    command = argv[1] if len(argv) > 1 else ""
    if command == "list":
        print(json.dumps(running()))
        return 0
    if command == "stop" and len(argv) == 3 and argv[2].startswith(UNIT_PREFIX):
        return subprocess.run([SETTINGS["systemctl"], "--user", "stop", argv[2]]).returncode
    if command == "host" and len(argv) == 3:
        host(json.loads(argv[2]))
        return 0
    if command != "start" or len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2

    as_json = argv[2] == "--json"
    texts = {"looking": "Looking for {name}...", "fetching": "Getting {name} {version} ready...",
             "started": "{name} is starting. Everything it started ends when you close it."}

    def say(**status):
        with contextlib.suppress(BrokenPipeError):  # the Nix Actions window was closed: go on without it
            print(json.dumps(status) if as_json else texts[status["state"]].format(**status), flush=True)

    try:
        start(" ".join(argv[3 if as_json else 2:]), say)
    except Problem as e:
        if as_json:
            print(json.dumps({"state": "failed", "heading": e.heading, "body": e.body,
                              "suggestions": e.suggestions, "missing": e.missing}))
        else:
            print("\n".join(filter(None, [e.heading + ".", e.body,
                                          e.suggestions and "Did you mean " + ", ".join(e.suggestions) + "?"])),
                  file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
