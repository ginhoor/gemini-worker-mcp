#!/bin/bash
set -euo pipefail

# Install Gemini Worker from an unpacked GitHub Release bundle (no git or Xcode Command Line Tools required).
# Usage: bash install.sh [--deploy-root DIR] [--data-dir DIR] [--sign-identity NAME] [--no-sync-skills] [--skip-app]

deploy_root="${GEMINI_WORKER_DEPLOY_ROOT:-$HOME/.local/share/gemini-worker-mcp}"
default_data_dir="$HOME/Library/Application Support/Gemini Worker"
legacy_data_dir="$HOME/Library/Application Support/Gemini Desktop Worker"
legacy_ax_dir="$HOME/Library/Application Support/Gemini AX"
data_dir="${GEMINI_WORKER_DATA_DIR:-$default_data_dir}"
custom_data_dir=0
if [[ -n "${GEMINI_WORKER_DATA_DIR:-}" ]]; then
    custom_data_dir=1
fi
sign_identity="${GEMINI_WORKER_SIGN_IDENTITY:-}"
sync_skills=1
skip_app=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --deploy-root)
            deploy_root="$2"
            shift 2
            ;;
        --data-dir)
            data_dir="$2"
            custom_data_dir=1
            shift 2
            ;;
        --sign-identity)
            sign_identity="$2"
            shift 2
            ;;
        --no-sync-skills)
            sync_skills=0
            shift
            ;;
        --skip-app)
            skip_app=1
            shift
            ;;
        *)
            echo "Usage: $0 [--deploy-root DIR] [--data-dir DIR] [--sign-identity NAME] [--no-sync-skills] [--skip-app]" >&2
            exit 2
            ;;
    esac
done

script_dir=$(cd "$(dirname "$0")" && pwd)
bundle_app="$script_dir/Gemini Worker.app"
target_app="/Applications/Gemini Worker.app"
backup_dir="$deploy_root/backups"

# Remove macOS Gatekeeper quarantine attributes from the downloaded release bundle.
xattr -dr com.apple.quarantine "$script_dir" 2>/dev/null || true

release_id="release"
if [[ -f "$script_dir/VERSION" ]]; then
    release_id=$(tr -d '[:space:]' < "$script_dir/VERSION")
elif [[ -f "$script_dir/REVISION" ]]; then
    release_id=$(cut -c1-12 "$script_dir/REVISION" | tr -d '[:space:]')
fi
release_id="${release_id:-release}"

release_dir="$deploy_root/releases/$release_id"
venv_dir="$deploy_root/venv"
req_hash_file="$venv_dir/.requirements.sha256"

mkdir -p "$deploy_root/releases"
tmp_release="$deploy_root/releases/.tmp-$release_id.$$"
trap 'rm -rf -- "$tmp_release"' EXIT
rm -rf "$tmp_release"
mkdir -p "$tmp_release/sample-workspace"

for file in worker.py gemini-worker requirements.txt settings.example.json README.md; do
    cp "$script_dir/$file" "$tmp_release/$file"
done
for adapter_file in dsh-project.mjs dsh-project-context.mjs; do
    if [[ -f "$script_dir/adapters/dsh/$adapter_file" ]]; then
        cp "$script_dir/adapters/dsh/$adapter_file" "$tmp_release/$adapter_file"
    elif [[ -f "$script_dir/$adapter_file" ]]; then
        cp "$script_dir/$adapter_file" "$tmp_release/$adapter_file"
    fi
done
if [[ -f "$script_dir/sample-workspace/check.txt" ]]; then
    cp "$script_dir/sample-workspace/check.txt" "$tmp_release/sample-workspace/check.txt"
fi
if [[ -f "$script_dir/skills/gemini-worker/SKILL.md" ]]; then
    mkdir -p "$tmp_release/skill"
    cp "$script_dir/skills/gemini-worker/SKILL.md" "$tmp_release/skill/SKILL.md"
elif [[ -f "$script_dir/skill/SKILL.md" ]]; then
    mkdir -p "$tmp_release/skill"
    cp "$script_dir/skill/SKILL.md" "$tmp_release/skill/SKILL.md"
fi
if [[ -f "$script_dir/REVISION" ]]; then
    cp "$script_dir/REVISION" "$tmp_release/REVISION"
fi
chmod 755 "$tmp_release/gemini-worker"

rm -rf "$release_dir"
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
        if [[ -z "$python_cmd" ]]; then
            echo "Python 3.12+ (or uv) is required to run the stdio MCP server." >&2
            exit 1
        fi
        if [[ ! -x "$venv_dir/bin/python" ]]; then
            "$python_cmd" -m venv "$venv_dir"
        fi
        "$venv_dir/bin/pip" install --upgrade -r "$release_dir/requirements.txt"
    fi
    printf '%s\n' "$req_hash" > "$req_hash_file"
fi

ln -sfn "releases/$release_id" "$deploy_root/current"
echo "Deployed MCP runtime ($release_id) -> $deploy_root/current"

if [[ "$sync_skills" -eq 1 && -f "$deploy_root/current/skill/SKILL.md" ]]; then
    skill_src="$deploy_root/current/skill/SKILL.md"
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
        fi
    done
fi

if [[ "$skip_app" -eq 1 ]]; then
    echo "Skipped app installation (--skip-app)."
    exit 0
fi

if [[ ! -d "$bundle_app" ]]; then
    echo "Bundled app not found: $bundle_app" >&2
    exit 1
fi

# Check active jobs across current and legacy queues before touching /Applications/Gemini Worker.app.
check_db_dirs=("$data_dir")
if [[ "$custom_data_dir" -eq 0 && -d "$legacy_data_dir" ]]; then
    check_db_dirs+=("$legacy_data_dir")
fi
for check_dir in "${check_db_dirs[@]}"; do
    db_path="$check_dir/queue.sqlite"
    if [[ -f "$db_path" ]]; then
        busy_count=$(/usr/bin/python3 - "$db_path" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1], timeout=5)
try:
    row = conn.execute(
        "SELECT COUNT(*) FROM jobs WHERE state IN ('starting', 'sending', 'running')"
    ).fetchone()
    print(row[0] if row else 0)
finally:
    conn.close()
PY
)
        if [[ "$busy_count" != "0" ]]; then
            echo "Refusing to replace app: $busy_count active job(s) in starting/sending/running state ($db_path)." >&2
            exit 1
        fi
    fi
done

# Stage app copy and optionally re-sign with a local self-signed cert if available so TCC persists.
app_stage=$(mktemp -d "${TMPDIR:-/tmp}/gemini-worker-install.XXXXXXXX")
trap 'rm -rf -- "$tmp_release" "$app_stage"' EXIT
staged_app="$app_stage/Gemini Worker.app"
cp -R "$bundle_app" "$staged_app"
xattr -dr com.apple.quarantine "$staged_app" 2>/dev/null || true

find_cert_hash() {
    local name="$1"
    security find-identity -p codesigning 2>/dev/null \
        | awk -F '"' -v target="$name" '$2==target {split($1,f," "); print f[2]}' \
        | sort -u | head -n 1
}

cert=""
chosen_name=""
if [[ -n "$sign_identity" ]]; then
    cert=$(find_cert_hash "$sign_identity")
    chosen_name="$sign_identity"
    if [[ ! "$cert" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        echo "Code-signing identity not found: $sign_identity" >&2
        exit 1
    fi
else
    for candidate in "Gemini Worker Local Signing" "Gemini AX Local Signing"; do
        cert=$(find_cert_hash "$candidate")
        if [[ -n "$cert" ]]; then
            chosen_name="$candidate"
            break
        fi
    done
fi

if [[ "$cert" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$staged_app/Contents/Info.plist" 2>/dev/null || echo "io.github.ginhoor.gemini-worker")
    rule="identifier \"$bundle_id\" and certificate leaf = H\"$cert\""
    codesign --force --timestamp=none --sign "$cert" --requirements "=designated => $rule" "$staged_app"
    codesign --verify --strict -R "=$rule" "$staged_app"
    echo "Re-signed app with local certificate '$chosen_name' ($cert)."
else
    codesign --verify --strict "$staged_app"
    echo "Using ad-hoc signed bundle (re-enable Accessibility permission for Gemini Worker after upgrades if prompted)."
fi

# Stop ONLY exact-path /Applications/Gemini Worker.app processes.
exec_path="$target_app/Contents/MacOS/GeminiWorker"
pids=$(ps -axo pid=,command= | awk -v exe="$exec_path" '{p=$1; $1=""; sub(/^[ \t]+/, ""); if ($0 == exe || index($0, exe " ") == 1) print p}')
if [[ -n "$pids" ]]; then
    for pid in $pids; do
        kill -TERM "$pid" 2>/dev/null || true
    done
    for _ in $(seq 1 40); do
        still=""
        for pid in $pids; do
            if kill -0 "$pid" 2>/dev/null; then
                still="$still $pid"
            fi
        done
        if [[ -z "$still" ]]; then
            break
        fi
        sleep 0.2
    done
    for pid in $pids; do
        if kill -0 "$pid" 2>/dev/null; then
            echo "Existing GeminiWorker PID $pid did not exit cleanly." >&2
            exit 1
        fi
    done
fi

# Migrate legacy Application Support directories cleanly once the old app is stopped.
if [[ "$custom_data_dir" -eq 0 ]]; then
    if [[ ! -d "$data_dir" && -d "$legacy_data_dir" ]]; then
        mkdir -p "$(dirname "$data_dir")"
        mv "$legacy_data_dir" "$data_dir"
        chmod 700 "$data_dir"
        echo "Migrated data directory: $legacy_data_dir -> $data_dir"
    fi
    if [[ -d "$legacy_ax_dir" ]]; then
        mkdir -p -m 700 "$data_dir"
        for legacy_file in rules.json .env last-run.log; do
            if [[ -f "$legacy_ax_dir/$legacy_file" && ! -f "$data_dir/$legacy_file" ]]; then
                cp "$legacy_ax_dir/$legacy_file" "$data_dir/$legacy_file"
                chmod 600 "$data_dir/$legacy_file"
                echo "Migrated approval data: $legacy_ax_dir/$legacy_file -> $data_dir/$legacy_file"
            fi
        done
    fi
fi

mkdir -p -m 700 "$data_dir"
if [[ ! -f "$data_dir/settings.json" ]]; then
    cp "$release_dir/settings.example.json" "$data_dir/settings.json"
    chmod 600 "$data_dir/settings.json"
    echo "Initialized default settings.json at $data_dir/settings.json"
fi

if [[ -d "$target_app" ]]; then
    stamp=$(date +%Y%m%d-%H%M%S)
    mkdir -p "$backup_dir"
    backup_path="$backup_dir/pre-install-$stamp"
    mkdir -p "$backup_path"
    mv "$target_app" "$backup_path/Gemini Worker.app"
    echo "Backed up existing app -> $backup_path/Gemini Worker.app"
fi

cp -R "$staged_app" "$target_app"
xattr -dr com.apple.quarantine "$target_app" 2>/dev/null || true
codesign --verify --strict "$target_app"
/usr/bin/open -g "$target_app"

echo "Installed and launched: $target_app"
echo "Verify health with: \"$deploy_root/current/gemini-worker\" health"
