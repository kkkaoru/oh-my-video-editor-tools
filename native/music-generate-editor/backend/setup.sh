#!/usr/bin/env bash
# Prepare the Python inference runtime this app drives: a uv environment holding the
# vendored ACE Music V1 Flash package, its MLX backend and MuScriptor, plus the model
# weights. Everything large goes to one runtime root so the boot volume stays untouched.
set -euo pipefail
backend="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
runtime="${MGE_RUNTIME:-/Volumes/m.2-ssd/movie/replay-work/music-generate-editor}"
models="$runtime/models"
venv="$runtime/venv"
python="$venv/bin/python"
hf_home="$runtime/hf"

mkdir -p "$runtime" "$models" "$hf_home"
# The runtime root holds ~10 GB of weights; refuse a volume that cannot take them.
available=$(df -g "$runtime" | awk 'NR==2 {print $4}')
if (( available < 30 )); then
    printf 'Need at least 30 GB free on %s, found %s GB.\n' "$runtime" "$available" >&2
    exit 1
fi

if [[ ! -x "$python" ]]; then
    uv venv --python 3.12 "$venv"
fi
# The vendored package is ACE Music V1 Flash's own `acemusic` module, unmodified.
# Installed (not editable) so the app needs only the venv, not this checkout.
uv pip install --python "$python" "$backend/vendor"
uv pip install --python "$python" \
    "mlx>=0.32.5" "mlx-lm>=0.32.2" "mlx-dspark==0.21.3"
uv pip install --python "$python" "muscriptor==0.4.0"

export HF_HOME="$hf_home"
# The 4-bit MLX language model, DiT, decoder and DSpark drafter: the set Apple silicon loads.
hf download ACE-Music/ACE-Music-V1-Flash --local-dir "$models" \
    --include "lm-mlx-4bit/*" "dit/*" "decoder/*" "drafter/*"

# MuScriptor's weights are gated (CC BY-NC 4.0); the token comes from `hf auth login`.
"$python" - <<'PY'
from huggingface_hub import snapshot_download
print(snapshot_download("MuScriptor/muscriptor-medium"))
PY

printf 'runtime: %s\n' "$runtime"
du -sh "$models" "$venv"
