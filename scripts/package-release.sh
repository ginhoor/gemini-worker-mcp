#!/bin/bash
set -euo pipefail

# Build and package GitHub Release archives for Gemini Worker (macOS).
# Produces:
#   - Gemini-Worker-<version>-macos.zip      (all-in-one bundle: Gemini Worker.app + MCP runtime + install.sh)
#   - Gemini-Worker-App-<version>-macos.zip  (standalone Gemini Worker.app bundle)
#   - SHA256SUMS.txt
# Usage: bash scripts/package-release.sh [--version TAG] [--out DIR] [--ad-hoc] [--universal] [--sign-identity NAME]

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
    raw_ver=$(/usr/bin/python3 -c 'import re; text=open("worker.py", encoding="utf-8").read(); m=re.search(r"^VERSION\s*=\s*\"([^\"]+)\"", text, re.M); print(m.group(1) if m else "dev")')
    version="v${raw_ver#v}"
fi
clean_ver="${version#v}"
out_dir="${out_dir:-$repo_root/dist-release}"
mkdir -p "$out_dir"
out_dir=$(cd "$out_dir" && pwd)

commit=$(git rev-parse HEAD 2>/dev/null || echo "unknown")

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

bundle_name="Gemini-Worker-${version}-macos"
bundle_dir="$stage/$bundle_name"
mkdir -p "$bundle_dir/adapters/dsh" "$bundle_dir/sample-workspace" "$bundle_dir/skills/gemini-worker"

cp -R "$built_app" "$bundle_dir/Gemini Worker.app"
for file in worker.py gemini-worker requirements.txt settings.example.json README.md README.en.md LICENSE; do
    cp "$repo_root/$file" "$bundle_dir/$file"
done
cp "$repo_root/adapters/dsh/dsh-project.mjs" "$bundle_dir/adapters/dsh/dsh-project.mjs"
cp "$repo_root/adapters/dsh/dsh-project-context.mjs" "$bundle_dir/adapters/dsh/dsh-project-context.mjs"
cp "$repo_root/sample-workspace/check.txt" "$bundle_dir/sample-workspace/check.txt"
cp "$repo_root/skills/gemini-worker/SKILL.md" "$bundle_dir/skills/gemini-worker/SKILL.md"
cp "$repo_root/scripts/install-release.sh" "$bundle_dir/install.sh"
chmod 755 "$bundle_dir/gemini-worker" "$bundle_dir/install.sh"
printf '%s\n' "$commit" > "$bundle_dir/REVISION"
printf '%s\n' "$version" > "$bundle_dir/VERSION"

full_zip="$out_dir/${bundle_name}.zip"
app_zip="$out_dir/Gemini-Worker-App-${version}-macos.zip"
rm -f "$full_zip" "$app_zip" "$out_dir/SHA256SUMS.txt"

ditto -c -k --sequesterRsrc --keepParent "$bundle_dir" "$full_zip"
ditto -c -k --sequesterRsrc --keepParent "$built_app" "$app_zip"

(
    cd "$out_dir"
    shasum -a 256 "$(basename "$full_zip")" "$(basename "$app_zip")" > SHA256SUMS.txt
)

echo "Packaged release assets in: $out_dir"
ls -lh "$full_zip" "$app_zip" "$out_dir/SHA256SUMS.txt"
cat "$out_dir/SHA256SUMS.txt"
