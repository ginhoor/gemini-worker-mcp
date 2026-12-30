#!/bin/bash
set -euo pipefail

# Build and sign Gemini Worker.app (macOS-only menu-bar queue & Accessibility runner).
# Usage: bash scripts/build.sh [--check-only] [--ad-hoc] [--universal] [--out DIR] [--sign-identity NAME] [--bundle-id ID] [--version VER]

check_only=0
ad_hoc=0
universal=0
dist_dir="${GEMINI_WORKER_DIST_DIR:-$HOME/.local/share/gemini-worker-mcp/dist}"
sign_identity="${GEMINI_WORKER_SIGN_IDENTITY:-}"
bundle_id="${GEMINI_WORKER_BUNDLE_ID:-io.github.ginhoor.gemini-worker}"
script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
cd "$repo_root"

if [[ ! -f "$repo_root/VERSION" ]]; then
    echo "Missing VERSION file at $repo_root/VERSION" >&2
    exit 1
fi
app_version=$(tr -d ' \t\r\n' < "$repo_root/VERSION")
app_build="72"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check-only)
            check_only=1
            shift
            ;;
        --ad-hoc)
            ad_hoc=1
            shift
            ;;
        --universal)
            universal=1
            shift
            ;;
        --out)
            dist_dir="$2"
            shift 2
            ;;
        --sign-identity)
            sign_identity="$2"
            shift 2
            ;;
        --bundle-id)
            bundle_id="$2"
            shift 2
            ;;
        --version)
            app_version="${2#v}"
            shift 2
            ;;
        *)
            echo "Usage: $0 [--check-only] [--ad-hoc] [--universal] [--out DIR] [--sign-identity NAME] [--bundle-id ID] [--version VER]" >&2
            exit 2
            ;;
    esac
done

# Verify VERSION matches workerAppVersion in App/L10n.swift to prevent version drift.
swift_ver=$(awk -F'"' '/^let workerAppVersion = / {print $2; exit}' App/L10n.swift)
if [[ -n "$swift_ver" && "$swift_ver" != "$app_version" ]]; then
    echo "Version mismatch: VERSION='$app_version' vs App/L10n.swift='$swift_ver'" >&2
    exit 1
fi

stage=$(mktemp -d "${TMPDIR:-/tmp}/gemini-worker-build.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

app="$stage/Gemini Worker.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$stage/Worker.iconset"

for n in 16 32 128 256 512; do
    sips -z "$n" "$n" App/Icon.png --out "$stage/Worker.iconset/icon_${n}x${n}.png" >/dev/null
    sips -z "$((n*2))" "$((n*2))" App/Icon.png --out "$stage/Worker.iconset/icon_${n}x${n}@2x.png" >/dev/null
done
if ! iconutil -c icns "$stage/Worker.iconset" -o "$app/Contents/Resources/Worker.icns" 2>/dev/null; then
    echo "Warning: iconutil failed; falling back to Python ICNS writer." >&2
    /usr/bin/python3 - "$stage/Worker.iconset" "$app/Contents/Resources/Worker.icns" <<'PY'
import pathlib, struct, sys
iconset, out_path = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
chunks = []
for tag, name in (
    (b"icp4", "icon_16x16.png"),
    (b"icp5", "icon_32x32.png"),
    (b"ic07", "icon_128x128.png"),
    (b"ic08", "icon_256x256.png"),
    (b"ic09", "icon_512x512.png"),
    (b"ic10", "icon_512x512@2x.png"),
):
    data = (iconset / name).read_bytes()
    chunks.append(tag + struct.pack(">I", 8 + len(data)) + data)
body = b"".join(chunks)
out_path.write_bytes(b"icns" + struct.pack(">I", 8 + len(body)) + body)
PY
fi
cp App/LICENSE "$app/Contents/Resources/GeminiAX-LICENSE"
if [[ -f "skills/gemini-worker/SKILL.md" ]]; then
    cp "skills/gemini-worker/SKILL.md" "$app/Contents/Resources/SKILL.md"
fi
if [[ -d "adapters/dsh" ]]; then
    mkdir -p "$app/Contents/Resources/adapters/dsh"
    cp adapters/dsh/dsh-project.mjs adapters/dsh/dsh-project-context.mjs "$app/Contents/Resources/adapters/dsh/"
fi
if [[ -d "extensions/antigravity" ]]; then
    mkdir -p "$app/Contents/Resources/extensions"
    cp -R "extensions/antigravity" "$app/Contents/Resources/extensions/antigravity"
    if [[ -f "skills/gemini-worker/SKILL.md" ]]; then
        mkdir -p "$app/Contents/Resources/extensions/antigravity/skills/gemini-worker"
        cp "skills/gemini-worker/SKILL.md" "$app/Contents/Resources/extensions/antigravity/skills/gemini-worker/SKILL.md"
    fi
    chmod 0755 "$app/Contents/Resources/extensions/antigravity/scripts/relay-hook.sh"
fi
if [[ -d "extensions/codex" ]]; then
    mkdir -p "$app/Contents/Resources/extensions"
    cp -R "extensions/codex" "$app/Contents/Resources/extensions/codex"
fi
if [[ -d "extensions/dsh" ]]; then
    mkdir -p "$app/Contents/Resources/extensions"
    cp -R "extensions/dsh" "$app/Contents/Resources/extensions/dsh"
    rm -f "$app/Contents/Resources/extensions/dsh/local-plugins/gemini-worker-relay/test_dsh_relay.mjs"
fi

# Apple's /usr/bin/python3 xcrun shim can inject a CommandLineTools SDKROOT into child processes
# even when xcode-select points to Xcode.app, breaking SwiftUI macro plugin resolution.
dev_dir=$(xcode-select -p 2>/dev/null || true)
if [[ "${SDKROOT:-}" == /Library/Developer/CommandLineTools/* ]]; then
    if [[ "$dev_dir" == /Applications/Xcode*.app/* ]]; then
        unset SDKROOT
    fi
fi
# CommandLineTools MacOSX27+ beta SDK references SwiftUIMacros without bundling libSwiftUIMacros.dylib;
# fall back to MacOSX26.sdk when building purely with CommandLineTools and SDKROOT is unset.
if [[ -z "${SDKROOT:-}" ]] \
    && [[ "$dev_dir" == "/Library/Developer/CommandLineTools" ]] \
    && [[ ! -f "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ]] \
    && [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk" ]]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk"
fi

if [[ "$universal" -eq 1 ]]; then
    xcrun swiftc -warnings-as-errors -O -target arm64-apple-macos14.0 App/*.swift Entry/*.swift -o "$stage/GeminiWorker-arm64"
    xcrun swiftc -warnings-as-errors -O -target x86_64-apple-macos14.0 App/*.swift Entry/*.swift -o "$stage/GeminiWorker-x86_64"
    lipo -create "$stage/GeminiWorker-arm64" "$stage/GeminiWorker-x86_64" -output "$app/Contents/MacOS/GeminiWorker"
else
    xcrun swiftc -warnings-as-errors -O App/*.swift Entry/*.swift -o "$app/Contents/MacOS/GeminiWorker"
fi

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDisplayName</key><string>Gemini Worker</string>
<key>CFBundleName</key><string>Gemini Worker</string>
<key>CFBundleExecutable</key><string>GeminiWorker</string>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleIconFile</key><string>Worker.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$app_version</string>
<key>CFBundleVersion</key><string>$app_build</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST

"$app/Contents/MacOS/GeminiWorker" --check

if [[ "$check_only" -eq 1 ]]; then
    echo "Check-only build succeeded (not signed, not written to dist)."
    exit 0
fi

find_cert_hash() {
    local name="$1"
    security find-identity -p codesigning 2>/dev/null \
        | awk -F '"' -v target="$name" '$2==target {split($1,f," "); print f[2]}' \
        | sort -u | head -n 1
}

if [[ "$ad_hoc" -eq 1 ]]; then
    codesign --force --sign - "$app"
    codesign --verify --strict "$app"
    echo "Ad-hoc signed bundle (note: macOS Accessibility permission must be re-granted after each rebuild)."
else
    cert=""
    chosen_name=""
    if [[ -n "$sign_identity" ]]; then
        cert=$(find_cert_hash "$sign_identity")
        chosen_name="$sign_identity"
    else
        cert=$(find_cert_hash "Gemini Worker Local Signing")
        chosen_name="Gemini Worker Local Signing"
    fi
    if [[ ! "$cert" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        echo "No local code-signing certificate found." >&2
        echo "Create a free self-signed Code Signing certificate named 'Gemini Worker Local Signing' in Keychain Access (recommended so macOS Accessibility permission persists across updates), or pass --sign-identity NAME, or pass --ad-hoc for a one-off build." >&2
        exit 1
    fi
    rule="identifier \"$bundle_id\" and certificate leaf = H\"$cert\""
    codesign --force --timestamp=none --sign "$cert" --requirements "=designated => $rule" "$app"
    codesign --verify --strict -R "=$rule" "$app"
    echo "Signed with '$chosen_name' ($cert), bundle ID '$bundle_id'."
fi

mkdir -p "$dist_dir"
if [[ -d "$dist_dir/Gemini Worker.app" ]]; then
    mv "$dist_dir/Gemini Worker.app" "$stage/previous.app"
fi
mv "$app" "$dist_dir/"
echo "Signed bundle written to: $dist_dir/Gemini Worker.app"
