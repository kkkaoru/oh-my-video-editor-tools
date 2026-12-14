#!/usr/bin/env bash
# Debug launch: the app never comes to the front, so a rebuild or a screenshot does not
# interrupt whatever is in front. Give it a path to also capture the app's window.
#
#   ./launch-debug.sh                     # relaunch in the background
#   ./launch-debug.sh ../../edits/work/mge/shot.png
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
app="${MGE_APP:-$HOME/Applications/MusicGenerateEditor.app}"
shot="${1:-}"

pkill -f "$app/Contents/MacOS/MusicGenerateEditor" 2>/dev/null || true
open -g -a "$app" --args --background

for _ in $(seq 1 40); do
    pgrep -f "$app/Contents/MacOS/MusicGenerateEditor" >/dev/null && break
    sleep 0.25
done
sleep 2

if [[ -n "$shot" ]]; then
    # screencapture only writes an absolute path, so resolve it against the caller's directory.
    case "$shot" in
        /*) ;;
        *) shot="$PWD/$shot" ;;
    esac
    swift "$here/../../edits/work/mge/window-shot.swift" MusicGenerateEditor "$shot"
fi
