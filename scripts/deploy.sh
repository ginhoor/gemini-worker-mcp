#!/bin/bash
set -euo pipefail

# Deploy a committed revision of gemini-worker-mcp into an out-of-repo runtime directory
# (does not overwrite existing settings.json and does not replace /Applications/Gemini Worker.app).
# Usage: bash scripts/deploy.sh [--revision REV] [--deploy-root DIR] [--data-dir DIR] [--migrate-settings PATH] [--sync-skills]

revision="HEAD"
deploy_root="${GEMINI_WORKER_DEPLOY_ROOT:-$HOME/.local/share/gemini-worker-mcp}"
default_data_dir="$HOME/Library/Application Support/Gemini Worker"
legacy_data_dir="$HOME/Library/Application Support/Gemini Desktop Worker"
data_dir="${GEMINI_WORKER_DATA_DIR:-$default_data_dir}"
custom_data_dir=0
if [[ -n "${GEMINI_WORKER_DATA_DIR:-}" ]]; then
    custom_data_dir=1
fi
migrate_settings=""
sync_skills=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --revision)
            revision="$2"
            shift 2
            ;;
        --deploy-root)
            deploy_root="$2"
            shift 2
            ;;
        --data-dir)
            data_dir="$2"
            custom_data_dir=1
            shift 2
            ;;
        --migrate-settings)
            migrate_settings="$2"
            shift 2
            ;;
        --sync-skills)
            sync_skills=1
            shift
            ;;
        *)
            echo "Usage: $0 [--revision REV] [--deploy-root DIR] [--data-dir DIR] [--migrate-settings PATH] [--sync-skills]" >&2
            exit 2
            ;;
    esac
done

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(git -C "$script_dir/.." rev-parse --show-toplevel)
commit=$(git -C "$repo_root" rev-parse --verify "${revision}^{commit}")
short_rev=$(git -C "$repo_root" rev-parse --short=12 "$commit")

release_dir="$deploy_root/releases/$short_rev"
venv_dir="$deploy_root/venv"
req_hash_file="$venv_dir/.requirements.sha256"

stage=$(mktemp -d "${TMPDIR:-/tmp}/gemini-worker-deploy.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

git -C "$repo_root" archive "$commit" | tar -x -C "$stage"

mkdir -p "$deploy_root/releases"
tmp_release="$deploy_root/releases/.tmp-$short_rev.$$"
rm -rf "$tmp_release"
mkdir -p "$tmp_release/sample-workspace"

for file in worker.py gemini-worker requirements.txt settings.example.json README.md; do
    cp "$stage/$file" "$tmp_release/$file"
done
for adapter_file in dsh-project.mjs dsh-project-context.mjs; do
    if [[ -f "$stage/adapters/dsh/$adapter_file" ]]; then
        cp "$stage/adapters/dsh/$adapter_file" "$tmp_release/$adapter_file"
    fi
done
cp "$stage/sample-workspace/check.txt" "$tmp_release/sample-workspace/check.txt"
if [[ -f "$stage/skills/gemini-worker/SKILL.md" ]]; then
    mkdir -p "$tmp_release/skill"
    cp "$stage/skills/gemini-worker/SKILL.md" "$tmp_release/skill/SKILL.md"
fi
chmod 755 "$tmp_release/gemini-worker"
printf '%s\n' "$commit" > "$tmp_release/REVISION"

if [[ -d "$release_dir" ]]; then
    rm -rf "$release_dir"
fi
mv "$tmp_release" "$release_dir"

req_hash=$(shasum -a 256 "$release_dir/requirements.txt" | awk '{print $1}')
if [[ ! -x "$venv_dir/bin/python" ]] || [[ ! -f "$req_hash_file" ]] || [[ "$(cat "$req_hash_file")" != "$req_hash" ]]; then
    if command -v uv >/dev/null 2>&1; then
        if [[ ! -x "$venv_dir/bin/python" ]]; then
            uv venv --python 3.12 "$venv_dir"
        fi
        uv pip install --python "$venv_dir/bin/python" -r "$release_dir/requirements.txt"
    else
        python_cmd=$(command -v python3.12 || command -v python3)
        if [[ ! -x "$venv_dir/bin/python" ]]; then
            "$python_cmd" -m venv "$venv_dir"
        fi
        "$venv_dir/bin/pip" install --upgrade -r "$release_dir/requirements.txt"
    fi
    printf '%s\n' "$req_hash" > "$req_hash_file"
fi

ln -sfn "releases/$short_rev" "$deploy_root/current"

if [[ "$custom_data_dir" -eq 0 && ! -d "$data_dir" && -d "$legacy_data_dir" ]]; then
    echo "Detected legacy data directory at $legacy_data_dir; preserving it until Gemini Worker.app upgrades and migrates it to $data_dir."
else
    mkdir -p -m 700 "$data_dir"
    settings_dest="$data_dir/settings.json"
    if [[ ! -f "$settings_dest" ]]; then
        if [[ -n "$migrate_settings" && -f "$migrate_settings" ]]; then
            cp "$migrate_settings" "$settings_dest"
            echo "Migrated settings.json from $migrate_settings -> $settings_dest"
        else
            cp "$release_dir/settings.example.json" "$settings_dest"
            echo "Initialized default settings.json at $settings_dest"
        fi
        chmod 600 "$settings_dest"
    else
        echo "Preserved existing settings.json at $settings_dest"
    fi
fi

if [[ "$sync_skills" -eq 1 ]]; then
    skill_src="$deploy_root/current/skill/SKILL.md"
    if [[ ! -f "$skill_src" ]]; then
        echo "Skill file missing in release: $skill_src" >&2
        exit 1
    fi
    synced=0
    for target_root in \
        "$HOME/.gemini/config/skills" \
        "$HOME/.codex/skills" \
        "$HOME/.claude/skills" \
        "$HOME/.dsh/skills"; do
        parent_dir=$(dirname "$target_root")
        if [[ -d "$parent_dir" ]]; then
            mkdir -p "$target_root/gemini-worker"
            cp "$skill_src" "$target_root/gemini-worker/SKILL.md"
            echo "Synced skill -> $target_root/gemini-worker/SKILL.md"
            synced=$((synced + 1))
        fi
    done
    if [[ "$synced" -eq 0 ]]; then
        echo "No supported client config directory (~/.gemini/config, ~/.codex, ~/.claude, ~/.dsh) found; copy $skill_src manually if needed."
    fi
fi

echo "Deployed revision $commit -> $deploy_root/current"
