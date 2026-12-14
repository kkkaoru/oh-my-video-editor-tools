#!/usr/bin/env bash
# Builds MusicGenerateEditor.app, generates its icon, and installs it into ~/Applications.
# All build scratch stays in edits/work/music-generate-editor-build inside the checkout.
set -euo pipefail
umask 077
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
package="$root/native/music-generate-editor"
work="$root/edits/work/music-generate-editor-build"
install_root="${MGE_INSTALL_DIR:-$HOME/Applications}"

for directory in "$package/.build" "$work" "$work"/{tmp,cache,config,module-cache}; do
    if [[ -L "$directory" || ( -e "$directory" && ! -d "$directory" ) ]]; then
        printf 'Build storage must be a real directory: %s\n' "$directory" >&2
        exit 1
    fi
    mkdir -p "$directory"
done
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp"
export XDG_CACHE_HOME="$work/cache"
export CLANG_MODULE_CACHE_PATH="$work/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$work/module-cache"

cd "$package"
swift build -c release --scratch-path "$package/.build" \
    --cache-path "$work/cache" --config-path "$work/config" \
    --manifest-cache local -Xswiftc -warnings-as-errors --product MusicGenerateEditor
bin="$(swift build -c release --scratch-path "$package/.build" \
    --cache-path "$work/cache" --config-path "$work/config" \
    --manifest-cache local --show-bin-path)/MusicGenerateEditor"

if [[ ! -f "$package/App/AppIcon.icns" || "$package/App/GenerateIcon.swift" -nt "$package/App/AppIcon.icns" ]]; then
    swift "$package/App/GenerateIcon.swift" "$package/App/AppIcon.icns" >/dev/null
fi

mkdir -p "$install_root"
app="$install_root/MusicGenerateEditor.app"
stage="$work/MusicGenerateEditor.app"
rm -rf "$stage"
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Resources"
cp "$bin" "$stage/Contents/MacOS/MusicGenerateEditor"
cp "$package/App/Info.plist" "$stage/Contents/Info.plist"
cp "$package/App/AppIcon.icns" "$stage/Contents/Resources/AppIcon.icns"
# A stable identity matters: macOS ties the removable-volume permission to the signature, so an
# ad-hoc signature (whose hash changes every build) loses the grant on each install. Use the
# development certificate when the keychain has one, and ad-hoc only as a last resort.
# Two certificates share this name (one is revoked), so sign by the hash of the valid one.
identity="$(
    security find-identity -v -p codesigning \
        | grep -F "Apple Development: oc.kacru@me.com (5J88QC5DQJ)" \
        | grep -v CSSMERR | head -1 | awk '{print $2}'
)"
identity="${identity:--}"
codesign --force --sign "$identity" "$stage" >/dev/null
printf 'signed with %s\n' "$identity"

rm -rf "$app"
mv "$stage" "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
