#!/usr/bin/env bash
# Acquire the pinned Remaster DRUNet student ONNX and its isolated inference environment.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$repo"
UV_PROJECT_ENVIRONMENT="$repo/edits/.venv-block-noise" \
  uv sync --locked --extra block-noise --no-dev --no-install-project
PYTHONPATH=src edits/.venv-block-noise/bin/python -m replay.block_noise_ml acquire "$@"
