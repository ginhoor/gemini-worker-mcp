#!/bin/bash
set -euo pipefail

# Build and package a single-App GitHub Release archive for Gemini Worker (macOS).
# Produces:
#   - Gemini-Worker-<version>-macos.zip   (contains Gemini Worker.app — Universal 2, zero Python dependencies)
#   - SHA256SUMS.txt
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
    raw_ver=$(awk -F'"' '/^app_version=/ {print $2; exit}' scripts/build.sh)
    version="v${raw_ver#v}"
fi
clean_ver="${version#v}"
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

app_zip="$out_dir/Gemini-Worker-${version}-macos.zip"
rm -f "$app_zip" "$out_dir/SHA256SUMS.txt"

ditto -c -k --sequesterRsrc --keepParent "$built_app" "$app_zip"

(
    cd "$out_dir"
    shasum -a 256 "$(basename "$app_zip")" > SHA256SUMS.txt
)

echo "Packaged single-App release assets in: $out_dir"
ls -lh "$app_zip" "$out_dir/SHA256SUMS.txt"
cat "$out_dir/SHA256SUMS.txt"
