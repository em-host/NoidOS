# Runs nixpkgs' ComfyUI the way a normal install runs: from a writable copy, with a writable
# package folder layered over the Nix one, so custom nodes can install what they need.
# Set by the Nix wrapper: COMFY_APP, COMFY_INTERPRETER, COMFY_SITE, COMFY_BASE,
# COMFY_FONT_DIRS, PIP_CONSTRAINT (every package NixOS provides, pinned to its version).

base="${COMFY_BASE:-$HOME/.config/comfy-ui}"
args=()
while (($#)); do
  case "$1" in
    --base-directory=*) base="${1#*=}"; shift ;;
    --base-directory) base="${2:?--base-directory needs a folder}"; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
base="${base%/}"
unset PYTHONPATH

log() { printf 'comfyui: %s\n' "$*" >&2; }

pyver=$("$COMFY_INTERPRETER" -c 'import sys; print("%d.%d" % sys.version_info[:2])')
app="$base/.comfyui-app"
venv="$base/.venv-python$pyver"
site="$venv/lib/python$pyver/site-packages"
state="$venv/noid-requirements"
python="$venv/bin/python"
mkdir -p "$base/custom_nodes" "$base/fonts" "$venv/bin" "$site" "$state"

# Some custom nodes write into ComfyUI's own folder (read-only in the Nix store), so it
# runs from a copy that is replaced whenever the package changes.
if [[ "$(cat "$app/.nix-source" 2>/dev/null || true)" != "$COMFY_APP" ]]; then
  log "preparing $COMFY_APP"
  rm -rf "$app"
  cp -r --no-preserve=mode "$COMFY_APP" "$app"
  printf '%s\n' "$COMFY_APP" > "$app/.nix-source"
fi

# A plain venv on the bare interpreter; the .pth file appends NixOS's packages after the
# venv's own, so pip sees them as installed and only adds what is missing.
printf 'home = %s\ninclude-system-site-packages = false\nversion = %s\n' \
  "$(dirname "$COMFY_INTERPRETER")" "$pyver" > "$venv/pyvenv.cfg"
for name in python python3 "python$pyver"; do
  ln -sfn "$COMFY_INTERPRETER" "$venv/bin/$name"
done
printf "import site; site.addsitedir('%s')\n" "$COMFY_SITE" > "$site/nixpkgs-env.pth"

# comfyui-nix linked its bundled nodes and fonts from the Nix store. Dead links are removed;
# the bundled nodes come back as normal, writable clones of the same projects.
declare -A bundled=(
  [ComfyUI-Impact-Pack]=ltdrdata/ComfyUI-Impact-Pack
  [rgthree-comfy]=rgthree/rgthree-comfy
  [ComfyUI-KJNodes]=kijai/ComfyUI-KJNodes
  [ComfyUI-GGUF]=city96/ComfyUI-GGUF
  [ComfyUI-LTXVideo]=Lightricks/ComfyUI-LTXVideo
  [ComfyUI-Florence2]=kijai/ComfyUI-Florence2
  [ComfyUI_bitsandbytes_NF4]=comfyanonymous/ComfyUI_bitsandbytes_NF4
  [x-flux-comfyui]=XLabs-AI/x-flux-comfyui
  [ComfyUI-MMAudio]=kijai/ComfyUI-MMAudio
  [PuLID_ComfyUI]=cubiq/PuLID_ComfyUI
  [ComfyUI-WanVideoWrapper]=kijai/ComfyUI-WanVideoWrapper
)
for link in "$base"/custom_nodes/* "$base"/fonts/*; do
  if [[ ! -L "$link" || -e "$link" || "$(readlink "$link")" != /nix/store/* ]]; then
    continue
  fi
  name="${link##*/}"
  repo="${bundled[$name]:-}"
  if [[ -n "$repo" && "$link" == "$base/custom_nodes/$name" ]]; then
    download="$base/custom_nodes/.$name.download"
    rm -rf "$download"
    if git clone --quiet --depth 1 "https://github.com/$repo" "$download"; then
      rm -f "$link"
      mv "$download" "$link"
      log "restored $name as a normal custom node"
    else
      rm -rf "$download"
      log "could not download $name; trying again next start"
    fi
  else
    rm -f "$link"
  fi
done
rm -f "$base/custom_nodes/.comfy-bundled"

# Nodes such as mikey_nodes list the fonts in <base>/fonts.
IFS=: read -r -a font_dirs <<< "$COMFY_FONT_DIRS"
for dir in "${font_dirs[@]}"; do
  for font in "$dir"/*.ttf; do
    if [[ -e "$font" && ! -e "$base/fonts/${font##*/}" ]]; then
      ln -s "$font" "$base/fonts/"
    fi
  done
done

# Each node's requirements.txt is installed once per change of the file. A failed attempt
# is retried the next day, not on every start.
today=$(date +%F)
for req in "$base"/custom_nodes/*/requirements.txt; do
  [[ -f "$req" ]] || continue
  dir="${req%/requirements.txt}"
  node="${dir##*/}"
  sum=$(sha256sum "$req")
  sum="${sum%% *}"
  if [[ "$(cat "$state/$node" 2>/dev/null || true)" == "$sum" ||
        "$(cat "$state/$node.failed" 2>/dev/null || true)" == "$sum $today" ]]; then
    continue
  fi
  log "installing what $node needs"
  if (cd "$dir" && "$python" -m pip install --quiet -r requirements.txt); then
    printf '%s\n' "$sum" > "$state/$node"
    rm -f "$state/$node.failed"
  else
    # One requirement pip cannot meet (often a CUDA-only package, or a version NixOS pins
    # differently) makes it skip the whole file, so the rest go in one at a time.
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%% #*}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      if [[ -z "$line" || "$line" == [#-]* ]]; then
        continue
      fi
      if ! (cd "$dir" && "$python" -m pip install --quiet "$line"); then
        log "$node: could not install $line"
      fi
    done < "$req"
    printf '%s %s\n' "$sum" "$today" > "$state/$node.failed"
  fi
done

# A forced reinstall could still put a PyPI copy of a NixOS package (say a CUDA torch) in
# front of the NixOS one; such copies are removed before ComfyUI starts.
"$python" - "$site" "$PIP_CONSTRAINT" <<'PY'
import importlib.metadata as md
import re
import subprocess
import sys

def norm(name):
    return re.sub(r"[-_.]+", "-", name).lower()

with open(sys.argv[2]) as pins:
    nix = {norm(line.split("==")[0]) for line in pins if "==" in line}
names = {d.metadata["Name"] for d in md.distributions(path=[sys.argv[1]])}
shadow = sorted(n for n in names if n and norm(n) in nix)
if shadow:
    print("comfyui: removing copies of packages NixOS provides:", *shadow, file=sys.stderr)
    subprocess.run([sys.executable, "-m", "pip", "uninstall", "--yes", "--quiet", *shadow], check=False)
PY

# AMD: nixpkgs builds AOTriton (PyTorch's fast attention) itself and cannot build every
# kernel; on a 7900 XT (gfx1100) that gave black or noise images, and an automatic test of
# a few sizes did not prevent it. ComfyUI therefore uses its own split attention, and the
# fast kernels are switched off for custom nodes that call PyTorch directly (noid-amd-attention).
node="$base/custom_nodes/noid-amd-attention"
rm -f "$state"/attention-*
if [[ -n "${COMFY_ROCM:-}" ]]; then
  mkdir -p "$node"
  cp --no-preserve=mode "$COMFY_ATTENTION_NODE" "$node/__init__.py"
  export COMFY_SDPA_DISABLE="flash mem_efficient"
  attention_flag=""
  for arg in "${args[@]}"; do
    if [[ "$arg" == --use-*attention ]]; then
      attention_flag=1
    fi
  done
  if [[ -z "$attention_flag" ]]; then
    args+=(--use-split-cross-attention)
  fi
else
  rm -rf "$node"
fi

exec "$python" "$app/main.py" --base-directory "$base" "${args[@]}"
