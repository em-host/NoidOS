set -euo pipefail

flake_dir=@flakeDir@
gc_options=@gcOptions@
collect_garbage=@collectGarbage@
nix_store=@nixStore@
smartctl=@smartctl@
btrfs=@btrfs@
tune2fs=@tune2fs@
awk=@awk@
flatpak=@flatpak@       # empty when Flatpak is switched off
locations=(@locations@) # Flatpak's install locations on other drives
switch_config=/nix/var/nix/profiles/system/bin/switch-to-configuration
sudo=/run/wrappers/bin/sudo

@common@

repaired=()
problems=()
try_again=no
steps=0
log=$(mktemp)

step() {
  steps=$((steps + 1))
  echo
  echo "Step $steps of 7: $1..."
}

check_drives() {
  local probe disk target device status

  if ! probe=$("$sudo" env LC_ALL=C mktemp -p /nix/var/nix .repair.XXXXXX 2>&1); then
    if [[ $probe == *"Read-only file system"* ]]; then
      echo "The main drive is locked against writing. Linux does that when it finds damage in"
      echo "the drive's file system, and nothing can be repaired from here while it is locked."
      stop "Copy your important files to another drive, then restart. If it locks itself again, the file system, the drive or the memory needs a look."
    fi
    problems+=("The main drive does not take new files: $probe")
  else
    "$sudo" rm -f "$probe"
  fi

  while read -r disk; do
    status=0
    "$sudo" "$smartctl" -H "$disk" </dev/null >/dev/null 2>&1 || status=$?
    if ((status & 8)); then # the drive's own verdict
      problems+=("The drive $(lsblk -dno MODEL "$disk" | xargs) ($disk) reports that it is failing. Copy your files to another drive now, and replace it.")
    fi
  done < <(lsblk -dpnro NAME,TYPE,RM | "$awk" '$2 == "disk" && $3 == 0 && $1 !~ /zram/ { print $1 }')

  while read -r _ target; do
    target=$(printf '%b' "$target")
    if ! "$sudo" "$btrfs" device stats --check "$target" </dev/null >/dev/null 2>&1; then
      # Shows the counters and starts them at zero again, so the next Repair only sees new errors.
      "$sudo" "$btrfs" device stats --reset "$target" </dev/null | grep -v ' 0$' || true
      problems+=("The drive at $target has had read or write errors. If Repair says this again next time, the drive or the memory is failing.")
    fi
  done < <(findmnt -rnt btrfs -o UUID,TARGET | sort -uk1,1)

  while read -r device target; do
    if "$sudo" "$tune2fs" -l "$device" </dev/null 2>/dev/null | grep '^Filesystem state:.*errors' >/dev/null; then
      problems+=("The file system at $(printf '%b' "$target") has errors. Restart the computer: it repairs them while it starts.")
    fi
  done < <(findmnt -rnvt ext4,ext3,ext2 -o SOURCE,TARGET | sort -uk1,1)
}

reset_nix_files() {
  if [ -n "$(find "$flake_dir" ! -user "$(id -un)" -print -quit 2>/dev/null)" ]; then
    "$sudo" chown -R "$(id -un):$(id -gn)" "$flake_dir"
    repaired+=("Parts of the configuration folder belonged to the system instead of you.")
  fi

  # Only downloads and results that Nix fetches or works out again.
  "$sudo" rm -rf -- "$HOME/.cache/nix" /root/.cache/nix

  # .links holds every file of the store once more, so that identical files can share their
  # space. A single bad entry in it stops both the clean-up and the check below, so it goes;
  # the last step makes a new one from checked files. The store is mounted read-only: the
  # change stays inside this private mount namespace.
  if ! "$sudo" unshare --mount sh -c '
    mount -o remount,rw,bind /nix/store 2>/dev/null
    rm -rf /nix/store/.links'; then
    problems+=("Some files in /nix/store cannot be removed, which means the drive's file system is damaged. Copy your files to another drive.")
  fi
}

store_path_is_good() {
  "$sudo" "$nix_store" --verify-path "$1" </dev/null >/dev/null 2>&1
}

check_store() {
  local total path status=0 failed=0
  local -a damaged
  total=$(find /nix/store -mindepth 1 -maxdepth 1 | wc -l)

  # An error about an unreadable file does not say which one; -v names the program just before it.
  "$sudo" nice -n 19 "$nix_store" --verify --check-contents --repair -v 2>&1 |
    "$awk" -v total="$total" -v damaged="$log" '
      function store_path() { return match($0, /\/nix\/store\/[^\047"]+/) ? substr($0, RSTART, RLENGTH) : "" }
      /^checking contents of / {
        path = store_path()
        if (++n % 20 == 0 && n <= total) { printf "\r  %d %%", n * 100 / total; fflush() }
        next
      }
      /^path .* was modified!/ || /^path .* still has valid referrers/ { print store_path() > damaged }
      /^error:/ && path != "" { print path > damaged }
      { printf "\r%s\n", $0; fflush() }
      END { printf "\r         \r" }' || status=$?

  # Nix leaves unreadable programs alone, and does not report it when a replacement fails to build.
  mapfile -t damaged < <(sort -u "$log")
  for path in "${damaged[@]}"; do
    store_path_is_good "$path" && continue
    echo "Replacing $path..."
    "$sudo" "$nix_store" --repair-path "$path" </dev/null || true
    store_path_is_good "$path" || failed=$((failed + 1))
  done

  if [ "${#damaged[@]}" -gt "$failed" ]; then
    repaired+=("Damaged programs replaced: $((${#damaged[@]} - failed)).")
  fi
  if [ "$failed" -gt 0 ]; then
    problems+=("Damaged programs that could not be replaced: $failed. Check the internet connection and try again; if that does not help, Rebuild & Update brings newer versions of them.")
    try_again=yes
  fi
  if [ "${#damaged[@]}" -gt 0 ]; then
    problems+=("Damaged files come from somewhere. If Repair finds new ones next time, have the memory and the drive tested.")
  elif [ "$status" -ne 0 ]; then
    problems+=("The programs could not all be checked (see above). Let whoever looks after this system know.")
  fi
}

repair_boot() {
  local removed
  # NixOS never compares the kernels it copied to /boot with the originals again.
  removed=$("$sudo" bash -s <<'EOF'
for file in /nix/var/nix/profiles/system-*-link/{kernel,initrd}; do
  original=$(readlink -e "$file") || continue
  copy=${original#/nix/store/}
  copy=/boot/kernels/${copy//\//-}
  if [ -f "$copy" ] && ! cmp -s "$original" "$copy"; then
    rm -f "$copy"
    echo "$copy"
  fi
done
EOF
  ) || true
  if "$sudo" env NIXOS_INSTALL_BOOTLOADER=1 "$switch_config" boot; then
    [ -z "$removed" ] || repaired+=("Damaged boot files replaced: $(wc -l <<<"$removed").")
  else
    problems+=("The boot menu could not be written again (see above). Do not restart before a Rebuild worked.")
  fi
}

repair_flatpak() {
  local id
  [ -n "$flatpak" ] || return 0
  "$sudo" "$flatpak" repair --system || problems+=("The apps from the app store could not be checked (see above).")
  for id in "${locations[@]}"; do
    "$sudo" "$flatpak" repair --installation="$id" || problems+=("The apps on the drive \"$id\" could not be checked. Is it connected?")
  done
  if [ -d "$HOME/.local/share/flatpak/repo" ]; then
    "$flatpak" repair --user || true
  fi
}

list_lines() {
  local line
  for line in "$@"; do
    printf '%s\n' "$line" | fold -s -w 84 | sed '1s/^/  - /; 2,$s/^/    /'
  done
}

echo "Repairing NixOS"
echo "This checks the drives, every program and the boot files, and replaces what is damaged."
echo "Your own files are not changed. It can take half an hour or more."
echo
password_hint
echo
"$sudo" -v || stop "Nothing was done: this needs your password."

# Some steps take longer than sudo remembers the password.
(while sleep 50; do "$sudo" -n -v || exit; done) >/dev/null 2>&1 9>&- &
keep_awake=$!
release() {
  kill "$keep_awake" 2>/dev/null || true
  rm -f "$log"
}

step "checking the drives"
check_drives

step "putting Nix's own files in order"
reset_nix_files

step "removing old system versions and programs nobody uses"
read -r -a gc_args <<<"$gc_options"
"$sudo" "$collect_garbage" "${gc_args[@]}" ||
  problems+=("Not everything that nobody uses could be removed (see above).")

step "checking every program for damage (this is the long one)"
check_store

step "checking the boot files and writing the boot menu again"
repair_boot

step "checking the apps from the app store"
repair_flatpak

step "letting identical files share their space"
"$sudo" nice -n 19 "$nix_store" --optimise ||
  problems+=("Identical files could not all share their space (see above). That only costs some space.")

stopped=$(systemctl --failed --plain --no-legend | cut -d' ' -f1 | paste -sd' ')
if [ -n "$stopped" ]; then
  problems+=("Parts of the system that stopped with an error: $stopped. A restart usually brings them back.")
fi

echo
if [ "${#repaired[@]}" -eq 0 ] && [ "${#problems[@]}" -eq 0 ]; then
  echo "Done. Everything is in order, nothing was damaged."
  echo "If something still does not work, restart the computer and then Rebuild."
  pause
  exit 0
fi
if [ "${#repaired[@]}" -gt 0 ]; then
  echo "Repaired:"
  list_lines "${repaired[@]}"
  echo
fi
if [ "${#problems[@]}" -gt 0 ]; then
  echo "Still needs attention:"
  list_lines "${problems[@]}"
  echo
fi
echo "Done. Restart the computer so that everything uses the repaired files."
if [ "$try_again" = yes ]; then
  retry_or_close
else
  pause
fi
