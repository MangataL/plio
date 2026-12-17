#!/bin/bash
# Package the exact ad-hoc app that passed check.sh --ci as a ZIP for in-app updates.
set -euo pipefail
cd "$(dirname "$0")/.."
version=${PLIO_VERSION:?Set PLIO_VERSION to the version without the v prefix}
app=dist/Plio.app
plist="$app/Contents/Info.plist"
[[ "$(plutil -extract PlioVersion raw "$plist")" == "$version" ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" == "${version%%-*}" ]]
[[ "$(lipo -archs "$app/Contents/MacOS/Plio")" == arm64 ]]
codesign --verify --strict --verbose "$app"
codesign -dv "$app" 2>&1 | grep -Fx 'Signature=adhoc'

tmp=$(mktemp -d "$PWD/dist/.plio-zip.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
ditto -c -k --sequesterRsrc --keepParent "$app" "$tmp/Plio.zip"
mv "$tmp/Plio.zip" "dist/Plio-$version-macOS-arm64.zip"
