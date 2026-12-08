{ config, lib, pkgs, ... }:

let
  inherit (lib) mkOption mkIf mkDefault types;
  cfg = config.programs.universal-wine;

  # Bump this when the prefix layout / bootstrap logic below changes in a way
  # that requires existing prefixes to be rebuilt.
  prefixSchema = 2;

  # Changing the verb list (or the schema) changes this hash, which makes the
  # launcher rebuild the prefix on next use. Proton/nixpkgs upgrades do NOT:
  # Proton upgrades prefixes in place.
  configHash = builtins.hashString "sha256" (builtins.toJSON {
    schema = prefixSchema;
    verbs = cfg.winetricks;
  });

  windowsMimeTypes = [
    "application/x-ms-dos-executable"              # older shared-mime-info
    "application/vnd.microsoft.portable-executable" # newer shared-mime-info
    "application/x-msdownload"
    "application/x-dosexec"
    "application/x-msi"
  ];

  uniwine = pkgs.writeShellScriptBin "uniwine" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath ((with pkgs; [
      umu-launcher winetricks gamescope zenity libnotify
      coreutils findutils gawk gnugrep gnused util-linux xdg-utils curl
      jq wayland-utils
    ]) ++ [ config.systemd.package ])}:$PATH

    CONFIG_HASH=${lib.escapeShellArg configHash}
    VERBS=(${lib.escapeShellArgs cfg.winetricks})
    GAMESCOPE_ENABLED=${if cfg.gamescope.enable then "1" else "0"}
    GAMESCOPE_ARGS=(${lib.escapeShellArgs cfg.gamescope.extraArgs})
    RESOLUTION=${lib.escapeShellArg (toString cfg.gamescope.resolution)}
    SAVES_NAME=${lib.escapeShellArg cfg.savesFolder}
    PROTON_PATH=${lib.escapeShellArg (toString cfg.protonPath)}
    ${lib.concatStringsSep "\n    " (lib.mapAttrsToList
      (name: value: "export ${name}=${lib.escapeShellArg value}") cfg.extraEnv)}

    # ---------------------------------------------------------------------------
    # Expected from the Nix-generated preamble:
    #   CONFIG_HASH  VERBS(array)  GAMESCOPE_ENABLED(0/1)  GAMESCOPE_ARGS(array)
    #   RESOLUTION   SAVES_NAME    PROTON_PATH
    # ---------------------------------------------------------------------------
    APP="Universal Wine"
    SELF=$(readlink -f -- "''${BASH_SOURCE[0]}")
    DATA_HOME="''${XDG_DATA_HOME:-$HOME/.local/share}"
    STATE_HOME="''${XDG_STATE_HOME:-$HOME/.local/state}"

    PREFIX="$DATA_HOME/universal-wine-prefix"
    PREVIOUS="$PREFIX.previous"
    HASH_FILE="$PREFIX/.nix_config_hash"
    SAVES_DIR="$HOME/$SAVES_NAME"
    REG_DIR="$SAVES_DIR/Registry"
    STATE_DIR="$STATE_HOME/uniwine"
    LOG_FILE="$STATE_DIR/uniwine.log"
    LOCK_FILE="$STATE_DIR/setup.lock"
    EXTRA_VERBS_FILE="$STATE_DIR/extra-components"
    WINDOWED_FILE="$STATE_DIR/windowed-programs"
    DECLINED_FILE="$STATE_DIR/declined-components"
    QUICK_EXIT=10

    USE_GAMESCOPE="$GAMESCOPE_ENABLED"
    [ -z "''${UNIWINE_NO_GAMESCOPE:-}" ] || USE_GAMESCOPE=0

    export WINEPREFIX="$PREFIX"
    export GAMEID="''${GAMEID:-umu-default}"
    [ -z "$PROTON_PATH" ] || export PROTONPATH="$PROTON_PATH"

    # Every Wine process started by this launch inherits this tag (Wine copies the
    # Unix environment into the Windows one and back out to child processes). It
    # is how the launcher finds its own programs in /proc; see uniwine_programs.
    export UNIWINE_RUN_ID="''${UNIWINE_RUN_ID:-$$.$RANDOM}"
    RUN_LOG="$STATE_DIR/run-$UNIWINE_RUN_ID.log"

    # Quiet logging (less IO, no DXVK .log files next to game exes), except
    # err+module: Wine's "Library X.dll ... not found" lines, read by find_missing.
    export WINEDEBUG="''${WINEDEBUG:--all,err+module}"
    export DXVK_LOG_LEVEL=none
    export DXVK_LOG_PATH=none
    export VKD3D_DEBUG=none
    export VKD3D_SHADER_DEBUG=none
    export VKD3D_DISABLE_EXTENSIONS=VK_EXT_debug_utils

    usage() {
      cat <<USAGE
    Usage: uniwine [--no-gamescope] [--] PROGRAM.exe [ARGS...]
           uniwine --winecfg | --controllers | --winetricks [VERB...] | --saves | --drive-c
           uniwine --install COMPONENT... (webview2 or a winetricks verb)
           uniwine --reset | --log

    With no arguments a small menu is shown.
    USAGE
    }

    log()    { printf '[uniwine %s] %s\n' "$(date +%T)" "$*"; }
    have()   { command -v "$1" >/dev/null 2>&1; }
    notify() { notify-send --app-name="$APP" --icon=applications-games "$1" "''${2:-}" >/dev/null 2>&1 || true; }

    # Progress window (zenity) driven through a coprocess so the text can be updated.
    ZEN_PID=""
    progress_start() {
      have zenity || return 0
      trap "" PIPE   # writing to a window the user closed must not kill us
      coproc ZEN { exec zenity --progress --pulsate --no-cancel --width=460 \
                     --title="$APP" --text="$1" >/dev/null 2>&1; }
    }
    progress_text() {
      [ -n "''${ZEN_PID:-}" ] || return 0
      printf '# %s\n' "$1" >&"''${ZEN[1]}" 2>/dev/null || true
    }
    progress_stop() {
      if [ -n "''${ZEN_PID:-}" ]; then
        kill "$ZEN_PID" 2>/dev/null || true
        wait "$ZEN_PID" 2>/dev/null || true
      fi
      ZEN_PID=""
      trap - PIPE
    }

    fail() {
      log "ERROR: $*"
      progress_stop
      notify "$APP: something went wrong" "$*"
      if have zenity; then
        zenity --error --no-markup --width=460 --title="$APP" \
          --text="$*"$'\n\n'"Details: $LOG_FILE" >/dev/null 2>&1 || true
      fi
      exit 1
    }

    # Wine sets argv[0] of every Windows process to its Windows path (C:\...\Game.exe),
    # so programs can be picked out of /proc. Wine's own services are skipped: they
    # stay up as long as the wineserver does. With an argument, only programs from
    # that launch; without, any started by Universal Wine.
    uniwine_programs() {
      local p a n
      for p in /proc/[0-9]*; do
        { IFS= read -r -d "" a < "$p/cmdline"; } 2>/dev/null || continue
        n="''${a##*\\}"; n="''${n##*/}"
        case "''${n,,}" in
          services.exe|winedevice.exe|plugplay.exe|explorer.exe|rpcss.exe|svchost.exe|\
          tabtip.exe|conhost.exe|start.exe|wineboot.exe|winemenubuilder.exe|steam.exe|\
          rundll32.exe|mscorsvw.exe|microsoftedgeupdate.exe) continue ;;
          *.exe) ;;
          *) continue ;;
        esac
        if [ -n "''${1:-}" ]; then
          grep -qzxF -- "UNIWINE_RUN_ID=$1" "$p/environ" 2>/dev/null || continue
        else
          grep -qz '^UNIWINE_RUN_ID=' "$p/environ" 2>/dev/null || continue
        fi
        printf '%s\n' "$n"
      done
    }

    uniwine_wineserver() {
      local p c
      for p in /proc/[0-9]*; do
        { read -r c < "$p/comm"; } 2>/dev/null || continue
        [ "$c" = wineserver ] || continue
        grep -qz '^UNIWINE_RUN_ID=' "$p/environ" 2>/dev/null && return 0
      done
      return 1
    }

    # umu's default Proton verb (waitforexitandrun) first waits for the prefix's
    # wineserver to exit, so anything started while another program runs in the
    # shared prefix would sit invisible until that one closes. runinprefix joins
    # the running session instead. A wineserver with no programs left normally
    # exits within a few seconds; one that doesn't is joined too.
    choose_proton_verb() {
      local i
      unset PROTON_VERB
      if [ -n "$(uniwine_programs)" ]; then
        export PROTON_VERB=runinprefix
        return 0
      fi
      for i in 1 2 3 4 5; do
        uniwine_wineserver || return 0
        sleep 2
      done
      export PROTON_VERB=runinprefix
    }

    # Runs as the direct child of gamescope (or of the launcher), so it has to stay
    # alive until the program AND everything it started have exited: launchers that
    # start the real game and quit would otherwise close gamescope under the game.
    run_inside() {
      local mode=$1 status=0
      shift
      case "$mode" in
        start) umu-run start /wait /unix "$@" || status=$? ;;
        *)     umu-run "$@" || status=$? ;;
      esac
      while [ -n "$(uniwine_programs "$UNIWINE_RUN_ID")" ]; do sleep 2; done
      return "$status"
    }

    # Saves in HKCU\Software are kept as a plain copy of the prefix's user.reg and
    # re-imported into a freshly built prefix. Wine's own keys (Software\Wine,
    # Software\Valve) are deliberately NOT restored, so stale DLL overrides or
    # driver settings can't leak from an old prefix into a new one. The one exception
    # is Software\Wine\DirectInput\Joysticks: controllers turned off in joy.cpl.
    backup_registry() {
      local src="$PREFIX/user.reg" latest="$REG_DIR/user.reg"
      [ -s "$src" ] || return 0
      mkdir -p "$REG_DIR"
      if [ -f "$latest" ] && ! cmp -s "$src" "$latest"; then
        cp -f "$latest" "$REG_DIR/user.reg.$(date +%Y%m%d-%H%M%S)"
      fi
      cp -f "$src" "$latest"
      # keep the 5 newest snapshots
      find "$REG_DIR" -maxdepth 1 -name 'user.reg.*' -printf '%T@ %p\n' \
        | sort -rn | tail -n +6 | cut -d' ' -f2- \
        | xargs -r -d '\n' rm -f --
    }

    restore_registry() {
      local src="$REG_DIR/user.reg" out="$PREFIX/drive_c/uniwine-restore.reg"
      [ -s "$src" ] || return 0
      awk '
        BEGIN { print "Windows Registry Editor Version 5.00"; keep = 0 }
        /^\[/ {
          key = $0
          sub(/\] [0-9 ]+$/, "", key)
          sub(/\]$/, "", key)
          sub(/^\[/, "", key)
          n = split(key, parts, "\\\\")          # Wine doubles every backslash
          key = ""
          for (i = 1; i <= n; i++) if (parts[i] != "") key = key (key == "" ? "" : "\\") parts[i]
          keep = (key ~ /^Software(\\|$)/) && (key !~ /^Software\\(Wine|Valve)(\\|$)/ \
                 || key == "Software\\Wine\\DirectInput\\Joysticks")
          if (keep) { print ""; print "[HKEY_CURRENT_USER\\" key "]" }
          next
        }
        /^(#|;)/ { next }
        keep { print }
      ' "$src" > "$out" || return 1
      # The file lives on C: because /tmp is private inside the Proton container.
      umu-run reg import 'C:\uniwine-restore.reg' || { rm -f "$out"; return 1; }
      rm -f "$out"
    }

    prefix_current() {
      [ -f "$HASH_FILE" ] && [ "$(cat "$HASH_FILE")" = "$CONFIG_HASH" ]
    }

    # Replace a folder inside the prefix with a link to a folder that survives
    # prefix rebuilds.
    link_persistent() {
      mkdir -p "$2"
      rm -rf "$1"
      ln -s "$2" "$1"
    }

    create_prefix() {
      local verb user_dir failed=() extra=()
      local -a all=("''${VERBS[@]}")
      mkdir -p "$PREFIX" "$SAVES_DIR" || return 1

      # Components installed on demand for a program are put back after a rebuild.
      if [ -s "$EXTRA_VERBS_FILE" ]; then
        mapfile -t extra < "$EXTRA_VERBS_FILE"
        for verb in "''${extra[@]}"; do
          if [ -n "$verb" ] && [[ " ''${all[*]} " != *" $verb "* ]]; then all+=("$verb"); fi
        done
      fi

      progress_text "Downloading the Windows runtime and creating the prefix…"
      umu-run wineboot -u || return 1

      # One verb at a time: a single flaky redistributable must not sink the rest.
      for verb in "''${all[@]}"; do
        progress_text "Installing $verb…"
        install_one "$verb" || { log "component failed: $verb"; failed+=("$verb"); }
      done

      user_dir="$PREFIX/drive_c/users/steamuser"
      [ -d "$user_dir" ] || { log "expected $user_dir to exist"; return 1; }

      progress_text "Linking your save folders…"
      link_persistent "$user_dir/AppData"     "$SAVES_DIR/AppData"
      link_persistent "$user_dir/Documents"   "$SAVES_DIR/Documents"
      link_persistent "$user_dir/Saved Games" "$SAVES_DIR/SavedGames"
      mkdir -p "$SAVES_DIR/AppData/Local" "$SAVES_DIR/AppData/LocalLow" "$SAVES_DIR/AppData/Roaming"

      progress_text "Restoring saved settings…"
      restore_registry || log "registry restore failed (non-fatal)"

      printf '%s\n' "$CONFIG_HASH" > "$HASH_FILE"
      if [ "''${#failed[@]}" -gt 0 ]; then
        notify "$APP" "Some components could not be installed: ''${failed[*]}. Programs may still work. See $LOG_FILE"
      fi
    }

    rebuild_prefix() {
      local replaced=0 text="Setting up Windows compatibility (first run only).
    This can take 10-20 minutes - please leave this window open."

      if [ -e "$PREFIX" ]; then
        log "Windows environment is out of date, rebuilding. Old copy kept at $PREVIOUS"
        backup_registry
        rm -rf "$PREVIOUS"
        mv "$PREFIX" "$PREVIOUS"
        replaced=1
        text="Updating the Windows environment.
    Your saves are kept. This can take 10-20 minutes."
      fi

      progress_start "$text"
      if create_prefix; then
        progress_stop
        notify "$APP is ready" "Windows programs will now open when you double-click them."
        return 0
      fi

      rm -rf "$PREFIX"
      progress_stop
      if [ "$replaced" = 1 ]; then
        mv "$PREVIOUS" "$PREFIX"
        notify "$APP" "Couldn't update the Windows environment (see $LOG_FILE). Using the previous one for now."
        return 0
      fi
      fail "Setting up the Windows environment failed. It needs an internet connection the first time - check it and try again."
    }

    ensure_prefix() {
      prefix_current && return 0
      if [ -e "$PREFIX" ] && [ -n "$(uniwine_programs)" ]; then
        log "Windows environment is out of date, but programs are still running in it; rebuilding next time."
        return 0
      fi
      exec 9>"$LOCK_FILE"
      if ! flock -n 9; then
        notify "$APP" "Setup is already running - waiting for it to finish."
        flock 9
      fi
      prefix_current || rebuild_prefix
      exec 9>&-   # never hand the lock to the game
    }

    # Each prints "WIDTHxHEIGHT [HZ]" in real pixels (current mode, rotation applied)
    # for the screen a new fullscreen window opens on, or fails.
    # KDE: kscreen-doctor's JSON; KWin's active screen, else the primary (priority 1).
    display_kde() {
      local active=""
      have kscreen-doctor || return 1
      active=$(busctl --user call org.kde.KWin /KWin org.kde.KWin activeOutputName 2>/dev/null \
                 | sed -n 's/^s "\(.*\)"$/\1/p') || true
      kscreen-doctor -j 2>/dev/null | jq -er --arg active "$active" 2>/dev/null '
        [.outputs[] | select(.enabled and .connected)] as $on
        | ([$on[] | select(.name == $active)] + ($on | sort_by(.priority // 99)))[0] as $o
        | ($o.modes[] | select((.id | tostring) == ($o.currentModeId | tostring))) as $m
        | (if (($o.rotation // 1) == 2) or (($o.rotation // 1) == 8)
           then "\($m.size.height)x\($m.size.width)"
           else "\($m.size.width)x\($m.size.height)" end) + " \($m.refreshRate | round)"'
    }

    # GNOME: Mutter's DisplayConfig.GetCurrentState, read through busctl's JSON.
    # data = [serial, monitors, logical monitors, props]; a logical monitor is
    # (x, y, scale, transform, primary, [connector...], props), a monitor is
    # ((connector, ...), [(id, width, height, refresh, ..., props)], props).
    # Odd transforms are 90/270 degrees.
    display_gnome() {
      busctl --user --json=short call org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig \
          org.gnome.Mutter.DisplayConfig GetCurrentState 2>/dev/null | jq -er 2>/dev/null '
        .data as [$serial, $monitors, $logical]
        | ([$logical[] | select(.[4])] + $logical)[0] as $l
        | ($monitors[] | select(.[0][0] == $l[5][0][0])) as $mon
        | ($mon[1][] | select(.[6]["is-current"].data == true)) as $m
        | (if ($l[3] % 2) == 1 then "\($m[2])x\($m[1])" else "\($m[1])x\($m[2])" end)
          + " \($m[3] | round)"'
    }

    # Any other Wayland desktop: the largest output's current mode from wayland-info.
    display_wayland() {
      [ -n "''${WAYLAND_DISPLAY:-}" ] || return 1
      wayland-info 2>/dev/null | awk '
        /^interface: / { out = ($0 ~ /wl_output/); rot = 0; next }
        !out { next }
        /output_transform:/ { rot = ($0 ~ /(90|270)/) }
        /width: [0-9]+ px/ {
          for (i = 1; i <= NF; i++) {
            if ($i == "width:") w = $(i + 1)
            if ($i == "height:") h = $(i + 1)
            if ($i == "refresh:") r = $(i + 1)
          }
        }
        /flags:.*current/ && w * h > best { best = w * h; res = rot ? h "x" w : w "x" h; hz = int(r + 0.5) }
        END { if (best) print res, hz; else exit 1 }'
    }

    # Last resort: the largest native mode of a connected connector. The sysfs
    # "enabled" flag is legacy state some atomic drivers never update, so it only
    # narrows the choice when at least one connector reports it.
    display_sysfs() {
      local d m best=0 res="" any=0
      for d in /sys/class/drm/card*-*; do
        [ "$(cat "$d/status" 2>/dev/null)" = connected ] || continue
        if [ "$(cat "$d/enabled" 2>/dev/null)" = enabled ]; then any=1; fi
      done
      for d in /sys/class/drm/card*-*; do
        [ "$(cat "$d/status" 2>/dev/null)" = connected ] || continue
        [ "$any" = 0 ] || [ "$(cat "$d/enabled" 2>/dev/null)" = enabled ] || continue
        m=$(head -n 1 "$d/modes" 2>/dev/null) || continue
        [[ $m =~ ^([0-9]+)x([0-9]+)i?$ ]] || continue
        if (( BASH_REMATCH[1] * BASH_REMATCH[2] > best )); then
          best=$(( BASH_REMATCH[1] * BASH_REMATCH[2] ))
          res="''${BASH_REMATCH[1]}x''${BASH_REMATCH[2]}"
        fi
      done
      [ -n "$res" ] || return 1
      printf '%s\n' "$res"
    }

    detect_display() {
      local out=""
      case "''${XDG_CURRENT_DESKTOP:-}" in
        *KDE*)   out=$(display_kde || true) ;;
        *GNOME*) out=$(display_gnome || true) ;;
      esac
      [[ $out =~ ^[0-9]+x[0-9]+( [0-9]+)?$ ]] || out=$(display_wayland || true)
      [[ $out =~ ^[0-9]+x[0-9]+( [0-9]+)?$ ]] || out=$(display_sysfs || true)
      printf '%s\n' "$out"
    }

    # Installers and helper tools look wrong inside a fullscreen gamescope, and
    # programs that failed in it but worked in a window are remembered.
    wants_gamescope() {
      local n
      [ "$USE_GAMESCOPE" = 1 ] || return 1
      if grep -qxF -- "$1" "$WINDOWED_FILE" 2>/dev/null; then return 1; fi
      n=$(basename -- "$1"); n="''${n,,}"
      case "$n" in *.msi|*.bat|*.cmd) return 1 ;; esac
      [[ $n =~ (^|[^a-z])(setup|install|installer|unins[0-9]*|uninstall|vc_?redist|dxsetup)([^a-z]|$) ]] && return 1
      return 0
    }

    # The container sees $HOME, but not other drives. A program on another drive
    # gets the whole drive (on Windows it would see all of D:\ too). Elsewhere on
    # the system drive it gets the folder above its game folder, after stepping out
    # of binary folders: Unreal starts in <Game>/Binaries/Win64 and reads
    # ../../../Engine, other engines use bin/x64, Bin64 and the like.
    container_share() {
      local dir=$1 root base mnt
      mnt=$(findmnt -n -o TARGET -T "$dir" 2>/dev/null || true)
      case "$mnt" in
        ""|/|/home|/nix|/nix/*|/boot|/boot/*|"$HOME"|"$HOME"/*) ;;
        *) printf '%s' "$mnt"; return 0 ;;
      esac
      root=$dir
      while :; do
        base="''${root##*/}"
        case "''${base,,}" in
          bin|bin32|bin64|binaries|win32|win64|windows|x86|x64|x86_64|amd64|release|retail|shipping)
            root=$(dirname -- "$root") ;;
          *) break ;;
        esac
      done
      case "$root" in /|/home|"$HOME") printf '%s' "$dir"; return 0 ;; esac
      root=$(dirname -- "$root")
      case "$root" in
        /|/home|"$HOME") printf '%s' "$dir" ;;
        *) printf '%s' "$root" ;;
      esac
    }

    verb_for_dll() {
      case "$1" in
        msvcr71.dll|msvcp71.dll)                                         echo vcrun2003 ;;
        msvcr80.dll|msvcp80.dll|mfc80*.dll|atl80.dll)                    echo vcrun2005 ;;
        msvcr90.dll|msvcp90.dll|mfc90*.dll|atl90.dll|vcomp90.dll)        echo vcrun2008 ;;
        msvcr100.dll|msvcp100.dll|mfc100*.dll|atl100.dll|vcomp100.dll)   echo vcrun2010 ;;
        msvcr110.dll|msvcp110.dll|mfc110*.dll|atl110.dll|vcomp110.dll)   echo vcrun2012 ;;
        msvcr120.dll|msvcp120.dll|mfc120*.dll|vcomp120.dll)              echo vcrun2013 ;;
        msvcp140*.dll|vcruntime140*.dll|concrt140.dll|vcomp140.dll|mfc140*.dll|vccorlib140.dll) echo vcrun2022 ;;
        mfc42*.dll)                                                      echo mfc42 ;;
        d3dx9*.dll)                                                      echo d3dx9 ;;
        d3dx10*.dll)                                                     echo d3dx10 ;;
        d3dx11_42.dll|d3dx11_43.dll)                                     echo d3dx11_43 ;;
        d3dcompiler_43.dll|d3dcompiler_46.dll|d3dcompiler_47.dll)        echo "''${1%.dll}" ;;
        openal32.dll|wrap_oal.dll)                                       echo openal ;;
        physxloader.dll|physxcore.dll|physxcooking.dll|nxcooking.dll|physxcudart_20.dll) echo physx ;;
        msvbvm50.dll)                                                    echo vb5run ;;
        msvbvm60.dll)                                                    echo vb6run ;;
        msxml4.dll)                                                      echo msxml4 ;;
      esac
    }

    verb_label() {
      case "$1" in
        vcrun20[0-9][0-9]) printf 'Microsoft Visual C++ %s runtime' "''${1#vcrun}" ;;
        d3dx*|d3dcompiler_*) printf 'DirectX runtime (%s)' "$1" ;;
        openal) printf 'OpenAL audio' ;;
        physx) printf 'NVIDIA PhysX' ;;
        vb5run|vb6run) printf 'Visual Basic runtime' ;;
        mfc42) printf 'Microsoft Foundation Classes 4.2' ;;
        msxml4) printf 'Microsoft XML 4' ;;
        xna31|xna40) printf 'Microsoft XNA Framework' ;;
        webview2) printf 'Microsoft Edge WebView2 runtime' ;;
        *) printf '%s' "$1" ;;
      esac
    }

    # Wine prints "Library X.dll (which is needed by ...) not found" when a program
    # imports a DLL the prefix lacks; .NET prints "Could not load file or assembly"
    # for a missing XNA Framework. Known runtimes map to winetricks verbs.
    # WebView2 apps load the runtime at run time, so they're recognised by their files.
    # Arguments: program name, program path.
    find_missing() {
      local dll verb
      MISSING_VERBS=() MISSING_FILES=()
      [ -s "$RUN_LOG" ] || return 1
      while IFS= read -r dll; do
        verb=$(verb_for_dll "$dll")
        if [ -z "$verb" ]; then
          MISSING_FILES+=("$dll")
        elif [[ " ''${MISSING_VERBS[*]} " != *" $verb "* ]]; then
          MISSING_VERBS+=("$verb")
        fi
      done < <(grep -oE 'Library [^ ]+ \(which is needed by' "$RUN_LOG" | awk '{ print tolower($2) }' | sort -u)
      if grep -qE "Could not load (file or )?assembly '?Microsoft\.Xna\.Framework" "$RUN_LOG"; then
        verb=xna40
        if grep -qE 'Microsoft\.Xna\.Framework[A-Za-z.]*, Version=3\.' "$RUN_LOG"; then verb=xna31; fi
        [[ " ''${MISSING_VERBS[*]} " == *" $verb "* ]] || MISSING_VERBS+=("$verb")
      fi
      if wants_webview2 "$2"; then MISSING_VERBS+=(webview2); fi
      [ "''${#MISSING_VERBS[@]}" -gt 0 ] || [ "''${#MISSING_FILES[@]}" -gt 0 ]
    }

    ask_install() {
      local v list=""
      for v in "''${MISSING_VERBS[@]}"; do list+=$'\n'"  • $(verb_label "$v")"; done
      have zenity || return 0
      zenity --question --no-markup --width=480 --title="$APP" \
        --ok-label="Install and start" --cancel-label="Not now" \
        --text="$1 needs Windows components that aren't installed yet:$list

    This needs an internet connection and can take a few minutes." >/dev/null 2>&1
    }

    remember_component() {
      grep -qxF -- "$1" "$EXTRA_VERBS_FILE" 2>/dev/null || printf '%s\n' "$1" >> "$EXTRA_VERBS_FILE"
    }

    install_components() {
      local verb failed=()
      progress_start "Installing Windows components…"
      for verb in "$@"; do
        progress_text "Installing $(verb_label "$verb")…"
        choose_proton_verb
        if install_one "$verb"; then
          remember_component "$verb"
        else
          log "component failed: $verb"
          failed+=("$verb")
        fi
      done
      unset PROTON_VERB
      progress_stop
      if [ "''${#failed[@]}" -gt 0 ]; then
        notify "$APP" "Could not install: ''${failed[*]}. See $LOG_FILE"
        return 1
      fi
    }

    # Plain globs: nixpkgs' script bash is built without compgen and friends.
    webview2_installed() {
      local f
      for f in "$PREFIX/drive_c/Program Files (x86)/Microsoft/EdgeWebView/Application/"*/msedgewebview2.exe \
               "$PREFIX/drive_c/Program Files/Microsoft/EdgeWebView/Application/"*/msedgewebview2.exe; do
        [ -e "$f" ] && return 0
      done
      return 1
    }

    # user.reg stores key paths with doubled backslashes. Wine writes it out lazily,
    # so right after an import this can still say no; importing again is harmless.
    webview2_configured() {
      grep -qiF '[Software\\Wine\\AppDefaults\\msedgewebview2.exe]' "$PREFIX/user.reg" 2>/dev/null
    }

    # WebView2 apps ship WebView2Loader.dll (or the .NET wrapper) beside them. Apps
    # that link the loader in (Tauri, many C++ launchers) still carry the runtime's
    # registry GUID {F3017226-FE2A-...}, stored as UTF-16, hence the \x00 bytes.
    # Large game executables are not searched.
    needs_webview2() {
      local dir size
      dir=$(dirname -- "$1")
      if find "$dir" -maxdepth 4 \( -iname WebView2Loader.dll -o -iname Microsoft.Web.WebView2.Core.dll \) \
           -print -quit 2>/dev/null | grep -q .; then
        return 0
      fi
      size=$(stat -c %s -- "$1" 2>/dev/null || echo 0)
      [ "$size" -lt 134217728 ] || return 1
      LC_ALL=C grep -qaiP 'F3017226-FE2A|F\x003\x000\x001\x007\x002\x002\x006\x00-\x00F\x00E\x002\x00A' -- "$1"
    }

    wants_webview2() {
      ! webview2_installed && ! grep -qxF -- "webview2 $1" "$DECLINED_FILE" 2>/dev/null && needs_webview2 "$1"
    }

    stop_programs() {
      local p a n
      for p in /proc/[0-9]*; do
        { IFS= read -r -d "" a < "$p/cmdline"; } 2>/dev/null || continue
        n="''${a##*\\}"; n="''${n##*/}"
        [ "''${n,,}" = "$1" ] || continue
        grep -qz '^UNIWINE_RUN_ID=' "$p/environ" 2>/dev/null || continue
        kill "''${p#/proc/}" 2>/dev/null || true
      done
    }

    # No winetricks verb exists. Microsoft's standalone x64 installer is used: the
    # small online one depends on Edge's update service. From Windows 8.1 on, WebView2
    # draws through DirectComposition, which Wine lacks, so its browser process is
    # told it runs on Windows 8 (Wine bug 58921). Edge's update services are turned
    # off and stopped: they would otherwise keep the prefix busy.
    # Lowercased "name args" of every Windows process started by this launch.
    run_processes() {
      local p n
      local -a a
      for p in /proc/[0-9]*; do
        { mapfile -d "" -t a < "$p/cmdline"; } 2>/dev/null || continue
        [ "''${#a[@]}" -gt 0 ] || continue
        n="''${a[0]##*\\}"; n="''${n##*/}"
        case "''${n,,}" in *.exe) ;; *) continue ;; esac
        grep -qzxF -- "UNIWINE_RUN_ID=$UNIWINE_RUN_ID" "$p/environ" 2>/dev/null || continue
        printf '%s %s\n' "''${n,,}" "''${a[*]:1}"
      done
    }

    # The runtime's own setup (MicrosoftEdgeWebview_X64_<version>.exe and its setup.exe)
    # copies the files and registers them; the downloaded installer and Edge Update's
    # /install and /handoff steps drive it. Edge Update's core (/c) and services keep
    # running afterwards by design (Wine bug 53925), so they don't count.
    webview2_copying() {
      run_processes | grep -qE '^(setup\.exe|microsoftedgewebview_[^ ]*\.exe)( |$)'
    }
    webview2_setup_running() {
      webview2_copying ||
        run_processes | grep -qE '^uniwine-webview2\.exe( |$)|^microsoftedgeupdate\.exe .*/(install|handoff)'
    }

    webview2_setup_logs() {
      local f
      for f in "$PREFIX/drive_c/users/steamuser/AppData/Local/Temp/msedge_installer.log" \
               "$PREFIX/drive_c/windows/temp/msedge_installer.log" \
               "$PREFIX/drive_c/ProgramData/Microsoft/EdgeUpdate/Log/MicrosoftEdgeUpdate.log"; do
        [ -s "$f" ] || continue
        log "last lines of ''${f#"$PREFIX"/}:"
        tail -n 30 "$f" | tr -d '\r'
      done
    }

    # The installer is watched rather than waited for: umu-run can return while it is
    # still working, or never return because the installer waits on Edge Update.
    # Done once the files are in place and the runtime's setup has exited, or when
    # nothing of the installer is left; given up after 15 minutes. Leftovers are
    # stopped either way.
    install_webview2() {
      local setup="$PREFIX/drive_c/uniwine-webview2.exe" pid i waited=0 ok=1
      progress_text "Downloading Microsoft WebView2…"
      if ! curl -fsSL --retry 3 --connect-timeout 30 -o "$setup" "https://go.microsoft.com/fwlink/?linkid=2124701"; then
        rm -f "$setup"
        log "WebView2 download failed"
        return 1
      fi
      progress_text "Installing Microsoft WebView2… (a few minutes)"
      umu-run "$setup" /silent /install &
      pid=$!
      while [ "$waited" -lt 900 ]; do
        if webview2_installed && ! webview2_copying; then ok=0; break; fi
        if ! kill -0 "$pid" 2>/dev/null && ! webview2_setup_running; then break; fi
        sleep 3
        waited=$((waited + 3))
      done
      [ "$ok" = 0 ] || stop_programs setup.exe
      stop_programs uniwine-webview2.exe
      stop_programs microsoftedgeupdate.exe
      for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        kill -0 "$pid" 2>/dev/null || break
        if [ "$i" = 10 ]; then kill "$pid" 2>/dev/null || true; fi
        sleep 1
      done
      kill -9 "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      rm -f "$setup"
      if [ "$ok" != 0 ] && webview2_installed; then ok=0; fi
      if [ "$ok" != 0 ]; then
        log "WebView2 setup did not finish (watched for ''${waited}s)"
        webview2_setup_logs
        return 1
      fi
      log "WebView2 installed (''${waited}s)"
      configure_webview2
    }

    configure_webview2() {
      local reg="$PREFIX/drive_c/uniwine-webview2.reg"
      cat > "$reg" <<'REG'
    Windows Registry Editor Version 5.00

    [HKEY_CURRENT_USER\Software\Wine\AppDefaults\msedgewebview2.exe]
    "Version"="win8"

    [HKEY_LOCAL_MACHINE\System\CurrentControlSet\Services\edgeupdate]
    "Start"=dword:00000004

    [HKEY_LOCAL_MACHINE\System\CurrentControlSet\Services\edgeupdatem]
    "Start"=dword:00000004
    REG
      choose_proton_verb
      umu-run reg import 'C:\uniwine-webview2.reg' || { rm -f "$reg"; return 1; }
      rm -f "$reg"
      stop_programs microsoftedgeupdate.exe
    }

    install_one() {
      case "$1" in
        webview2) install_webview2 ;;
        *)        umu-run winetricks -q "$1" ;;
      esac
    }

    pick_components() {
      local v
      local -a rows=()
      for v in webview2 vcrun2005 vcrun2008 vcrun2010 vcrun2012 vcrun2013 d3dx10 d3dx11_43 d3dcompiler_47 openal physx xna40; do
        rows+=(FALSE "$v" "$(verb_label "$v")")
      done
      zenity --list --checklist --title="$APP" --width=480 --height=480 \
        --text="Programs usually ask for these by themselves. Pick any to add now:" \
        --column=" " --column=id --column=Component --hide-column=2 --print-column=2 --separator=" " \
        "''${rows[@]}" 2>/dev/null || true
    }

    show_missing_files() {
      local list
      list=$(printf '  • %s\n' "''${MISSING_FILES[@]}")
      log "missing files: ''${MISSING_FILES[*]}"
      have zenity || { notify "$APP" "$1 is missing: ''${MISSING_FILES[*]}"; return 0; }
      zenity --error --no-markup --width=480 --title="$APP" \
        --text="$1 couldn't start because these files are missing:
    $list

    They normally come with the program. Try downloading or installing it again." >/dev/null 2>&1 || true
    }

    gamescope_crashed() {
      [ "$LAUNCH_STATUS" -ne 0 ] || grep -qE '^\[gamescope\] \[[^]]*Error|^gamescope: ' "$RUN_LOG" 2>/dev/null
    }

    ask_windowed() {
      have zenity || return 1
      zenity --question --no-markup --width=460 --title="$APP" \
        --ok-label="Try again" --cancel-label="Close" \
        --text="$1 closed right away.

    Try starting it again in a normal window?" >/dev/null 2>&1
    }

    # One start of the program. Sets LAUNCH_STATUS, LAUNCH_SECONDS, LAUNCH_GAMESCOPE.
    # The game's resolution (-w/-h) is passed explicitly: left unset, gamescope takes
    # it from the output size it starts with, which fullscreen then changes anyway.
    launch() {
      local windowed=$1 exe=$2 mode=exe res="" hz="" w=1920 h=1080 how=fallback started
      local -a cmd
      shift 2
      case "''${exe,,}" in *.msi|*.bat|*.cmd) mode=start ;; esac
      cmd=("$SELF" --run-inside "$mode" "$exe" "$@")

      LAUNCH_GAMESCOPE=0
      if [ "$windowed" = 0 ] && wants_gamescope "$exe"; then
        read -r res hz < <(detect_display) || true
        [ -z "$res" ] || how=detected
        if [ -n "$RESOLUTION" ]; then res=$RESOLUTION; how="resolution option"; fi
        if [[ $res =~ ^([0-9]+)x([0-9]+)$ ]]; then w=''${BASH_REMATCH[1]}; h=''${BASH_REMATCH[2]}; fi
        cmd=(gamescope -W "$w" -H "$h" -w "$w" -h "$h" ''${hz:+-r "$hz"} -f "''${GAMESCOPE_ARGS[@]}" -- "''${cmd[@]}")
        LAUNCH_GAMESCOPE=1
        log "gamescope at ''${w}x''${h}''${hz:+ ''${hz} Hz} ($how)"
      fi

      choose_proton_verb
      log "Launching: ''${cmd[*]}''${PROTON_VERB:+ (next to programs already running)}"
      : > "$RUN_LOG"
      started=$SECONDS
      LAUNCH_STATUS=0
      "''${cmd[@]}" > >(tee -a "$RUN_LOG") 2>&1 || LAUNCH_STATUS=$?
      LAUNCH_SECONDS=$((SECONDS - started))
      # Not waited for: a leftover Wine process can hold the pipe open for a while.
      sleep 1
      unset PROTON_VERB
      log "Ended after ''${LAUNCH_SECONDS}s (exit code $LAUNCH_STATUS)"
    }

    # A program that ends within QUICK_EXIT seconds is checked once or twice: missing
    # Windows components are offered for install, a gamescope failure (or the user's
    # choice) retries it in a normal window, which is then remembered for it.
    run_program() {
      local exe dir name windowed=0 tries=0 retried_windowed=0
      [ -n "''${1:-}" ] || fail "No program was given."
      exe=$(realpath -- "$1") || fail "Can't find: $1"
      shift
      [ -f "$exe" ] || fail "Not a file: $exe"
      dir=$(dirname -- "$exe")
      name=$(basename -- "$exe")

      export PRESSURE_VESSEL_FILESYSTEMS_RW="''${PRESSURE_VESSEL_FILESYSTEMS_RW:+$PRESSURE_VESSEL_FILESYSTEMS_RW:}$SAVES_DIR:$(container_share "$dir")"
      cd "$dir" || fail "Can't open folder: $dir"   # many games load assets relative to cwd

      if webview2_installed && ! webview2_configured; then
        log "WebView2 is installed but not set up for Wine yet; setting it up"
        if configure_webview2; then remember_component webview2; else log "WebView2 setup failed"; fi
      fi
      if wants_webview2 "$exe"; then
        MISSING_VERBS=(webview2)
        if ask_install "$name"; then
          install_components webview2 || true
        else
          printf 'webview2 %s\n' "$exe" >> "$DECLINED_FILE"
        fi
      fi

      while :; do
        launch "$windowed" "$exe" "$@"
        [ "$LAUNCH_SECONDS" -lt "$QUICK_EXIT" ] && [ "$tries" -lt 2 ] || break
        tries=$((tries + 1))

        if find_missing "$name" "$exe"; then
          if [ "''${#MISSING_VERBS[@]}" -gt 0 ]; then
            if ask_install "$name" && install_components "''${MISSING_VERBS[@]}"; then continue; fi
          else
            show_missing_files "$name"
          fi
          break
        fi

        if [ "$LAUNCH_GAMESCOPE" = 1 ]; then
          if gamescope_crashed || ask_windowed "$name"; then
            windowed=1
            retried_windowed=1
            continue
          fi
          break
        fi

        notify "$APP" "$name closed right away (exit code $LAUNCH_STATUS). Log: $LOG_FILE"
        break
      done

      if [ "$retried_windowed" = 1 ] && [ "$LAUNCH_SECONDS" -ge "$QUICK_EXIT" ]; then
        printf '%s\n' "$exe" >> "$WINDOWED_FILE"
        log "$exe will open in a normal window from now on (listed in $WINDOWED_FILE)"
        notify "$APP" "$name works in a normal window, so it will open that way from now on."
      fi
      backup_registry
      return "$LAUNCH_STATUS"
    }

    pick_program() {
      have zenity || fail "No program given. Usage: uniwine program.exe"
      zenity --file-selection --title="Choose a Windows program" \
        --file-filter="Windows programs | *.[eE][xX][eE] *.[mM][sS][iI] *.[bB][aA][tT]" \
        --file-filter="All files | *" 2>/dev/null || exit 0
    }

    menu() {
      local choice exe
      local -a picked
      have zenity || { usage; exit 1; }
      choice=$(zenity --list --title="$APP" --width=440 --height=400 \
        --text="What would you like to do?" --hide-header \
        --column=id --column=Action --hide-column=1 --print-column=1 \
        run     "Run a Windows program..." \
        saves   "Open my saves folder" \
        drive   "Open the Windows C: drive" \
        cfg     "Wine settings (winecfg)" \
        joy     "Game controllers (test, or turn one off)" \
        comps   "Add Windows components (WebView2, Visual C++, ...)" \
        reset   "Rebuild the Windows environment" \
        log     "Show the log" 2>/dev/null) || exit 0
      case "$choice" in
        run)   exe=$(pick_program); [ -n "$exe" ] || exit 0; ensure_prefix; run_program "$exe" ;;
        saves) mkdir -p "$SAVES_DIR"; xdg-open "$SAVES_DIR" ;;
        drive) ensure_prefix; xdg-open "$PREFIX/drive_c" ;;
        cfg)   ensure_prefix; choose_proton_verb; umu-run winecfg ;;
        joy)   ensure_prefix; choose_proton_verb; umu-run control joy.cpl ;;
        comps) read -ra picked <<< "$(pick_components)"
               [ "''${#picked[@]}" -gt 0 ] || exit 0
               ensure_prefix
               install_components "''${picked[@]}" && notify "$APP" "Components added." ;;
        reset) do_reset ;;
        log)   xdg-open "$LOG_FILE" ;;
      esac
    }

    do_reset() {
      if [ -n "$(uniwine_programs)" ]; then
        fail "Windows programs are still running. Close them first, then try again."
      fi
      if have zenity; then
        zenity --question --width=460 --title="$APP" --no-markup \
          --text="Rebuild the Windows environment?

    Your saves in $SAVES_DIR are kept. Programs installed INSIDE the old environment are kept in a backup folder next to it (only the most recent backup is kept)." \
          || exit 0
      fi
      rm -f "$HASH_FILE"
      ensure_prefix
    }

    case "''${1:-}" in
      -h|--help) usage; exit 0 ;;
      --run-inside) shift; run_inside "$@"; exit 0 ;;
    esac

    mkdir -p "$STATE_DIR"
    if [ -f "$LOG_FILE" ] && [ "$(stat -c %s "$LOG_FILE")" -gt 5242880 ]; then
      mv -f "$LOG_FILE" "$LOG_FILE.old"
    fi
    exec > >(tee -a "$LOG_FILE") 2>&1
    trap 'progress_stop; rm -f "$RUN_LOG"' EXIT

    case "''${1:-}" in
      --no-gamescope) USE_GAMESCOPE=0; shift ;;
    esac

    case "''${1:-}" in
      "")          menu ;;
      --winecfg)   ensure_prefix; choose_proton_verb; exec umu-run winecfg ;;
      --controllers) ensure_prefix; choose_proton_verb; exec umu-run control joy.cpl ;;
      --winetricks) shift; ensure_prefix; choose_proton_verb; exec umu-run winetricks "$@" ;;
      --install)   shift; [ "$#" -gt 0 ] || { usage; exit 1; }; ensure_prefix; install_components "$@" ;;
      --saves)     mkdir -p "$SAVES_DIR"; exec xdg-open "$SAVES_DIR" ;;
      --drive-c)   ensure_prefix; exec xdg-open "$PREFIX/drive_c" ;;
      --reset)     do_reset ;;
      --log)       exec xdg-open "$LOG_FILE" ;;
      --)          shift; ensure_prefix; run_program "$@" ;;
      *)           ensure_prefix; run_program "$@" ;;
    esac
  '';

  mkItem = { name, desktopName, args ? "", noDisplay ? false, withActions ? false }:
    pkgs.makeDesktopItem ({
      inherit name desktopName noDisplay;
      comment = "Run Windows programs and games in a shared Wine prefix";
      exec = "${uniwine}/bin/uniwine ${args}%f";
      icon = "applications-games";
      terminal = false;
      categories = [ "Game" ];
      mimeTypes = windowsMimeTypes;
    } // lib.optionalAttrs withActions {
      actions = {
        winecfg = { name = "Wine settings"; exec = "${uniwine}/bin/uniwine --winecfg"; };
        controllers = { name = "Game controllers"; exec = "${uniwine}/bin/uniwine --controllers"; };
        saves   = { name = "Open saves folder"; exec = "${uniwine}/bin/uniwine --saves"; };
        reset   = { name = "Rebuild Windows environment"; exec = "${uniwine}/bin/uniwine --reset"; };
      };
    });
in
{
  imports = [
    (lib.mkAliasOptionModule [ "module" "windows-compat" "enable" ] [ "programs" "universal-wine" "enable" ])
  ];

  options.programs.universal-wine = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable the universal Wine prefix and make it the default opener for Windows executables.";
    };

    winetricks = mkOption {
      type = types.listOf types.str;
      default = [ "corefonts" "vcrun2022" "d3dx9" "d3dcompiler_43" ];
      example = [ "corefonts" "vcrun2022" "dotnet48" ];
      description = ''
        Winetricks verbs installed (in order) when the prefix is built.
        Changing this list rebuilds the prefix on next launch; saves are kept.

        dotnet48 is left out by default: Proton ships wine-mono, which covers
        most .NET games, and installing real .NET 4.8 into a Proton prefix is
        slow and the most common cause of failed first-time setups.

        Components a program turns out to need (older Visual C++ runtimes,
        OpenAL, PhysX, XNA, Microsoft WebView2, ...) are offered when it needs
        them, can be added from the Universal Wine menu, and are reinstalled
        after every rebuild.
      '';
    };

    protonPath = mkOption {
      type = types.nullOr types.str;
      default = "${pkgs.proton-ge-bin.steamcompattool}";
      defaultText = lib.literalExpression ''"''${pkgs.proton-ge-bin.steamcompattool}"'';
      example = "GE-Proton";
      description = ''
        Value for umu's PROTONPATH. The default is GE-Proton from nixpkgs, pinned
        by flake.lock: unlike Valve's Proton (umu's own default, UMU-Proton), it
        ships the full set of video codecs, which games outside Steam need for
        their videos. "GE-Proton" downloads the newest GE-Proton at run time
        instead, and null uses UMU-Proton.
      '';
    };

    savesFolder = mkOption {
      type = types.str;
      default = "Universal Wine Saves";
      description = "Folder name in $HOME that holds AppData, Documents, Saved Games and registry backups.";
    };

    gamescope = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Run games inside a fullscreen gamescope session. Installers (setup,
          install, .msi, ...) automatically skip it, and a second
          "no Gamescope" entry appears in the Open With menu.
        '';
      };
      resolution = mkOption {
        type = types.nullOr (types.strMatching "[0-9]+x[0-9]+");
        default = null;
        example = "2560x1440";
        description = ''
          Game and output resolution for gamescope, in real pixels. null detects
          the screen the game opens on (KDE: the active screen, GNOME: the
          primary one, otherwise the largest) at its current mode and refresh
          rate, independent of desktop scaling. Setting it applies to every
          screen, so leave it null on laptops that get docked.
        '';
      };
      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "--force-grab-cursor" "-r" "144" ];
        description = "Extra arguments passed to gamescope (after the detected ones, so they win).";
      };
    };

    extraEnv = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = { PROTON_ENABLE_WAYLAND = "1"; MANGOHUD = "1"; };
      description = "Extra environment variables exported before launching.";
    };
  };

  config = mkIf cfg.enable {
    hardware.graphics = {
      enable = mkDefault true;
      enable32Bit = mkDefault true;
    };

    # Several games crash with the kernel default of 65530 memory maps. The
    # weak priority lets nixpkgs or the user set their own value without a clash.
    boot.kernel.sysctl."vm.max_map_count" = lib.mkOverride 1010 2147483642;

    environment.systemPackages = [
      uniwine
      pkgs.umu-launcher
      pkgs.winetricks
      (mkItem { name = "uniwine"; desktopName = "Universal Wine (Windows programs)"; withActions = true; })
    ] ++ lib.optional cfg.gamescope.enable
      (mkItem { name = "uniwine-windowed"; desktopName = "Universal Wine (no Gamescope)"; args = "--no-gamescope "; });

    xdg.mime.defaultApplications = lib.genAttrs windowsMimeTypes (_: mkDefault "uniwine.desktop");
  };
}
