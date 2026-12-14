#!/bin/bash
set -euo pipefail

# Verify and install the signed Gemini Worker.app into /Applications.
# Refuses to replace the running app while any job is starting/sending/running, and backs up the previous bundle.
# Usage: bash scripts/install-app.sh [--bundle PATH] [--backup-dir DIR] [--data-dir DIR] [--ad-hoc] [--no-sync-skills] [--no-install-cli]

bundle="${GEMINI_WORKER_DIST_DIR:-$HOME/.local/share/gemini-worker-mcp/dist}/Gemini Worker.app"
backup_dir="$HOME/.local/share/gemini-worker-mcp/backups"
default_data_dir="$HOME/Library/Application Support/Gemini Worker"
legacy_data_dir="$HOME/Library/Application Support/Gemini Desktop Worker"
legacy_ax_dir="$HOME/Library/Application Support/Gemini AX"
data_dir="${GEMINI_WORKER_DATA_DIR:-$default_data_dir}"
custom_data_dir=0
if [[ -n "${GEMINI_WORKER_DATA_DIR:-}" ]]; then
    custom_data_dir=1
fi
target="/Applications/Gemini Worker.app"
ad_hoc=0
sync_skills=1
install_cli=1

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bundle)
            bundle="$2"
            shift 2
            ;;
        --backup-dir)
            backup_dir="$2"
            shift 2
            ;;
        --data-dir)
            data_dir="$2"
            custom_data_dir=1
            shift 2
            ;;
        --ad-hoc)
            ad_hoc=1
            shift
            ;;
        --no-sync-skills)
            sync_skills=0
            shift
            ;;
        --no-install-cli)
            install_cli=0
            shift
            ;;
        *)
            echo "Usage: $0 [--bundle PATH] [--backup-dir DIR] [--data-dir DIR] [--ad-hoc] [--no-sync-skills] [--no-install-cli]" >&2
            exit 2
            ;;
    esac
done

if [[ ! -d "$bundle" ]]; then
    echo "Built bundle not found: $bundle (run scripts/build.sh first)" >&2
    exit 1
fi

if [[ "$ad_hoc" -eq 1 ]]; then
    codesign --verify --strict "$bundle"
else
    codesign --verify --strict --deep "$bundle"
    if codesign -dv "$bundle" 2>&1 | grep -q "Signature=adhoc"; then
        echo "Bundle is ad-hoc signed; re-run with --ad-hoc if intended, or sign with a local certificate via scripts/build.sh." >&2
        exit 1
    fi
fi

# Check in-flight jobs in both current and legacy queues: never interrupt starting / sending / running turns.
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

# Stop ONLY exact-path /Applications/Gemini Worker.app processes (never killall or fuzzy matching).
exec_path="$target/Contents/MacOS/GeminiWorker"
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

# Migrate legacy Application Support directories after stopping the previous app cleanly.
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

if [[ -d "$target" ]]; then
    stamp=$(date +%Y%m%d-%H%M%S)
    mkdir -p "$backup_dir"
    backup_path="$backup_dir/pre-install-$stamp"
    mkdir -p "$backup_path"
    mv "$target" "$backup_path/Gemini Worker.app"
    echo "Backed up existing app -> $backup_path/Gemini Worker.app"
fi

cp -R "$bundle" "$target"
xattr -dr com.apple.quarantine "$target" 2>/dev/null || true
codesign --verify --strict "$target"
/usr/bin/open -g "$target"

if [[ "$sync_skills" -eq 1 ]]; then
    "$target/Contents/MacOS/GeminiWorker" sync-skills >/dev/null || true
fi
if [[ "$install_cli" -eq 1 ]]; then
    "$target/Contents/MacOS/GeminiWorker" install-cli >/dev/null || true
fi

echo "Installed and launched: $target"
