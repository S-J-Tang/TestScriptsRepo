#!/usr/bin/env bash
set -euo pipefail

IP="${1:-10.10.12.37}"
COMP="${2:-bic}"
PORTS="${3:-0,1,2,3}"
REMOTE_DIR="${4:-/tmp}"

python3 ./bmc_bash.py run-update -ip "$IP" --component "$COMP" --ports "$PORTS" --remote-dir "$REMOTE_DIR"
