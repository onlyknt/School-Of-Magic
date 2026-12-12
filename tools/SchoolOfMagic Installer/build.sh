#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
APP="School Of Magic Installer.app"

# No AppKit/Metal/external module dependencies: build directly with the installed Xcode toolchain.
xcrun --find swiftc >/dev/null
# Keep the Swift module cache (which records absolute source paths) outside the source tree,
# so a copied/shipped folder never carries this Mac's home path in build artifacts.
MODULE_CACHE="$(mktemp -d "${TMPDIR:-/tmp}/schoolofmagic-module-cache.XXXXXX")"
trap 'rm -rf "$MODULE_CACHE"' EXIT
swiftc -typecheck -warnings-as-errors -module-cache-path "$MODULE_CACHE" Sources/*.swift
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library -warnings-as-errors -module-cache-path "$MODULE_CACHE" \
    Sources/*.swift -o "$APP/Contents/MacOS/NUPStudio"
cp Info.plist "$APP/Contents/"
if [ -f AppIcon.icns ]; then cp AppIcon.icns "$APP/Contents/Resources/"; fi
# Bundled Hogwarts Legacy crest, passed to the pipeline as --icon. Required: the shipped
# app promises the crest, so a missing resource fails the build instead of shipping icon-less.
[ -f Resources/HogwartsLegacy-AppIcon.jpeg ] || { echo "[RED] missing Resources/HogwartsLegacy-AppIcon.jpeg — refusing to build an icon-less installer" >&2; exit 1; }
cp Resources/HogwartsLegacy-AppIcon.jpeg "$APP/Contents/Resources/"
plutil -lint "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"
# Personal-data guard: the shipped binary must not embed this Mac's home directory path.
if strings "$APP/Contents/MacOS/NUPStudio" | grep -qF "$HOME/"; then
    echo "[RED] built binary embeds $HOME — refusing to ship it" >&2
    exit 1
fi
printf 'Built %s — run with: open %s\n' "${PWD}/$APP" "$APP"
