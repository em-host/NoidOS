# Pasted into the terminal scripts by ../nix-actions.nix.

terminal=(@terminal@)
flock=@flock@

pause() {
  echo
  read -r -p "Press Enter to close this window..." _ || true
}

password_hint() {
  echo "If it asks for your password, type it and press Enter."
  echo "Nothing shows while you type. That is normal."
}

stop() {
  echo
  echo "$1"
  pause
  exit 1
}

# A script redefines this to undo what must not outlive it (temporary files, helpers).
release() { :; }
trap 'release' EXIT

retry_or_close() {
  local key
  echo
  read -r -s -t 0.1 -N 10000 _ || true # keys pressed while it ran are not the answer
  printf '%s' "Press R to try again, or Enter to close this window..."
  while read -r -s -n 1 key && [ -n "$key" ]; do
    if [[ $key == [rR] ]]; then
      printf '\n\n\n'
      release # exec skips the EXIT trap
      export NIX_ACTIONS_RETRY=$$
      exec "$0"
    fi
  done
}

# Started from the menu: re-run inside a terminal so progress and sudo are visible.
if [ ! -t 0 ] || [ ! -t 1 ]; then
  exec "${terminal[@]}" "$0"
fi

# retry_or_close re-executes the script in the same process, which still holds the lock.
if [ "${NIX_ACTIONS_RETRY:-}" != "$$" ]; then
  exec 9>"${XDG_RUNTIME_DIR:-/tmp}/nix-actions.lock"
  if ! "$flock" -n 9; then
    echo "Another Nix action is already running in another window."
    pause
    exit 0
  fi
fi
unset NIX_ACTIONS_RETRY
