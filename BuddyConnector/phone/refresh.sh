#!/bin/bash
# One read-only iPhone snapshot -> the selected local aggregate SQLite file.
# No sync daemon. The caller chooses the paired device and database explicitly.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd -P)
python="${BUDDY_PYTHON:-$here/../.venv/bin/python}"
if [[ $# -eq 1 && -n "${BUDDY_DEVICE:-}" ]]; then
    set -- "$BUDDY_DEVICE" "$1"
fi
if [[ $# -ne 2 || -z "$1" || -z "$2" ]]; then
    echo "Usage: refresh.sh <paired-device> <database> or BUDDY_DEVICE=<selector> refresh.sh <database>" >&2
    exit 2
fi
if ! command -v "$python" >/dev/null 2>&1; then
    echo "Set BUDDY_PYTHON to the connector environment's Python interpreter." >&2
    exit 2
fi
exec "$python" -B "$here/read_phone.py" "$1" "$2"
