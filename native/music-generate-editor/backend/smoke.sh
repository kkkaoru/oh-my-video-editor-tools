#!/usr/bin/env bash
# End-to-end smoke test of the runtime the app drives, without the UI:
# one short song with ACE Music, then MIDI from MuScriptor, then read that MIDI back.
# Writes into the project's own work root; prints the artifacts it kept.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
runtime="${MGE_RUNTIME:-/Volumes/m.2-ssd/movie/replay-work/music-generate-editor}"
python="$runtime/venv/bin/python"
out="$root/edits/work/music-generate-editor-smoke"
rm -rf "$out"
mkdir -p "$out"

export HF_HOME="$runtime/hf"
"$python" -c "import acemusic, muscriptor, mlx; print('imports ok')"

# 12 s of instrumental piano so the check stays short; the model decides the real length.
"$python" -m acemusic.generate \
    --models "$runtime/models" \
    --target "$runtime/models/lm-mlx-4bit" \
    --dit "$runtime/models/dit" \
    --decoder "$runtime/models/decoder" \
    --backend mlx --lm-backend mlx --bits 4 \
    --caption "solo jazz piano, warm, slow" --duration 12 --seed 7 \
    --out "$out/ace" --quiet

audio="$(find "$out/ace" -name music.wav -type f | head -1)"
[[ -n "$audio" ]] || { printf 'no music.wav\n' >&2; exit 1; }

"$python" -m muscriptor transcribe "$audio" --output "$out/score.mid" --model medium --device mps

ls -l "$audio" "$out/score.mid"
printf 'audio: %s\nmidi: %s\n' "$audio" "$out/score.mid"
