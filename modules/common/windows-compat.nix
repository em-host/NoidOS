{ config, lib, pkgs, ... }:

let
  inherit (lib) mkOption mkIf mkDefault types;
  cfg = config.programs.universal-wine;

  # Bump only when the template layout changes. Rebuilding the template never
  # touches prefixes that were already cloned from it.
  templateSchema = 4;

  templateHash = builtins.hashString "sha256" (builtins.toJSON {
    schema = templateSchema;
    verbs = cfg.winetricks;
  });

  # Interpolating copies a path literal into the store; toString would not.
  webview2Cab = if cfg.webview2.cab == null then null else "${cfg.webview2.cab}";

  # Written to each prefix's .uniwine_webview2 marker. The .cab's store path is
  # content-addressed, so the marker changes only when the .cab does.
  webview2Id =
    if webview2Cab == null then ""
    else builtins.unsafeDiscardStringContext (baseNameOf webview2Cab);

  # $out/runtime holds the folder that contains msedgewebview2.exe, $out/version
  # the version for the EdgeUpdate pv value. The .cab unpacks to
  # Microsoft.WebView2.FixedVersionRuntime.<version>.<arch>/.
  webview2Runtime =
    if webview2Cab == null then null
    else pkgs.runCommand "webview2-fixed-runtime" {
      nativeBuildInputs = [ pkgs.cabextract ];
    } ''
      mkdir -p work "$out/runtime"
      cabextract -q ${lib.escapeShellArg webview2Cab} -d work
      exe=$(find work -type f -iname 'msedgewebview2.exe' -print -quit)
      if [ -z "$exe" ]; then
        echo "msedgewebview2.exe not found inside the WebView2 .cab" >&2
        exit 1
      fi
      dir=$(dirname -- "$exe")
      cp -a "$dir/." "$out/runtime/"
      ${if cfg.webview2.version != null then ''
        ver=${lib.escapeShellArg cfg.webview2.version}
      '' else ''
        ver=$(basename -- "$dir" | sed -n 's/^Microsoft\.WebView2\.FixedVersionRuntime\.\([0-9][0-9.]*[0-9]\)\.[A-Za-z0-9]*$/\1/p')
        if [ -z "$ver" ]; then
          echo "Cannot read the WebView2 version from $(basename -- "$dir"); set programs.universal-wine.webview2.version" >&2
          exit 1
        fi
      ''}
      printf '%s\n' "$ver" > "$out/version"
    '';

  windowsMimeTypes = [
    "application/x-ms-dos-executable"
    "application/vnd.microsoft.portable-executable"
    "application/x-msdownload"
    "application/x-dosexec"
    "application/x-msi"
  ];

  uniwine = pkgs.writeShellApplication {
    name = "uniwine";

    runtimeInputs = (with pkgs; [
      umu-launcher
      winetricks
      gamescope
      zenity
      libnotify
      coreutils
      findutils
      gawk
      gnugrep
      gnused
      util-linux
      xdg-utils
      jq
      wayland-utils
    ]) ++ [ config.systemd.package ];

    text = ''
      TEMPLATE_HASH=${lib.escapeShellArg templateHash}
      VERBS=(${lib.escapeShellArgs cfg.winetricks})
      FONT_PKGS=(${lib.escapeShellArgs (map toString cfg.fontPackages)})
      GAMESCOPE_ENABLED=${if cfg.gamescope.enable then "1" else "0"}
      GAMESCOPE_ARGS=(${lib.escapeShellArgs cfg.gamescope.extraArgs})
      RESOLUTION=${lib.escapeShellArg (if cfg.gamescope.resolution == null then "" else cfg.gamescope.resolution)}
      SAVES_NAME=${lib.escapeShellArg cfg.savesFolder}
      PROTON_PATH=${lib.escapeShellArg (if cfg.protonPath == null then "" else cfg.protonPath)}
      USE_NSENTER=${if cfg.useContainerNsenter then "1" else "0"}
      WEBVIEW2_ROOT=${lib.escapeShellArg (if webview2Runtime == null then "" else "${webview2Runtime}")}
      WEBVIEW2_ID=${lib.escapeShellArg webview2Id}
      WEBVIEW2_NO_GPU=${if cfg.webview2.disableGpu then "1" else "0"}
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList
        (name: value: "export ${name}=${lib.escapeShellArg value}") cfg.extraEnv)}

      APP="Universal Wine"
      SELF=$(readlink -f -- "''${BASH_SOURCE[0]}")
      DATA_HOME="''${XDG_DATA_HOME:-$HOME/.local/share}"
      STATE_HOME="''${XDG_STATE_HOME:-$HOME/.local/state}"

      ROOT_DATA="$DATA_HOME/uniwine"
      TEMPLATE="$ROOT_DATA/template"
      TEMPLATE_NEW="$ROOT_DATA/template.new"
      TEMPLATE_HASH_FILE="$TEMPLATE/.uniwine_template_hash"
      PREFIXES_DIR="$ROOT_DATA/prefixes"
      INSTALLED_PREFIX_ID="installed-apps"
      LEGACY_PREFIX="$DATA_HOME/universal-wine-prefix"

      SAVES_DIR="$HOME/$SAVES_NAME"
      REG_DIR="$SAVES_DIR/Registry"
      STATE_DIR="$STATE_HOME/uniwine"
      COMPONENTS_DIR="$STATE_DIR/components"
      LOG_FILE="$STATE_DIR/uniwine.log"
      TEMPLATE_LOCK="$STATE_DIR/template.lock"
      WINDOWED_FILE="$STATE_DIR/windowed-programs"
      QUICK_EXIT=10

      WEBVIEW2_DIR=""
      if [ -n "$WEBVIEW2_ROOT" ]; then WEBVIEW2_DIR="$WEBVIEW2_ROOT/runtime"; fi
      WEBVIEW2_CLIENTS_KEY='HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'

      USE_GAMESCOPE="$GAMESCOPE_ENABLED"
      if [ -n "''${UNIWINE_NO_GAMESCOPE:-}" ]; then
        USE_GAMESCOPE=0
      fi

      export GAMEID="''${GAMEID:-umu-default}"
      if [ -n "$PROTON_PATH" ]; then
        export PROTONPATH="$PROTON_PATH"
      fi

      export UNIWINE_RUN_ID="''${UNIWINE_RUN_ID:-$$.$RANDOM}"
      RUN_LOG="$STATE_DIR/run-$UNIWINE_RUN_ID.log"

      export WINEDEBUG="''${WINEDEBUG:--all,err+module}"
      export DXVK_LOG_LEVEL=none
      export DXVK_LOG_PATH=none
      export VKD3D_DEBUG=none
      export VKD3D_SHADER_DEBUG=none
      export VKD3D_DISABLE_EXTENSIONS=VK_EXT_debug_utils

      ZEN_PID=""
      PROGRESS_FIFO=""
      PREFIX=""
      PREFIX_ID=""
      PREFIX_SOURCE=""
      HOME_REAL=""
      SAVES_REAL=""
      PREFIXES_REAL=""
      LAUNCH_STATUS=0
      LAUNCH_SECONDS=0
      LAUNCH_GAMESCOPE=0
      MISSING_VERBS=()
      MISSING_FILES=()

      usage() {
        cat <<'USAGE'
Usage: uniwine [--no-gamescope] [--] PROGRAM.exe [ARGS...]
       uniwine --apps | --winecfg [PREFIX_ID] | --controllers [PREFIX_ID] | --saves
       uniwine --install VERB... (installs into the installed-apps prefix)
       uniwine --reset-prefix | --rebuild-template | --log

With no arguments a desktop menu is shown.
USAGE
      }

      log() {
        local msg
        msg=$(printf '[uniwine %s] %s' "$(date +%T)" "$*")
        printf '%s\n' "$msg" >> "$LOG_FILE"
        printf '%s\n' "$msg" >&2
      }

      have() { command -v "$1" >/dev/null 2>&1; }

      notify() {
        notify-send --app-name="$APP" --icon=applications-games "$1" "''${2:-}" >/dev/null 2>&1 || true
      }

      rotate_log() {
        local size
        mkdir -p "$STATE_DIR"
        if [ -f "$LOG_FILE" ]; then
          size=$(stat -c %s -- "$LOG_FILE" 2>/dev/null || echo 0)
          if [ "$size" -gt 5242880 ]; then
            mv -f "$LOG_FILE" "$LOG_FILE.old"
          fi
        fi
      }

      progress_start() {
        have zenity || return 0
        progress_stop
        PROGRESS_FIFO="$STATE_DIR/progress.$$.fifo"
        rm -f "$PROGRESS_FIFO"
        mkfifo "$PROGRESS_FIFO"
        exec 3<>"$PROGRESS_FIFO"
        zenity --progress --pulsate --no-cancel --width=460 \
          --title="$APP" --text="$1" <"$PROGRESS_FIFO" >/dev/null 2>&1 3>&- 8>&- 9>&- &
        ZEN_PID=$!
      }

      progress_text() {
        [ -n "$ZEN_PID" ] || return 0
        printf '# %s\n' "$1" >&3 2>/dev/null || true
      }

      progress_stop() {
        if [ -n "$ZEN_PID" ]; then
          kill "$ZEN_PID" 2>/dev/null || true
          wait "$ZEN_PID" 2>/dev/null || true
          ZEN_PID=""
        fi
        if [ -n "$PROGRESS_FIFO" ]; then
          exec 3>&- 2>/dev/null || true
          rm -f "$PROGRESS_FIFO"
          PROGRESS_FIFO=""
        fi
      }

      fail() {
        log "ERROR: $*"
        progress_stop
        notify "$APP: error" "$*"
        if have zenity; then
          zenity --error --no-markup --width=460 --title="$APP" \
            --text="$*"$'\n\n'"Details: $LOG_FILE" >/dev/null 2>&1 || true
        fi
        exit 1
      }

      # fd 3 is the progress pipe, 8 and 9 hold flock locks. A wineserver started
      # here outlives umu-run and would otherwise keep both open, and flock locks
      # last until every copy of the descriptor is closed.
      umu() { umu-run "$@" 3>&- 8>&- 9>&-; }

      # Single-invocation /proc scan scoped by run ID or prefix ID.
      uniwine_programs() {
        local key=$1 val=$2 envfile pid cmdline name
        local -a files=()
        shopt -s nullglob
        files=(/proc/[0-9]*/environ)
        shopt -u nullglob
        [ "''${#files[@]}" -gt 0 ] || return 0

        while IFS= read -r -d "" envfile; do
          pid="''${envfile#/proc/}"
          pid="''${pid%/environ}"
          { IFS= read -r -d "" cmdline < "/proc/$pid/cmdline"; } 2>/dev/null || continue
          name="''${cmdline##*\\}"
          name="''${name##*/}"
          case "''${name,,}" in
            services.exe|winedevice.exe|plugplay.exe|explorer.exe|rpcss.exe|svchost.exe|\
            tabtip.exe|conhost.exe|start.exe|wineboot.exe|winemenubuilder.exe|steam.exe|\
            rundll32.exe|mscorsvw.exe|microsoftedgeupdate.exe) continue ;;
            *.exe) printf '%s\n' "$name" ;;
          esac
        done < <(grep -lZzxF -- "$key=$val" "''${files[@]}" 2>/dev/null || true)
      }

      prefix_wineserver() {
        local envfile pid comm
        local -a files=()
        shopt -s nullglob
        files=(/proc/[0-9]*/environ)
        shopt -u nullglob
        [ "''${#files[@]}" -gt 0 ] || return 1

        while IFS= read -r -d "" envfile; do
          pid="''${envfile#/proc/}"
          pid="''${pid%/environ}"
          { read -r comm < "/proc/$pid/comm"; } 2>/dev/null || continue
          if [ "$comm" = wineserver ]; then return 0; fi
        done < <(grep -lZzxF -- "UNIWINE_PREFIX_ID=$1" "''${files[@]}" 2>/dev/null || true)
        return 1
      }

      # Waits up to $2 seconds for the wineserver of prefix $1 to exit. Wine writes
      # user.reg when its wineserver exits.
      wait_wineserver() {
        local waited=0
        while prefix_wineserver "$1"; do
          if [ "$waited" -ge "$2" ]; then return 1; fi
          sleep 1
          waited=$((waited + 1))
        done
      }

      # umu's default verb, waitforexitandrun, first waits for the prefix's
      # wineserver to exit. A wineserver kept alive by a process that isn't counted
      # (a Steam client, Edge's updater) would block the new program invisibly, so
      # one that outlasts 10 s is joined with runinprefix.
      choose_proton_verb() {
        local id=''${1:-$PREFIX_ID}
        unset PROTON_VERB
        [ -n "$id" ] || return 0
        if [ -n "$(uniwine_programs UNIWINE_PREFIX_ID "$id")" ] || ! wait_wineserver "$id" 10; then
          export PROTON_VERB=runinprefix
        fi
      }

      run_inside() {
        local mode=$1 status=0
        shift
        case "$mode" in
          start) umu start /wait /unix "$@" || status=$? ;;
          *)     umu "$@" || status=$? ;;
        esac
        while [ -n "$(uniwine_programs UNIWINE_RUN_ID "$UNIWINE_RUN_ID")" ]; do
          sleep 2
        done
        return "$status"
      }

      # The second test catches CamelCase names such as SteamSetup.exe and
      # EAappInstaller.exe, which the word-boundary test misses.
      is_installer() {
        local n lower
        n=$(basename -- "$1")
        lower="''${n,,}"
        case "$lower" in *.msi) return 0 ;; esac
        if [[ $lower =~ (^|[^a-z])(setup|install|installer|unins[0-9]*|uninstall|vc_?redist|dxsetup)([^a-z]|$) ]]; then
          return 0
        fi
        [[ $n =~ [a-z0-9](Setup|Install|Installer)([^a-z]|$) ]]
      }

      # Strip engine binary subfolders (Binaries/Win64, bin, x64, ...) so sibling
      # exes and in-place beta updates map to the same game root prefix. Unreal
      # keeps its binaries in <Game>/<Project>/Binaries/Win64 beside <Game>/Engine,
      # while its bootstrap exe sits in <Game>: both map to <Game>.
      game_root() {
        local root=$1 base
        while :; do
          base="''${root##*/}"
          case "''${base,,}" in
            bin|bin32|bin64|binaries|win32|win64|windows|x86|x64|x86_64|amd64|release|retail|shipping)
              root=$(dirname -- "$root") ;;
            *) break ;;
          esac
        done
        if [ "$root" != "$1" ] && [ -d "$(dirname -- "$root")/Engine" ]; then
          root=$(dirname -- "$root")
        fi
        printf '%s' "$root"
      }

      # A game's bundled redistributables (Steam's _CommonRedist, GOG's __redist,
      # a retail DirectX folder) are installed into that game's prefix. Prints the
      # folder that holds the outermost such directory.
      redist_owner() {
        local cur=$1 base found=""
        while [ "$cur" != / ] && [ -n "$cur" ]; do
          base="''${cur##*/}"
          case "''${base,,}" in
            _commonredist|commonredist|__redist|_redist|redist|redists|redistributable|redistributables|\
            __support|prerequisites|prereqs|__installer|_installer|directx|vcredist)
              found=$(dirname -- "$cur") ;;
          esac
          cur=$(dirname -- "$cur")
        done
        [ -n "$found" ] || return 1
        printf '%s' "$found"
      }

      # Folders that hold unrelated programs: an exe directly inside one gets a
      # prefix of its own instead of sharing one with everything else there.
      shared_folder() {
        local mnt
        case "$1" in
          /|/home|"$HOME_REAL"|"$HOME_REAL/Downloads"|"$HOME_REAL/Desktop"|"$HOME_REAL/Documents") return 0 ;;
        esac
        mnt=$(findmnt -n -o TARGET -T "$1" 2>/dev/null || true)
        [ "$mnt" = "$1" ]
      }

      set_prefix() {
        PREFIX_ID=$1
        PREFIX="$PREFIXES_DIR/$PREFIX_ID"
      }

      resolve_prefix() {
        local exe=$1 dir root owner key label hash slug rel
        dir=$(dirname -- "$exe")
        PREFIX_SOURCE=""

        # Programs already inside an existing prefix stay in that prefix.
        if [[ $exe == "$PREFIXES_REAL/"* ]]; then
          rel="''${exe#"$PREFIXES_REAL/"}"
          set_prefix "''${rel%%/*}"
          return 0
        fi

        # Per-user installs (AppData\Local\Programs, user Start Menu shortcuts)
        # land in the shared saves folder. Installers run in installed-apps.
        if [[ $exe == "$SAVES_REAL/"* ]]; then
          set_prefix "$INSTALLED_PREFIX_ID"
          return 0
        fi

        if owner=$(redist_owner "$dir") && ! shared_folder "$owner"; then
          root=$(game_root "$owner")
        elif is_installer "$exe"; then
          set_prefix "$INSTALLED_PREFIX_ID"
          return 0
        else
          root=$(game_root "$dir")
        fi

        if shared_folder "$root"; then
          key="$exe"
          label=$(basename -- "$exe")
          label="''${label%.*}"
        else
          key="$root"
          label=$(basename -- "$root")
        fi

        hash=$(printf '%s' "$key" | sha256sum | cut -c1-12)
        slug=$(printf '%s' "$label" | tr -cs 'A-Za-z0-9._-' '-' | sed 's/^-//;s/-$//' | cut -c1-36)
        set_prefix "''${slug:-app}-$hash"
        PREFIX_SOURCE="$key"
      }

      link_persistent() {
        mkdir -p "$2"
        rm -rf "$1"
        ln -s "$2" "$1"
      }

      # Links go stale when a nixos-rebuild changes a font package and the old
      # store path is collected.
      link_fonts() {
        local target_prefix=$1 font_dir pkg f
        font_dir="$target_prefix/drive_c/windows/Fonts"
        mkdir -p "$font_dir"
        for pkg in "''${FONT_PKGS[@]}"; do
          while IFS= read -r -d "" f; do
            ln -sfn "$f" "$font_dir/$(basename -- "$f")"
          done < <(find "$pkg" -type f \( -iname '*.ttf' -o -iname '*.otf' \) -print0 2>/dev/null)
        done
        find "$font_dir" -maxdepth 1 -xtype l -delete 2>/dev/null || true
      }

      link_webview2() {
        local link="$1/drive_c/WebView2"
        if [ -n "$WEBVIEW2_DIR" ]; then
          ln -sfn "$WEBVIEW2_DIR" "$link"
        elif [ -L "$link" ]; then
          rm -f "$link"
        fi
      }

      evergreen_installed() {
        local f
        for f in "$1/drive_c/Program Files (x86)/Microsoft/EdgeWebView/Application/"*/msedgewebview2.exe \
                 "$1/drive_c/Program Files/Microsoft/EdgeWebView/Application/"*/msedgewebview2.exe; do
          if [ -e "$f" ]; then return 0; fi
        done
        return 1
      }

      # The folder and the GPU flags are passed as WEBVIEW2_* environment
      # variables (see the export below): WebView2 reads its registry overrides
      # only when none of those variables exist. The registry holds the rest:
      # Windows 8 for msedgewebview2.exe (WebView2 draws through DirectComposition
      # from Windows 8.1 on, which Wine lacks), and the pv value installers check
      # before offering their own WebView2 download. pv is left alone in a prefix
      # that has Microsoft's own runtime installed.
      sync_webview2() {
        local dir=$1 id=$2 marker="$1/.uniwine_webview2" want="" have="" reg
        if [ -n "$WEBVIEW2_DIR" ]; then want="$WEBVIEW2_ID"; fi
        have=$(cat "$marker" 2>/dev/null || true)
        if [ "$want" = "$have" ]; then return 0; fi

        reg="$dir/drive_c/uniwine-webview2.reg"
        {
          printf 'Windows Registry Editor Version 5.00\n'
          if [ -n "$want" ]; then
            printf '\n[HKEY_CURRENT_USER\\Software\\Wine\\AppDefaults\\msedgewebview2.exe]\n"Version"="win8"\n'
            if ! evergreen_installed "$dir"; then
              printf '\n[%s]\n"pv"="%s"\n"location"="C:\\\\WebView2"\n' \
                "$WEBVIEW2_CLIENTS_KEY" "$(cat "$WEBVIEW2_ROOT/version")"
            fi
          elif ! evergreen_installed "$dir"; then
            printf '\n[-%s]\n' "$WEBVIEW2_CLIENTS_KEY"
          fi
        } > "$reg"

        choose_proton_verb "$id"
        if WINEPREFIX="$dir" UNIWINE_PREFIX_ID="$id" umu reg import 'C:\uniwine-webview2.reg' >> "$LOG_FILE" 2>&1; then
          if [ -n "$want" ]; then printf '%s\n' "$want" > "$marker"; else rm -f "$marker"; fi
        else
          log "WebView2 registry setup failed in $id (non-fatal)"
        fi
        unset PROTON_VERB
        rm -f "$reg"
      }

      template_current() {
        [ -f "$TEMPLATE_HASH_FILE" ] && [ "$(cat "$TEMPLATE_HASH_FILE")" = "$TEMPLATE_HASH" ]
      }

      lock_template() {
        exec 8>"$TEMPLATE_LOCK"
        if ! flock -n 8; then
          notify "$APP" "Another Windows program is being set up - waiting for it to finish."
          flock 8
        fi
      }

      # Built in template.new and swapped in only when complete, so a failed or
      # interrupted build leaves the previous template in place. Callers hold the
      # template lock.
      build_template() {
        local verb user_dir failed=()
        mkdir -p "$ROOT_DATA" "$SAVES_DIR" "$PREFIXES_DIR"
        rm -rf "$TEMPLATE_NEW"
        mkdir -p "$TEMPLATE_NEW"

        progress_start "Building Universal Wine template (first run or config update).
Existing game prefixes and saves are not modified."

        progress_text "Initializing Proton runtime…"
        if ! WINEPREFIX="$TEMPLATE_NEW" UNIWINE_PREFIX_ID=template umu wineboot -u >> "$LOG_FILE" 2>&1; then
          rm -rf "$TEMPLATE_NEW"
          fail "Failed to initialize template prefix. Check internet connection for Steam Runtime download."
        fi

        user_dir="$TEMPLATE_NEW/drive_c/users/steamuser"
        if [ ! -d "$user_dir" ]; then
          rm -rf "$TEMPLATE_NEW"
          fail "Expected $user_dir inside template prefix."
        fi

        progress_text "Linking universal saves folder and system fonts…"
        link_persistent "$user_dir/AppData"     "$SAVES_DIR/AppData"
        link_persistent "$user_dir/Documents"   "$SAVES_DIR/Documents"
        link_persistent "$user_dir/Saved Games" "$SAVES_DIR/SavedGames"
        mkdir -p "$SAVES_DIR/AppData/Local" "$SAVES_DIR/AppData/LocalLow" "$SAVES_DIR/AppData/Roaming"
        link_fonts "$TEMPLATE_NEW"
        link_webview2 "$TEMPLATE_NEW"

        for verb in "''${VERBS[@]}"; do
          progress_text "Installing $verb into template…"
          if ! WINEPREFIX="$TEMPLATE_NEW" UNIWINE_PREFIX_ID=template umu winetricks -q "$verb" >> "$LOG_FILE" 2>&1; then
            log "template verb failed: $verb"
            failed+=("$verb")
          fi
        done

        if [ -n "$WEBVIEW2_DIR" ]; then
          progress_text "Configuring pinned WebView2 Fixed Version runtime…"
          sync_webview2 "$TEMPLATE_NEW" template
        fi

        if ! wait_wineserver template 30; then
          log "template wineserver still running after 30 s; continuing"
        fi
        printf '%s\n' "$TEMPLATE_HASH" > "$TEMPLATE_NEW/.uniwine_template_hash"
        rm -rf "$TEMPLATE"
        mv "$TEMPLATE_NEW" "$TEMPLATE"
        progress_stop

        if [ "''${#failed[@]}" -gt 0 ]; then
          notify "$APP" "Template ready (some components failed: ''${failed[*]}). See $LOG_FILE"
        else
          notify "$APP is ready" "Double-click any Windows game or program to launch it."
        fi
      }

      ensure_template() {
        lock_template
        template_current || build_template
        exec 8>&-
      }

      # The template is only needed to create a prefix, so a template rebuild
      # (after the verb list changes) never delays games that already have one.
      # Clones are made under the template lock, into a temporary folder that is
      # renamed when complete.
      ensure_app_prefix() {
        local lock="$STATE_DIR/prefix-$PREFIX_ID.lock" tmp="$PREFIX.cloning"
        mkdir -p "$PREFIXES_DIR"
        export WINEPREFIX="$PREFIX"
        export UNIWINE_PREFIX_ID="$PREFIX_ID"
        exec 9>"$lock"
        flock 9
        if [ ! -d "$PREFIX/drive_c" ]; then
          lock_template
          template_current || build_template
          log "Cloning template to $PREFIX (--reflink=auto)"
          rm -rf "$PREFIX" "$tmp"
          if ! cp -a --reflink=auto "$TEMPLATE" "$tmp"; then
            rm -rf "$tmp"
            fail "Failed to clone prefix $PREFIX_ID."
          fi
          exec 8>&-
          rm -f "$tmp/.uniwine_template_hash"
          printf '%s\n' "$PREFIX_ID" > "$tmp/.uniwine_id"
          if [ -n "$PREFIX_SOURCE" ]; then printf '%s\n' "$PREFIX_SOURCE" > "$tmp/.uniwine_source"; fi
          mv "$tmp" "$PREFIX"
          replay_components
        fi
        link_fonts "$PREFIX"
        link_webview2 "$PREFIX"
        sync_webview2 "$PREFIX" "$PREFIX_ID"
        exec 9>&-
      }

      # Earlier versions used one shared prefix. It becomes installed-apps, so the
      # programs installed in it keep working; its registry backup and recorded
      # components move with it.
      migrate_legacy() {
        local target="$PREFIXES_DIR/$INSTALLED_PREFIX_ID"
        [ -d "$LEGACY_PREFIX/drive_c" ] || return 0
        if grep -qszxF -- "WINEPREFIX=$LEGACY_PREFIX" /proc/[0-9]*/environ; then
          return 0
        fi
        exec 8>"$TEMPLATE_LOCK"
        flock 8
        if [ -d "$LEGACY_PREFIX/drive_c" ] && [ ! -e "$target" ]; then
          mkdir -p "$PREFIXES_DIR" "$COMPONENTS_DIR"
          mv "$LEGACY_PREFIX" "$target"
          rm -f "$target/.nix_config_hash"
          printf '%s\n' "$INSTALLED_PREFIX_ID" > "$target/.uniwine_id"
          printf 'Installed programs\n' > "$target/.uniwine_source"
          if [ -s "$REG_DIR/user.reg" ] && [ ! -e "$REG_DIR/$INSTALLED_PREFIX_ID.reg" ]; then
            cp -f "$REG_DIR/user.reg" "$REG_DIR/$INSTALLED_PREFIX_ID.reg"
          fi
          if [ -s "$STATE_DIR/extra-components" ]; then
            grep -vxF webview2 "$STATE_DIR/extra-components" >> "$COMPONENTS_DIR/$INSTALLED_PREFIX_ID" || true
          fi
          log "Moved the shared prefix of earlier versions to $target"
        fi
        exec 8>&-
      }

      backup_registry() {
        local src="$PREFIX/user.reg" latest="$REG_DIR/$PREFIX_ID.reg"
        [ -s "$src" ] || return 0
        if [ -z "$(uniwine_programs UNIWINE_PREFIX_ID "$PREFIX_ID")" ]; then
          wait_wineserver "$PREFIX_ID" 8 || true
        fi
        mkdir -p "$REG_DIR"
        if [ -f "$latest" ] && ! cmp -s "$src" "$latest"; then
          cp -f "$latest" "$REG_DIR/$PREFIX_ID.reg.$(date +%Y%m%d-%H%M%S)"
        fi
        cp -f "$src" "$latest"
        find "$REG_DIR" -maxdepth 1 -name "$PREFIX_ID.reg.*" -printf '%T@ %p\n' \
          | sort -rn | tail -n +4 | cut -d' ' -f2- \
          | xargs -r -d '\n' rm -f --
      }

      # Re-imports HKCU\Software from the backup, minus Wine's and Valve's keys so
      # stale DLL overrides don't come back; DirectInput\Joysticks (controllers
      # turned off in joy.cpl) is the exception. Wine doubles the backslashes in
      # key names.
      restore_registry() {
        local src="$REG_DIR/$PREFIX_ID.reg" out="$PREFIX/drive_c/uniwine-restore.reg"
        [ -s "$src" ] || return 0
        awk '
          BEGIN { print "Windows Registry Editor Version 5.00"; keep = 0 }
          /^\[/ {
            key = $0
            sub(/\] [0-9 ]+$/, "", key)
            sub(/\]$/, "", key)
            sub(/^\[/, "", key)
            n = split(key, parts, "\\\\")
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
        choose_proton_verb
        umu reg import 'C:\uniwine-restore.reg' >> "$LOG_FILE" 2>&1 || { unset PROTON_VERB; rm -f "$out"; return 1; }
        unset PROTON_VERB
        rm -f "$out"
      }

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

      detect_display() {
        local out=""
        case "''${XDG_CURRENT_DESKTOP:-}" in
          *KDE*)   out=$(display_kde || true) ;;
          *GNOME*) out=$(display_gnome || true) ;;
        esac
        [[ $out =~ ^[0-9]+x[0-9]+( [0-9]+)?$ ]] || out=$(display_wayland || true)
        printf '%s\n' "$out"
      }

      wants_gamescope() {
        local exe=$1 n
        [ "$USE_GAMESCOPE" = 1 ] || return 1
        if grep -qxF -- "$exe" "$WINDOWED_FILE" 2>/dev/null; then return 1; fi
        n=$(basename -- "$exe")
        n="''${n,,}"
        case "$n" in *.msi|*.bat|*.cmd) return 1 ;; esac
        if is_installer "$exe"; then return 1; fi
        return 0
      }

      container_share() {
        local dir=$1 root mnt
        mnt=$(findmnt -n -o TARGET -T "$dir" 2>/dev/null || true)
        case "$mnt" in
          ""|/|/home|/tmp|/nix|/nix/*|/boot|/boot/*|"$HOME"|"$HOME"/*) ;;
          *) printf '%s' "$mnt"; return 0 ;;
        esac
        root=$(game_root "$dir")
        case "$root" in /|/home|"$HOME") printf '%s' "$dir"; return 0 ;; esac
        printf '%s' "$root"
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
          dotnet48) printf 'Microsoft .NET Framework 4.8' ;;
          *) printf '%s' "$1" ;;
        esac
      }

      find_missing() {
        local dll verb
        MISSING_VERBS=()
        MISSING_FILES=()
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
          if grep -qE 'Microsoft\.Xna\.Framework[A-Za-z.]*, Version=3\.' "$RUN_LOG"; then
            verb=xna31
          fi
          [[ " ''${MISSING_VERBS[*]} " == *" $verb "* ]] || MISSING_VERBS+=("$verb")
        fi

        [ "''${#MISSING_VERBS[@]}" -gt 0 ] || [ "''${#MISSING_FILES[@]}" -gt 0 ]
      }

      ask_install() {
        local v list=""
        for v in "''${MISSING_VERBS[@]}"; do
          list+=$'\n'"  - $(verb_label "$v")"
        done
        have zenity || return 0
        zenity --question --no-markup --width=480 --title="$APP" \
          --ok-label="Install and retry" --cancel-label="Not now" \
          --text="$1 needs Windows components that are not in its prefix yet:$list" >/dev/null 2>&1
      }

      # umu refuses (exit 1) to install a verb that winetricks.log already lists.
      verb_installed() {
        grep -qxF -- "$1" "$PREFIX/winetricks.log" 2>/dev/null
      }

      # On-demand components are listed per prefix in $COMPONENTS_DIR and
      # installed again whenever that prefix is created anew (reset, or deleted
      # and run again).
      record_component() {
        [[ " ''${VERBS[*]} " != *" $1 "* ]] || return 0
        mkdir -p "$COMPONENTS_DIR"
        grep -qxF -- "$1" "$COMPONENTS_DIR/$PREFIX_ID" 2>/dev/null || printf '%s\n' "$1" >> "$COMPONENTS_DIR/$PREFIX_ID"
      }

      install_components() {
        local verb failed=()
        progress_start "Installing Windows components into $PREFIX_ID…"
        for verb in "$@"; do
          if verb_installed "$verb"; then
            record_component "$verb"
            continue
          fi
          progress_text "Installing $(verb_label "$verb")…"
          choose_proton_verb
          if umu winetricks -q "$verb" >> "$LOG_FILE" 2>&1; then
            record_component "$verb"
          else
            log "component failed in $PREFIX_ID: $verb"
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

      replay_components() {
        local -a verbs=()
        [ -s "$COMPONENTS_DIR/$PREFIX_ID" ] || return 0
        mapfile -t verbs < "$COMPONENTS_DIR/$PREFIX_ID"
        [ "''${#verbs[@]}" -gt 0 ] || return 0
        install_components "''${verbs[@]}" || true
      }

      pick_components() {
        local v
        local -a rows=()
        for v in vcrun2005 vcrun2008 vcrun2010 vcrun2012 vcrun2013 d3dx10 d3dx11_43 d3dcompiler_47 openal physx xna40 dotnet48; do
          rows+=(FALSE "$v" "$(verb_label "$v")")
        done
        zenity --list --checklist --title="$APP" --width=480 --height=480 \
          --text="Programs usually ask for these by themselves. Pick any to add to $PREFIX_ID:" \
          --column=" " --column=id --column=Component --hide-column=2 --print-column=2 --separator=" " \
          "''${rows[@]}" 2>/dev/null || true
      }

      show_missing_files() {
        local list
        list=$(printf '  - %s\n' "''${MISSING_FILES[@]}")
        log "missing files: ''${MISSING_FILES[*]}"
        have zenity || { notify "$APP" "$1 is missing: ''${MISSING_FILES[*]}"; return 0; }
        zenity --error --no-markup --width=480 --title="$APP" \
          --text="$1 could not start because these files are missing:
$list

Re-extract or reinstall the program." >/dev/null 2>&1 || true
      }

      gamescope_crashed() {
        [ "$LAUNCH_STATUS" -ne 0 ] || grep -qE '^\[gamescope\] \[[^]]*Error|^gamescope: ' "$RUN_LOG" 2>/dev/null
      }

      ask_windowed() {
        have zenity || return 1
        zenity --question --no-markup --width=460 --title="$APP" \
          --ok-label="Try windowed" --cancel-label="Close" \
          --text="$1 closed right away.

Try opening it in a normal desktop window?" >/dev/null 2>&1
      }

      # umu starts a launcher service in the container only when
      # UMU_CONTAINER_NSENTER=1, and looks for an existing one (5 tries, 1 s apart)
      # before every start. So it is set on every launch, not just the second.
      launch() {
        local windowed=$1 exe=$2 mode=exe res="" hz="" w=1920 h=1080 started
        local -a cmd
        shift 2
        case "''${exe,,}" in *.msi|*.bat|*.cmd|*.lnk) mode=start ;; esac

        LAUNCH_GAMESCOPE=0
        if [ "$windowed" = 0 ] && wants_gamescope "$exe"; then
          read -r res hz < <(detect_display) || true
          if [ -n "$RESOLUTION" ]; then res="$RESOLUTION"; fi
          if [[ $res =~ ^([0-9]+)x([0-9]+)$ ]]; then
            w="''${BASH_REMATCH[1]}"
            h="''${BASH_REMATCH[2]}"
          fi
          cmd=(gamescope -W "$w" -H "$h" -w "$w" -h "$h")
          if [ -n "$hz" ]; then cmd+=(-r "$hz"); fi
          cmd+=(-f "''${GAMESCOPE_ARGS[@]}" -- "$SELF" --run-inside "$mode" "$exe" "$@")
          LAUNCH_GAMESCOPE=1
          log "gamescope ''${w}x''${h}''${hz:+ ''${hz}Hz} (prefix: $PREFIX_ID)"
        else
          cmd=("$SELF" --run-inside "$mode" "$exe" "$@")
          log "windowed launch (prefix: $PREFIX_ID)"
        fi

        choose_proton_verb
        if [ "$USE_NSENTER" = 1 ]; then export UMU_CONTAINER_NSENTER=1; fi
        : > "$RUN_LOG"
        started=$SECONDS
        LAUNCH_STATUS=0
        "''${cmd[@]}" > "$RUN_LOG" 2>&1 || LAUNCH_STATUS=$?
        LAUNCH_SECONDS=$((SECONDS - started))
        cat "$RUN_LOG" >> "$LOG_FILE"
        unset PROTON_VERB UMU_CONTAINER_NSENTER
        log "Ended after ''${LAUNCH_SECONDS}s (code $LAUNCH_STATUS)"
      }

      run_program() {
        local exe dir name share_dir windowed=0 tries=0 retried_windowed=0
        [ -n "''${1:-}" ] || fail "No program specified."
        exe=$(realpath -- "$1") || fail "File not found: $1"
        shift
        [ -f "$exe" ] || fail "Not a file: $exe"

        resolve_prefix "$exe"
        ensure_app_prefix

        dir=$(dirname -- "$exe")
        name=$(basename -- "$exe")
        share_dir=$(container_share "$dir")
        export PRESSURE_VESSEL_FILESYSTEMS_RW="''${PRESSURE_VESSEL_FILESYSTEMS_RW:+$PRESSURE_VESSEL_FILESYSTEMS_RW:}$SAVES_DIR:$share_dir"
        cd "$dir" || fail "Cannot open folder: $dir"

        while :; do
          launch "$windowed" "$exe" "$@"
          [ "$LAUNCH_SECONDS" -lt "$QUICK_EXIT" ] && [ "$tries" -lt 2 ] || break
          tries=$((tries + 1))

          if find_missing; then
            if [ "''${#MISSING_VERBS[@]}" -gt 0 ]; then
              if ask_install "$name" && install_components "''${MISSING_VERBS[@]}"; then
                continue
              fi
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
          grep -qxF -- "$exe" "$WINDOWED_FILE" 2>/dev/null || printf '%s\n' "$exe" >> "$WINDOWED_FILE"
          notify "$APP" "$name works windowed and will open that way from now on."
        fi
        backup_registry
        return "$LAUNCH_STATUS"
      }

      pick_prefix() {
        local d id src
        local -a rows=()
        shopt -s nullglob
        for d in "$PREFIXES_DIR"/*/; do
          d="''${d%/}"
          id="''${d##*/}"
          case "$id" in *.cloning) continue ;; esac
          [ -d "$d/drive_c" ] || continue
          src=$(cat "$d/.uniwine_source" 2>/dev/null || true)
          rows+=("$id" "$id" "$src")
        done
        shopt -u nullglob
        if [ "''${#rows[@]}" -eq 0 ]; then
          notify "$APP" "No app prefixes have been created yet."
          return 0
        fi
        zenity --list --title="Choose a Prefix" --width=680 --height=420 \
          --column=id --column=Prefix --column=Folder --hide-column=1 --print-column=1 \
          "''${rows[@]}" 2>/dev/null || true
      }

      # Accepts a picked or typed prefix ID only if that prefix exists.
      select_prefix() {
        local id=''${1:-}
        if [ -z "$id" ]; then
          id=$(pick_prefix)
          [ -n "$id" ] || return 1
        fi
        case "$id" in ""|.*|*/*) fail "Unknown prefix: $id" ;; esac
        [ -d "$PREFIXES_DIR/$id/drive_c" ] || fail "Unknown prefix: $id"
        set_prefix "$id"
      }

      prefix_tool() {
        select_prefix "''${2:-}" || return 0
        ensure_app_prefix
        choose_proton_verb
        case "$1" in
          winecfg) umu winecfg ;;
          joy)     umu control joy.cpl ;;
        esac
      }

      pick_installed_app() {
        local lnk label
        local -a rows=()
        while IFS= read -r -d "" lnk; do
          label=$(basename -- "$lnk" .lnk)
          rows+=("$lnk" "$label")
        done < <(find \
          "$PREFIXES_DIR/$INSTALLED_PREFIX_ID/drive_c/ProgramData/Microsoft/Windows/Start Menu/Programs" \
          "$SAVES_DIR/AppData/Roaming/Microsoft/Windows/Start Menu/Programs" \
          -type f -iname '*.lnk' ! -iname '*uninstall*' -print0 2>/dev/null)

        if [ "''${#rows[@]}" -eq 0 ]; then
          notify "$APP" "No installed Start Menu shortcuts found yet."
          return 0
        fi
        zenity --list --title="Installed Windows Apps" --width=480 --height=420 \
          --column=path --column=Application --hide-column=1 --print-column=1 \
          "''${rows[@]}" 2>/dev/null || true
      }

      open_installed_app() {
        local lnk
        lnk=$(pick_installed_app)
        if [ -n "$lnk" ]; then run_program "$lnk"; fi
      }

      add_components() {
        local -a picked=()
        select_prefix "''${1:-}" || return 0
        read -ra picked <<< "$(pick_components)"
        [ "''${#picked[@]}" -gt 0 ] || return 0
        ensure_app_prefix
        if install_components "''${picked[@]}"; then notify "$APP" "Components added to $PREFIX_ID."; fi
      }

      reset_single_prefix() {
        select_prefix || return 0
        if [ -n "$(uniwine_programs UNIWINE_PREFIX_ID "$PREFIX_ID")" ]; then
          fail "Programs in $PREFIX_ID are still running. Close them first."
        fi
        if have zenity; then
          zenity --question --no-markup --width=480 --title="$APP" \
            --ok-label="Reset" --cancel-label="Cancel" \
            --text="Reset $PREFIX_ID?

Saves, its registry settings and the Windows components added to it are kept. Programs installed inside this prefix are removed." >/dev/null 2>&1 || return 0
        fi
        PREFIX_SOURCE=$(cat "$PREFIX/.uniwine_source" 2>/dev/null || true)
        export WINEPREFIX="$PREFIX"
        export UNIWINE_PREFIX_ID="$PREFIX_ID"
        backup_registry
        rm -rf "$PREFIX"
        ensure_app_prefix
        restore_registry || log "registry restore for $PREFIX_ID failed (non-fatal)"
        notify "$APP" "Prefix $PREFIX_ID was reset cleanly from the template (saves preserved)."
      }

      pick_program() {
        have zenity || fail "No program given. Usage: uniwine program.exe"
        zenity --file-selection --title="Choose a Windows program" \
          --file-filter="Windows programs | *.[eE][xX][eE] *.[mM][sS][iI] *.[bB][aA][tT]" \
          --file-filter="All files | *" 2>/dev/null || exit 0
      }

      menu() {
        local choice exe
        have zenity || { usage; exit 1; }
        choice=$(zenity --list --title="$APP" --width=460 --height=460 \
          --text="What would you like to do?" --hide-header \
          --column=id --column=Action --hide-column=1 --print-column=1 \
          apps     "Launch an installed Windows app (Start Menu)" \
          run      "Run a Windows .exe / installer..." \
          saves    "Open universal saves folder" \
          drive    "Open a prefix C: drive..." \
          comps    "Add Windows components to a prefix..." \
          cfg      "Wine settings (winecfg)..." \
          joy      "Game controllers (joy.cpl)..." \
          resetp   "Reset a single game/app prefix..." \
          rebuildt "Rebuild the base template prefix" \
          log      "Show log" 2>/dev/null) || exit 0

        case "$choice" in
          apps)     open_installed_app ;;
          run)      exe=$(pick_program); if [ -n "$exe" ]; then run_program "$exe"; fi ;;
          saves)    mkdir -p "$SAVES_DIR"; xdg-open "$SAVES_DIR" ;;
          drive)    if select_prefix; then xdg-open "$PREFIX/drive_c"; fi ;;
          comps)    add_components ;;
          cfg)      prefix_tool winecfg ;;
          joy)      prefix_tool joy ;;
          resetp)   reset_single_prefix ;;
          rebuildt) rm -f "$TEMPLATE_HASH_FILE"; ensure_template ;;
          log)      xdg-open "$LOG_FILE" ;;
        esac
      }

      case "''${1:-}" in
        -h|--help)    usage; exit 0 ;;
        --run-inside) shift; run_inside "$@"; exit 0 ;;
      esac

      rotate_log
      trap 'progress_stop; rm -f "$RUN_LOG"' EXIT

      HOME_REAL=$(realpath -m -- "$HOME")
      SAVES_REAL=$(realpath -m -- "$SAVES_DIR")
      PREFIXES_REAL=$(realpath -m -- "$PREFIXES_DIR")

      # Font links and the C:\WebView2 link point into /nix/store, so those store
      # paths are shared into the Proton container read-only.
      RO_PATHS=("''${FONT_PKGS[@]}")
      if [ -n "$WEBVIEW2_ROOT" ]; then RO_PATHS+=("$WEBVIEW2_ROOT"); fi
      if [ "''${#RO_PATHS[@]}" -gt 0 ]; then
        RO_JOINED=$(IFS=:; printf '%s' "''${RO_PATHS[*]}")
        export PRESSURE_VESSEL_FILESYSTEMS_RO="''${PRESSURE_VESSEL_FILESYSTEMS_RO:+$PRESSURE_VESSEL_FILESYSTEMS_RO:}$RO_JOINED"
      fi
      if [ -n "$WEBVIEW2_DIR" ]; then
        export WEBVIEW2_BROWSER_EXECUTABLE_FOLDER='C:\WebView2'
        if [ "$WEBVIEW2_NO_GPU" = 1 ]; then
          export WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--no-sandbox --disable-gpu --disable-gpu-compositing --disable-direct-composition"
        fi
      fi

      migrate_legacy

      case "''${1:-}" in
        --no-gamescope) USE_GAMESCOPE=0; shift ;;
      esac

      case "''${1:-}" in
        "")                 menu ;;
        --apps)             open_installed_app ;;
        --winecfg)          prefix_tool winecfg "''${2:-}" ;;
        --controllers)      prefix_tool joy "''${2:-}" ;;
        --install)          shift; [ "$#" -gt 0 ] || { usage; exit 1; }
                            set_prefix "$INSTALLED_PREFIX_ID"; ensure_app_prefix; install_components "$@" ;;
        --saves)            mkdir -p "$SAVES_DIR"; exec xdg-open "$SAVES_DIR" ;;
        --reset-prefix)     reset_single_prefix ;;
        --rebuild-template) rm -f "$TEMPLATE_HASH_FILE"; ensure_template ;;
        --log)              exec xdg-open "$LOG_FILE" ;;
        --)                 shift; run_program "$@" ;;
        *)                  run_program "$@" ;;
      esac
    '';
  };

  mkItem = { name, desktopName, args ? "", withActions ? false }:
    pkgs.makeDesktopItem ({
      inherit name desktopName;
      comment = "Run Windows games and programs via CoW-cloned Proton prefixes";
      exec = "${uniwine}/bin/uniwine ${args}%f";
      icon = "applications-games";
      terminal = false;
      categories = [ "Game" ];
      mimeTypes = windowsMimeTypes;
    } // lib.optionalAttrs withActions {
      actions = {
        apps        = { name = "Installed Windows Apps"; exec = "${uniwine}/bin/uniwine --apps"; };
        saves       = { name = "Open saves folder"; exec = "${uniwine}/bin/uniwine --saves"; };
        controllers = { name = "Game controllers"; exec = "${uniwine}/bin/uniwine --controllers"; };
        reset       = { name = "Reset a game/app prefix"; exec = "${uniwine}/bin/uniwine --reset-prefix"; };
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
      description = "Enable Universal Wine and register it as the default opener for Windows executables.";
    };

    winetricks = mkOption {
      type = types.listOf types.str;
      default = [ "vcrun2022" "d3dx9" "d3dcompiler_43" ];
      description = ''
        Winetricks verbs pre-baked into the golden template prefix. Changing
        the list rebuilds the template the next time a new prefix is created;
        existing prefixes keep what they have.
      '';
    };

    fontPackages = mkOption {
      type = types.listOf types.package;
      default = [ pkgs.liberation_ttf ];
      description = "Font packages symlinked offline into C:\\windows\\Fonts of every prefix.";
    };

    webview2 = {
      cab = mkOption {
        type = types.nullOr types.path;
        default = null;
        example = lib.literalExpression ''
          pkgs.fetchurl {
            url = "https://msedge.sf.dl.delivery.mp.microsoft.com/.../Microsoft.WebView2.FixedVersionRuntime.139.0.3405.102.x64.cab";
            hash = "sha256-...";
          }
        '';
        description = ''
          Pinned Microsoft Edge WebView2 Fixed Version .cab archive. Extracted
          into the Nix store, linked to C:\WebView2 in every prefix, and passed
          to WebView2 apps without running EdgeUpdate. Give a fetchurl or a
          path literal (./file.cab, git-tracked in a flake); a quoted path
          string is not readable by the sandboxed build.
        '';
      };

      version = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "139.0.3405.102";
        description = "Version written to the EdgeUpdate pv registry value. null reads it from the folder name inside the .cab.";
      };

      disableGpu = mkOption {
        type = types.bool;
        default = true;
        description = "Pass --disable-gpu and related flags to WebView2's browser process under Wine (does not affect game DXVK).";
      };
    };

    protonPath = mkOption {
      type = types.nullOr types.str;
      default = "${pkgs.proton-ge-bin.steamcompattool}";
      defaultText = lib.literalExpression ''"$'' + ''{pkgs.proton-ge-bin.steamcompattool}"'';
      description = "Value for umu PROTONPATH (pinned GE-Proton, \"GE-Proton\", or null for UMU-Proton).";
    };

    savesFolder = mkOption {
      type = types.str;
      default = "Universal Wine Saves";
      description = "Folder in $HOME shared by every prefix for AppData, Documents, Saved Games, and registry snapshots.";
    };

    useContainerNsenter = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Set UMU_CONTAINER_NSENTER=1 on every launch, so a second program in a
        busy prefix enters the first program's container. umu then looks for a
        running container before every start, which adds about 5 s when there
        is none.
      '';
    };

    gamescope = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Run games inside fullscreen gamescope by default (installers skip it; windowed failures are remembered).";
      };

      resolution = mkOption {
        type = types.nullOr (types.strMatching "[0-9]+x[0-9]+");
        default = null;
        example = "2560x1440";
        description = "Explicit WxH resolution for gamescope; null auto-detects the active display.";
      };

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "--force-grab-cursor" ];
        description = "Extra flags passed to gamescope.";
      };
    };

    extraEnv = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = { PROTON_ENABLE_WAYLAND = "1"; MANGOHUD = "1"; };
      description = "Additional environment variables exported before launching.";
    };
  };

  config = mkIf cfg.enable {
    hardware.graphics = {
      enable = mkDefault true;
      enable32Bit = mkDefault true;
    };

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
