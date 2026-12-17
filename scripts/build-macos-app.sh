#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

version=${PLIO_VERSION:-0.0.0}
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-(beta|rc)\.[0-9]+)?$ ]]; then
    echo "Invalid PLIO_VERSION: $version" >&2
    exit 2
fi

default_identity='Paste Local Development'
explicit_identity=0
identity="$default_identity"
keychain=${PLIO_CODESIGN_KEYCHAIN:-}

if [[ -n "${PLIO_CODESIGN_IDENTITY:-}" ]]; then
    identity="$PLIO_CODESIGN_IDENTITY"
    explicit_identity=1
fi

case "${1:-}" in
    '') ;;
    --adhoc)
        identity=-
        keychain=''
        explicit_identity=0
        ;;
    *) echo "Usage: $0 [--adhoc]" >&2; exit 2 ;;
esac

if [[ "$identity" != - ]]; then
    if [[ "$explicit_identity" -eq 1 ]]; then
        if [[ -n "$keychain" && ! -f "$keychain" ]]; then
            echo "Code-signing keychain not found: $keychain" >&2
            exit 1
        fi
    elif ! security find-certificate -c "$identity" >/dev/null 2>&1; then
        echo "No $identity certificate found. Building with an ad-hoc signature."
        identity=-
    fi
fi

./scripts/build-macos-ffi.sh
swift build --package-path apps/macos -c release --product Plio
products=$(swift build --package-path apps/macos -c release --show-bin-path)

mkdir -p dist
# The asset compiler can reuse a working directory from a different checkout.
tmp=$(mktemp -d "$PWD/dist/.paste-build.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
staged="$tmp/Plio.app"
bundle="$staged/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources"
install -m 755 "$products/Plio" "$bundle/MacOS/Plio"
install -m 644 apps/macos/Sources/PasteMacCore/Sounds/{Copy,Paste}.aiff "$bundle/Resources/"
install -m 644 LICENSE "$bundle/Resources/LICENSE"
if ! xcrun actool "$PWD/assets/Paste.icon" \
    --compile "$bundle/Resources" \
    --output-format human-readable-text \
    --notices --warnings --errors \
    --output-partial-info-plist "$tmp/icon-info.plist" \
    --app-icon Paste \
    --include-all-app-icons \
    --enable-on-demand-resources NO \
    --development-region en \
    --target-device mac \
    --minimum-deployment-target 26.0 \
    --platform macosx >"$tmp/actool.log" 2>&1; then
    cat "$tmp/actool.log" >&2
    exit 1
fi
cat > "$bundle/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>io.github.mangatal.plio</string>
    <key>CFBundleExecutable</key><string>Plio</string>
    <key>CFBundleName</key><string>Plio</string>
    <key>CFBundleDisplayName</key><string>Plio</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${version%%-*}</string>
    <key>CFBundleVersion</key><string>${version%%-*}</string>
    <key>PlioVersion</key><string>$version</string>
    <key>CFBundleIconFile</key><string>Paste</string>
    <key>CFBundleIconName</key><string>Paste</string>
    <key>LSUIElement</key><true/>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
</dict></plist>
PLIST
plutil -lint "$bundle/Info.plist"
codesign_args=(--force --sign "$identity")
if [[ -n "$keychain" && "$identity" != - ]]; then
    codesign_args+=(--keychain "$keychain")
fi
codesign "${codesign_args[@]}" "$staged"
codesign --verify --strict --verbose "$staged"
if [[ "$identity" != - ]]; then
    codesign -d -r- "$staged" 2>&1 | grep -Fq 'certificate leaf'
fi

# Both directories are on the same volume. A failed swap leaves the installed bundle intact.
swift - "$staged" dist/Plio.app <<'SWIFT'
import Darwin

let staged = CommandLine.arguments[1], destination = CommandLine.arguments[2]
if renamex_np(staged, destination, UInt32(RENAME_EXCL)) != 0 {
    guard errno == EEXIST, renamex_np(staged, destination, UInt32(RENAME_SWAP)) == 0 else {
        perror("publish Plio.app")
        exit(1)
    }
}
SWIFT
