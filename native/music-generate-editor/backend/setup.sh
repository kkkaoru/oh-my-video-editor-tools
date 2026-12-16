#!/usr/bin/env bash
# Prepare the Python inference runtime this app drives: a uv environment holding ACE Music
# V1 Flash, YuE2-3B and Magenta RealTime (plus MuScriptor), and their weights. Everything
# large goes to one runtime root so the boot volume stays untouched.
# MGE_BACKENDS selects what to install: a comma list of ace,yue2,magenta (default: all).
set -euo pipefail
backend="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
runtime="${MGE_RUNTIME:-/Volumes/m.2-ssd/movie/replay-work/music-generate-editor}"
models="$runtime/models"
venv="$runtime/venv"
python="$venv/bin/python"
hf_home="$runtime/hf"
backends="${MGE_BACKENDS:-ace,yue2,magenta}"
has_backend() { [[ ",$backends," == *",$1,"* ]]; }

mkdir -p "$runtime" "$models" "$hf_home"
# The full runtime holds tens of GB of weights; refuse a volume that cannot take them.
needed=30
if has_backend yue2 && has_backend magenta; then needed=60; fi
available=$(df -g "$runtime" | awk 'NR==2 {print $4}')
if (( available < needed )); then
    printf 'Need at least %s GB free on %s, found %s GB.\n' "$needed" "$runtime" "$available" >&2
    exit 1
fi

if [[ ! -x "$python" ]]; then
    uv venv --python 3.12 "$venv"
fi
# The vendored package is ACE Music V1 Flash's own `acemusic` module, unmodified.
# Installed (not editable) so the app needs only the venv, not this checkout.
if has_backend ace; then
    uv pip install --python "$python" "$backend/vendor"
    uv pip install --python "$python" \
        "mlx>=0.32.5" "mlx-lm>=0.32.2" "mlx-dspark==0.21.3"
    uv pip install --python "$python" "muscriptor==0.4.0"
fi

if has_backend yue2; then
    # yue2_infer ships inside the YuE2-3B repository; it pins torch/transformers for macOS.
    hf download m-a-p/YuE2-3B --local-dir "$runtime/wheels" \
        --include "yue2_infer-*.whl"
    uv pip install --python "$python" "$runtime"/wheels/yue2_infer-*.whl
fi

if has_backend magenta; then
    uv pip install --python "$python" "magenta-rt[mlx]==3.0.0"
fi

export HF_HOME="$hf_home"

if has_backend ace; then
    # The 4-bit MLX language model, DiT, decoder and DSpark drafter: the set Apple silicon loads.
    hf download ACE-Music/ACE-Music-V1-Flash --local-dir "$models" \
        --include "lm-mlx-4bit/*" "dit/*" "decoder/*" "drafter/*"

    # MuScriptor's weights are gated (CC BY-NC 4.0); the token comes from `hf auth login`.
    "$python" - <<'PY'
from huggingface_hub import snapshot_download
print(snapshot_download("MuScriptor/muscriptor-medium"))
PY
fi

if has_backend yue2; then
    # The package reads models/YuE2-3B and models/YuE2-Vae (its own file boundary).
    hf download m-a-p/YuE2-3B --local-dir "$models/YuE2-3B" \
        --include "config.json" "generation_config.json" "yue2_generation_config.json" \
            "weights_manifest.json" "model.safetensors" "model-*.safetensors" \
            "qwen.tiktoken" "modeling_yue2.py" "modeling_vae.py" "LICENSE" \
            "THIRD_PARTY_NOTICES.md" "licenses/*"
    hf download m-a-p/YuE2-Vae --local-dir "$models/YuE2-Vae" \
        --include "config.json" "weights_manifest.json" "model.safetensors" \
            "model-*.safetensors" "modeling_vae.py" "LICENSE" \
            "THIRD_PARTY_NOTICES.md" "licenses/*"
fi

if has_backend magenta; then
    export MAGENTA_HOME="$models"
    "$python" -m magenta_rt.cli models init --download-path "$models/magenta-rt-v3"
    "$python" -m magenta_rt.cli models download mrt2_base \
        --download-path "$models/magenta-rt-v3"
    "$python" -m magenta_rt.cli models download mrt3_base --a2a \
        --download-path "$models/magenta-rt-v3"
fi

printf 'runtime: %s\n' "$runtime"
du -sh "$models" "$venv"
