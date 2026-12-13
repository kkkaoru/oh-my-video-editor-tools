#!/usr/bin/env bash
# Provides a repo-local ffmpeg with the macOS GPU (VideoToolbox) filter paths compiled in, and
# prints its path. Idempotent: it rebuilds only when the recipe or the source version changes, or
# when the installed binary no longer passes the GPU check, so repeated calls cost one exec.
#
# Homebrew's ffmpeg 9.0.2 already has scale_vt/transpose_vt/yadif_videotoolbox, so this build adds
# nothing for those; it exists to pin one binary that the repository can rely on and to verify the
# GPU paths mechanically. overlay_videotoolbox does not exist upstream (9.0.2 ships only
# vf_scale_vt.c, vf_transpose_vt.c and vf_yadif_videotoolbox.m), and libplacebo needs libplacebo
# plus a Vulkan driver, neither of which is installed, so both stay off until they are.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work="$root/edits/work/tools/ffmpeg-gpu"
version=9.0.2
flags="--enable-videotoolbox --enable-audiotoolbox --disable-doc --disable-ffplay --disable-network"
filters="scale_vt transpose_vt yadif_videotoolbox hwupload"
encoders="hevc_videotoolbox h264_videotoolbox"
key="ffmpeg-$version $flags filters=$filters encoders=$encoders"
binary="$work/bin/ffmpeg"

# True when the installed binary is the one this recipe describes and its GPU paths answer.
built() {
  [ -x "$binary" ] || return 1
  [ "$(cat "$work/build-key" 2>/dev/null || true)" = "$key" ] || return 1
  local listing
  listing=$("$binary" -hide_banner -filters 2>/dev/null) || return 1
  local name
  for name in $filters; do
    grep -q " $name " <<<"$listing" || return 1
  done
  "$binary" -hide_banner -hwaccels 2>/dev/null | grep -qx videotoolbox || return 1
  # -allow_sw 0 makes the encode fail instead of silently falling back to software, so this one
  # frame is proof that the media engine, not the CPU, encoded it.
  local codec
  for codec in hevc_videotoolbox h264_videotoolbox; do
    "$binary" -v error -nostdin -f lavfi -i testsrc=size=64x64:rate=30:duration=0.1 \
      -c:v "$codec" -allow_sw 0 -f null - >/dev/null 2>&1 || return 1
  done
}

if built; then
  echo "$binary"
  exit 0
fi

mkdir -p "$work/src"
src="$work/src/ffmpeg-$version"
tarball="$work/src/ffmpeg-$version.tar.xz"
[ -f "$tarball" ] || curl -fsSL "https://ffmpeg.org/releases/ffmpeg-$version.tar.xz" -o "$tarball"
[ -d "$src" ] || tar -xJf "$tarball" -C "$work/src"

cd "$src"
# shellcheck disable=SC2086  # the flags are separate configure arguments
./configure --prefix="$work" $flags
make -j"$(sysctl -n hw.ncpu)"
make install
printf '%s' "$key" >"$work/build-key"

built || { echo "ffmpeg-gpu: the built binary fails the GPU check" >&2; exit 1; }
echo "$binary"
