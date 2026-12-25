#!/usr/bin/env bash
# Watch a channel's /streams tab and start the live capture as soon as a new stream goes live.
# Usage: scripts/youtube-live-watch.sh CHANNEL_URL [--known ID ...] [--display DISPLAY]
#        [--defaults FILE] [--poll-seconds N]
# The capture runs in its own tmux-job (live-<id lowercased>) on the requested YouTube queue;
# each chunk it publishes is marked urgent so the machine-wide leases serve it first.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$repo"
channel="${1:?usage: scripts/youtube-live-watch.sh CHANNEL_URL [options]}"
shift
ffmpeg="$(brew --prefix ffmpeg-full)/bin/ffmpeg"
ffprobe="$(brew --prefix ffmpeg-full)/bin/ffprobe"
exec .venv/bin/python -m replay.youtube_live \
  --work edits/work/youtube-live \
  --root /Volumes/m.2-ssd/movie/youtube \
  --queue edits/work/recording-pipeline/requested-youtube-queue.json \
  --ffmpeg "$ffmpeg" --ffprobe "$ffprobe" \
  watch --channel "$channel" \
  --defaults edits/work/recording-pipeline/DEFAULTS-v1.json "$@"
