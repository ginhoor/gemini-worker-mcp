#!/bin/bash
set -euo pipefail

# Build and package macOS GitHub Release archives for Gemini Worker & pure-Go API Gateway.
# Produces:
#   - Gemini-Worker-<version>-macos.zip          (contains Gemini Worker.app — Universal 2, zero Python dependencies)
#   - gemini-worker-gateway-<version>-macos.zip  (contains pure-Go CGO_ENABLED=0 Universal 2 gemini-worker-gateway + deploy/ + docs/)
#   - SHA256SUMS.txt                             (SHA-256 checksums covering all release archives)
# Usage: bash scripts/package-release.sh [--version TAG] [--out DIR] [--ad-hoc|--signed] [--sign-identity NAME] [--universal|--native-only]

version=""
out_dir=""
ad_hoc=1
universal=1
sign_identity=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            version="$2"
            shift 2
            ;;
        --out)
            out_dir="$2"
            shift 2
            ;;
        --ad-hoc)
            ad_hoc=1
            shift
            ;;
        --signed)
            ad_hoc=0
            shift
            ;;
        --sign-identity)
            ad_hoc=0
            sign_identity="$2"
            shift 2
            ;;
        --universal)
            universal=1
            shift
            ;;
        --native-only)
            universal=0
            shift
            ;;
        *)
            echo "Usage: $0 [--version TAG] [--out DIR] [--ad-hoc|--signed] [--sign-identity NAME] [--universal|--native-only]" >&2
            exit 2
            ;;
    esac
done

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
cd "$repo_root"

if [[ -z "$version" ]]; then
    raw_ver=$(tr -d ' \t\r\n' < "$repo_root/VERSION")
    version="v${raw_ver#v}"
else
    version="v${version#v}"
fi
clean_ver="${version#v}"

# Verify Go gateway DefaultVersion matches release version to prevent version drift.
go_ver=$(awk -F'"' '/^[[:space:]]*(var[[:space:]]+)?DefaultVersion[[:space:]]*=/ {print $2; exit}' "$repo_root/gateway/internal/config/config.go")
if [[ -n "$go_ver" && "$go_ver" != "$clean_ver" ]]; then
    echo "Version mismatch: release='$clean_ver' vs gateway/internal/config/config.go DefaultVersion='$go_ver'" >&2
    exit 1
fi

find_go_bin() {
    if [[ -n "${GO_BIN:-}" ]]; then
        printf '%s\n' "$GO_BIN"
        return 0
    fi
    if command -v go >/dev/null 2>&1; then
        command -v go
        return 0
    fi
    local cand
    for cand in /opt/homebrew/bin/go /usr/local/bin/go; do
        if [[ -x "$cand" ]]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

find_cert_hash() {
    local name="$1"
    security find-identity -p codesigning 2>/dev/null \
        | awk -F '"' -v target="$name" '$2==target {split($1,f," "); print f[2]}' \
        | sort -u | head -n 1
}

go_bin=$(find_go_bin || true)
if [[ -z "$go_bin" || ! -x "$go_bin" ]]; then
    echo "Go toolchain not found (checked GO_BIN, PATH, /opt/homebrew/bin/go, /usr/local/bin/go)." >&2
    exit 1
fi

out_dir="${out_dir:-$repo_root/dist-release}"
mkdir -p "$out_dir"
out_dir=$(cd "$out_dir" && pwd)

stage=$(mktemp -d "${TMPDIR:-/tmp}/gemini-worker-release.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

build_args=(--out "$stage/build" --version "$clean_ver")
if [[ "$ad_hoc" -eq 1 ]]; then
    build_args+=(--ad-hoc)
elif [[ -n "$sign_identity" ]]; then
    build_args+=(--sign-identity "$sign_identity")
fi
if [[ "$universal" -eq 1 ]]; then
    build_args+=(--universal)
fi

bash scripts/build.sh "${build_args[@]}"

built_app="$stage/build/Gemini Worker.app"
codesign --verify --strict "$built_app"

app_reported_ver=$("$built_app/Contents/MacOS/GeminiWorker" --version)
if [[ "$app_reported_ver" != "$clean_ver" ]]; then
    echo "Built GeminiWorker --version='$app_reported_ver' does not match expected '$clean_ver'" >&2
    exit 1
fi

# Build pure-Go (CGO_ENABLED=0) gemini-worker-gateway matching target architecture(s).
gw_pkg_name="gemini-worker-gateway-${version}-macos"
gw_pkg_dir="$stage/gateway-pkg/$gw_pkg_name"
mkdir -p "$gw_pkg_dir/deploy" "$gw_pkg_dir/docs"
gw_bin="$gw_pkg_dir/gemini-worker-gateway"
go_ldflags="-s -w -X github.com/ginhoor/gemini-worker-mcp/gateway/internal/config.DefaultVersion=${clean_ver}"

if [[ "$universal" -eq 1 ]]; then
    (
        cd "$repo_root/gateway"
        CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 "$go_bin" build -trimpath -ldflags "$go_ldflags" -o "$stage/gemini-worker-gateway-arm64" ./cmd/gemini-worker-gateway
        CGO_ENABLED=0 GOOS=darwin GOARCH=amd64 "$go_bin" build -trimpath -ldflags "$go_ldflags" -o "$stage/gemini-worker-gateway-x86_64" ./cmd/gemini-worker-gateway
    )
    lipo -create "$stage/gemini-worker-gateway-arm64" "$stage/gemini-worker-gateway-x86_64" -output "$gw_bin"
else
    (
        cd "$repo_root/gateway"
        CGO_ENABLED=0 GOOS=darwin "$go_bin" build -trimpath -ldflags "$go_ldflags" -o "$gw_bin" ./cmd/gemini-worker-gateway
    )
fi
chmod 0755 "$gw_bin"

if [[ "$ad_hoc" -eq 1 ]]; then
    codesign --force --sign - "$gw_bin"
    codesign --verify --strict "$gw_bin"
else
    gw_cert_name="${sign_identity:-Gemini Worker Local Signing}"
    gw_cert=$(find_cert_hash "$gw_cert_name")
    if [[ ! "$gw_cert" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        echo "No local code-signing certificate found for '$gw_cert_name' while signing gemini-worker-gateway." >&2
        exit 1
    fi
    codesign --force --timestamp=none --sign "$gw_cert" "$gw_bin"
    codesign --verify --strict "$gw_bin"
fi

gw_reported_ver=$("$gw_bin" version)
if [[ "$gw_reported_ver" != "$clean_ver" ]]; then
    echo "Built gemini-worker-gateway version='$gw_reported_ver' does not match expected '$clean_ver'" >&2
    exit 1
fi
"$gw_bin" check

cp "$repo_root/deploy/gateway-ctl.sh" "$gw_pkg_dir/deploy/gateway-ctl.sh"
chmod 0755 "$gw_pkg_dir/deploy/gateway-ctl.sh"
cp "$repo_root/deploy/io.github.ginhoor.gemini-worker-gateway.plist.template" "$gw_pkg_dir/deploy/io.github.ginhoor.gemini-worker-gateway.plist.template"
chmod 0644 "$gw_pkg_dir/deploy/io.github.ginhoor.gemini-worker-gateway.plist.template"
cp "$repo_root/docs/API_GATEWAY_P2.md" "$gw_pkg_dir/docs/API_GATEWAY_P2.md"
chmod 0644 "$gw_pkg_dir/docs/API_GATEWAY_P2.md"

app_zip="$out_dir/Gemini-Worker-${version}-macos.zip"
gw_zip="$out_dir/${gw_pkg_name}.zip"
rm -f "$app_zip" "$gw_zip" "$out_dir/SHA256SUMS.txt"

ditto -c -k --sequesterRsrc --keepParent "$built_app" "$app_zip"
ditto -c -k --sequesterRsrc --keepParent "$gw_pkg_dir" "$gw_zip"

(
    cd "$out_dir"
    shasum -a 256 "$(basename "$app_zip")" "$(basename "$gw_zip")" > SHA256SUMS.txt
)

echo "Packaged macOS release assets in: $out_dir"
ls -lh "$app_zip" "$gw_zip" "$out_dir/SHA256SUMS.txt"
cat "$out_dir/SHA256SUMS.txt"
