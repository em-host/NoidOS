#!/usr/bin/env python3
"""Copies chosen folders to another drive (noid-backup.service, on every start of the computer).

    noid-backup run
    noid-backup show                             the settings and how the last backup went, as JSON
    noid-backup check-target FOLDER              what is to know before putting backups there, as JSON
    noid-backup set-target FOLDER [--new]        --new: next to a backup that is already there
    noid-backup add FOLDER... | remove FOLDER    (these three write hosts/backup.nix)
"""
import contextlib
import datetime
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile

SETTINGS = json.loads(r"""@settings@""")  # applied, rsync, findmnt, lsblk, systemctl, notifySend, nix, git, flakeDir
FLAKE = os.path.expanduser(SETTINGS["flakeDir"])
FILE = os.path.join(FLAKE, "hosts", "backup.nix")
STATE = os.environ.get("STATE_DIRECTORY", "/var/lib/noid-backup")
STATUS = os.path.join(STATE, "status.json")
PROBLEMS = os.path.join(STATE, "problems.txt")
UNIT = "noid-backup.service"
NAME = "Noid-OS Backup"
MARKER = ".noid-backup"  # tells the backup folder from the empty one left when its drive is not connected
LATEST, OLDER = "Latest", "Older versions"
STAMP = "%Y-%m-%d %H.%M"
WARN_AFTER = datetime.timedelta(days=14)
SYSTEM_FOLDERS = ("/bin", "/boot", "/dev", "/etc", "/nix", "/proc", "/run", "/sys", "/tmp", "/usr", "/var")
USUAL = ("Desktop", "Documents", "Pictures", "Music", "Videos", "Universal Wine Saves", "NixOS")


class Problem(Exception):
    pass


def now():
    return datetime.datetime.now().replace(microsecond=0)


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def inside(path, folder):
    return path == folder or path.startswith(folder.rstrip("/") + "/")


class DriveFull(Exception):
    def __init__(self, copied):
        super().__init__()
        self.copied = copied  # files that did fit before that


def write_status(**status):
    handle, tmp = tempfile.mkstemp(dir=STATE)
    with os.fdopen(handle, "w", encoding="utf-8") as f:
        json.dump(status, f)
    os.chmod(tmp, 0o644)
    os.replace(tmp, STATUS)


def file_system_flags(target):
    """What rsync has to leave out because the drive cannot store it (FAT and exFAT mostly)."""
    flags = []
    with tempfile.TemporaryDirectory(dir=target, prefix=".test-") as folder:
        path = os.path.join(folder, "file")
        open(path, "w").close()
        with contextlib.suppress(OSError):
            os.chmod(path, 0o640)
        if stat.S_IMODE(os.stat(path).st_mode) == 0o640:
            flags += ["--perms", "--chmod=u+rwX"]  # so old versions can always be deleted again
        try:
            os.symlink("file", os.path.join(folder, "link"))
            flags.append("--links")
        except OSError:
            pass
        os.utime(path, (1000000001, 1000000001))
        if os.stat(path).st_mtime != 1000000001:
            flags.append("--modify-window=2")
    return flags


def foreign_mounts(folder):
    """Below the folder: network shares, cloud drives and other things that are not on a drive of this computer."""
    result = subprocess.run([SETTINGS["findmnt"], "--json", "--list", "--output", "TARGET,FSTYPE"],
                            capture_output=True, text=True)
    local = {"ext2", "ext3", "ext4", "btrfs", "xfs", "f2fs", "bcachefs", "zfs", "ntfs", "ntfs3", "fuseblk", "exfat", "vfat"}
    mounts = json.loads(result.stdout or '{"filesystems": []}')["filesystems"]
    return [m["target"] for m in mounts
            if m["target"] != folder and inside(m["target"], folder) and m["fstype"] not in local]


def anchored(path, folder):
    """An rsync pattern for exactly this path below the folder."""
    return "/" + re.sub(r"([*?\[\\])", r"\\\1", os.path.relpath(path, folder)) + "/"


def explain(line, target):
    """-> "file: reason" for one of rsync's error lines, or None"""
    found = re.search(r'"(/.+)"[^"]*: (.+) \(\d+\)$', line)
    if not found:
        return None
    path, why = found.groups()
    if "mkstemp" in line:  # names its temporary file: .<name>.<six letters>
        folder, name = os.path.split(path)
        path = os.path.join(folder, re.sub(r"^\.(.+)\.\w{6}$", r"\1", name))
    path = path.removeprefix(os.path.join(target, LATEST))
    if re.search(r'mkstemp|mkdir', line) and re.search(r'[\\:*?"<>|]|[ .]$', os.path.basename(path)):
        return f"{path}: its name is not allowed on the backup drive"
    reasons = {"Permission denied": "it belongs to another user or to the system",
               "File name too long": "its name is too long for the backup drive",
               "File too large": "it is too big for the backup drive (FAT32 only holds files up to 4 GB)",
               "Input/output error": "it cannot be read: the file or the drive is damaged"}
    return f"{path}: {reasons.get(why, why)}"


def copy(folder, target, older, flags, exclude, progress):
    """-> (files copied, lines about files that could not be)"""
    destination = target + "/" + LATEST + folder
    os.makedirs(destination, exist_ok=True)
    skip = [anchored(path, folder) for path in foreign_mounts(folder) + ([target] if inside(target, folder) else [])]
    with tempfile.TemporaryFile() as errors:
        process = subprocess.Popen(
            [SETTINGS["rsync"], "--recursive", "--times", *flags, "--delete", "--backup", f"--backup-dir={older}{folder}",
             "--no-inc-recursive", "--no-human-readable", "--info=progress2,nonreg0",
             *(f"--exclude={pattern}" for pattern in [*skip, *exclude]), folder.rstrip("/") + "/", destination + "/"],
            stdout=subprocess.PIPE, stderr=errors, env={**os.environ, "LC_ALL": "C.UTF-8"})
        output = b""
        while chunk := os.read(process.stdout.fileno(), 4096):
            output = (output + chunk)[-8192:]
            percent = re.findall(rb"(\d+)%", chunk)
            if percent:
                progress(int(percent[-1]))
        code = process.wait()
        errors.seek(0)
        messages = errors.read().decode(errors="replace").splitlines()
    copied = int(max(re.findall(rb"\(xfr#(\d+)", output), key=int, default=0))
    if any("No space left on device" in m or "Disk quota exceeded" in m for m in messages):
        raise DriveFull(copied)
    if code not in (0, 23, 24):  # 23: some files could not be copied, 24: some were deleted meanwhile
        raise Problem("\n".join(messages[-5:]) or f"rsync stopped with code {code}")
    problems = [explain(m, target) for m in messages] if code == 23 else []
    return copied, [p for p in problems if p]


def older_versions(target):
    """The dated folders, oldest first."""
    folder = os.path.join(target, OLDER)
    found = []
    for name in os.listdir(folder) if os.path.isdir(folder) else ():
        with contextlib.suppress(ValueError):
            found.append((datetime.datetime.strptime(name, STAMP), os.path.join(folder, name)))
    return sorted(found)


def back_up(config, progress):
    target, started = config["target"], now()
    if not os.path.isfile(os.path.join(target, MARKER)):
        raise Problem(f"The backup drive is not connected (there is no {target}).")
    flags = file_system_flags(target)
    older = os.path.join(target, OLDER, started.strftime(STAMP))
    for made, path in older_versions(target):
        if made < started - datetime.timedelta(days=config["keepDays"]):
            shutil.rmtree(path, ignore_errors=True)

    copied, problems = 0, []
    for folder in config["folders"]:
        latest = target + "/" + LATEST + folder
        # An empty or missing folder is usually a drive that is not connected, not a wish to delete the copy.
        if not os.path.isdir(folder):
            problems.append(f"{folder}: it is not there at the moment")
            continue
        if not os.listdir(folder) and os.path.isdir(latest) and os.listdir(latest):
            problems.append(f"{folder}: it is empty at the moment, so its copy was left as it was")
            continue
        while True:
            try:
                count, missed = copy(folder, target, older, flags, config["exclude"], lambda p, f=folder: progress(f, p))
                break
            except DriveFull as full:
                copied += full.copied
                spare = older_versions(target)  # this run's own come last
                if not spare:
                    raise Problem("The backup drive is too small. Choose a bigger one, or back up fewer folders.") from None
                shutil.rmtree(spare[0][1], ignore_errors=True)
                os.sync()  # Btrfs only gives the space back once the removal is written
        copied += count
        problems += missed
    return copied, problems


def notify(heading, text):
    """The service runs as the user, so it can reach the desktop when somebody is logged in."""
    bus = f"/run/user/{os.getuid()}/bus"
    if os.path.exists(bus):
        subprocess.run([SETTINGS["notifySend"], "--app-name=Nix Actions", "--icon=drive-harddisk", heading, text],
                       env={**os.environ, "DBUS_SESSION_BUS_ADDRESS": f"unix:path={bus}"}, capture_output=True)


def run():
    config = read_json(SETTINGS["applied"])
    if not config:
        print("No backup is set up.")
        return 0
    before = read_json(STATUS) or {}
    if before.get("target") != config["target"]:
        before = {}
    keep = {"target": config["target"], "lastGood": before.get("lastGood"), "failingSince": before.get("failingSince")}
    shown = [None]

    def progress(folder, percent):
        if (folder, percent) != shown[0]:
            shown[0] = (folder, percent)
            write_status(**keep, result="running", folder=folder, percent=percent)

    write_status(**keep, result="running")
    try:
        copied, problems = back_up(config, progress)
    except (Problem, OSError) as e:
        since = datetime.datetime.fromisoformat(keep["failingSince"]) if keep["failingSince"] else now()
        write_status(**{**keep, "failingSince": since.isoformat()}, result="failed", time=now().isoformat(), detail=str(e))
        print(e)
        if now() - since > WARN_AFTER:
            notify(f"No backup for {(now() - since).days} days", f"{e} See Nix Actions, Additional setup.")
        return 1
    with open(PROBLEMS, "w", encoding="utf-8") as f:
        f.write("These could not be backed up:\n\n" + "\n".join(problems) + "\n" if problems else "")
    write_status(**{**keep, "lastGood": now().isoformat(), "failingSince": None}, result="done", time=now().isoformat(),
                 copied=copied, problems=len(problems))
    print(f"{copied} files copied, {len(problems)} problems.")
    return 0


def nix_string(text):
    return json.dumps(text, ensure_ascii=False).replace("${", "\\${")


def saved():
    if not os.path.exists(FILE):
        return {"target": None, "folders": []}
    result = subprocess.run([SETTINGS["nix"], "--extra-experimental-features", "nix-command", "eval", "--json", "--file", FILE],
                            capture_output=True, text=True)
    if result.returncode != 0:
        raise Problem("There is a mistake in hosts/backup.nix. Correct it, or delete the file and set the backup up again.\n\n"
                      + result.stderr.strip()[-600:])
    return {"target": None, "folders": [], **json.loads(result.stdout)}


def save(config):
    lines = ["# Written by Nix Actions -> Additional setup -> Backup (see modules/common/backup.nix).", "{"]
    if config["target"]:
        lines.append(f"  target = {nix_string(config['target'])};")
    lines += ["  folders = [", *(f"    {nix_string(folder)}" for folder in config["folders"]), "  ];"]
    # Anything else was added by hand (keepDays, exclude): keep it.
    for name, value in config.items():
        if name not in ("target", "folders"):
            text = "[ " + " ".join(map(nix_string, value)) + " ]" if isinstance(value, list) else json.dumps(value)
            lines.append(f"  {name} = {text};")
    with open(FILE + ".new", "w", encoding="utf-8") as f:
        f.write("\n".join([*lines, "}"]) + "\n")
    os.replace(FILE + ".new", FILE)
    # Nix only sees files Git knows about, when the folder is a Git repository.
    probe = subprocess.run([SETTINGS["git"], "-C", FLAKE, "rev-parse", "--is-inside-work-tree"], capture_output=True, text=True)
    if probe.stdout.strip() == "true":
        subprocess.run([SETTINGS["git"], "-C", FLAKE, "add", "--intent-to-add", "--force", "--", FILE], capture_output=True)


def drives_of(path):
    """The physical drives a path is on (through encryption and Btrfs subvolumes); empty for a network share."""
    source = subprocess.run([SETTINGS["findmnt"], "--noheadings", "--nofsroot", "--output", "SOURCE", "--target", path],
                            capture_output=True, text=True).stdout.strip()
    chain = subprocess.run([SETTINGS["lsblk"], "--inverse", "--list", "--noheadings", "--output", "NAME,TYPE", source],
                           capture_output=True, text=True).stdout
    return {line.split()[0] for line in chain.splitlines() if line.split()[1:] == ["disk"]}


def check_target(folder):
    folder = os.path.realpath(folder)
    if not os.path.isdir(folder):
        raise Problem(f"{folder} does not exist.")
    if re.match(r"/(run/)?media/", folder):
        raise Problem("This drive only opens when you click it, so it is not there yet when the computer starts. "
                      "Add it with Drives first (then Rebuild), and choose a folder on it here.")
    if any(inside(folder, system) for system in SYSTEM_FOLDERS) or folder == "/":
        raise Problem(f"{folder} belongs to the system. Choose a folder on another drive.")
    if os.path.isfile(os.path.join(folder, MARKER)):  # the backup folder itself was chosen
        folder = os.path.dirname(folder)
    if not os.access(folder, os.W_OK):
        raise Problem(f"You are not allowed to put files into {folder}.")
    backup = os.path.join(folder, NAME)
    existing = os.path.isfile(os.path.join(backup, MARKER))
    home = os.path.expanduser("~")
    return {"folder": folder, "sameDrive": bool(drives_of(folder) & drives_of(home)), "existing": existing,
            "free": shutil.disk_usage(folder).free}


def set_target(folder, new):
    checked = check_target(folder)
    backup = os.path.join(checked["folder"], NAME)
    number = 2
    while new and os.path.lexists(backup):
        backup = os.path.join(checked["folder"], f"{NAME} {number}")
        number += 1
    os.makedirs(backup, exist_ok=True)
    with open(os.path.join(backup, MARKER), "a", encoding="utf-8"):
        pass
    save({**saved(), "target": backup})


def add(folders):
    config = saved()
    chosen = list(config["folders"])
    for folder in map(os.path.realpath, folders):
        if not os.path.isdir(folder):
            raise Problem(f"{folder} does not exist.")
        if folder == "/" or any(inside(folder, system) for system in SYSTEM_FOLDERS):
            raise Problem(f"{folder} belongs to the system, which a Rebuild brings back. Choose folders with your own files.")
        if config["target"] and inside(folder, config["target"]):
            raise Problem("That is the backup itself.")
        if re.search(r"[\x00-\x1f]", folder):
            raise Problem("The name of that folder contains a line break, which does not work here.")
        around = next((c for c in chosen if inside(folder, c)), None)
        if around and len(folders) == 1:
            raise Problem(f"{folder} is already backed up, as a part of {around}." if around != folder
                          else f"{folder} is already backed up.")
        if not around:
            chosen = [c for c in chosen if not inside(c, folder)] + [folder]
    save({**config, "folders": sorted(chosen)})


def show():
    applied = read_json(SETTINGS["applied"])
    status = read_json(STATUS) or {}
    if applied and status.get("target") != applied["target"]:  # that was on another drive
        status = {}
    if status.get("result") == "running":
        active = subprocess.run([SETTINGS["systemctl"], "is-active", UNIT], capture_output=True, text=True).stdout.strip()
        if active != "activating":
            status["result"] = "interrupted"
    home = os.path.expanduser("~")
    config = saved()
    print(json.dumps({
        "saved": {"target": config["target"], "folders": config["folders"]},
        "applied": applied and {"target": applied["target"], "folders": sorted(applied["folders"])},
        "status": status,
        "problems": PROBLEMS,
        "usual": [f for f in (os.path.join(home, name) for name in USUAL) if os.path.isdir(f)],
        "copies": applied["target"] if applied and os.path.isdir(os.path.join(applied["target"], LATEST)) else None,
    }))


def main(argv):
    command, rest = (argv[1] if len(argv) > 1 else ""), argv[2:]
    try:
        if command == "run":
            return run()
        if command == "show":
            show()
        elif command == "check-target" and len(rest) == 1:
            print(json.dumps(check_target(rest[0])))
        elif command == "set-target" and rest:
            set_target(rest[0], "--new" in rest)
        elif command == "add" and rest:
            add(rest)
        elif command == "remove" and len(rest) == 1:
            config = saved()
            save({**config, "folders": [f for f in config["folders"] if f != rest[0]]})
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except (Problem, OSError) as e:
        print(e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
