#!/usr/bin/env bash
# Proof for the report that the platform runs on Red Hat:
# OS version, kernel, SELinux mode, Docker versions and the running containers.
# Prints everything and also saves it to evidence/platform.txt.
#
# Usage:  ./scripts/platform_info.sh

set -euo pipefail
cd "$(dirname "$0")/.."      # repo root (we do not need .env here)

# Print a command, then run it (so the saved file shows what was run).
show() {
    echo "\$ $*"
    "$@"
    echo
}

# { ... } groups all output so "tee" can print it AND write it to the file.
{
    echo "Platform info, $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo
    show cat /etc/redhat-release
    show uname -r
    show getenforce
    show docker --version
    show docker compose version
    show docker ps --format '{{.Names}} {{.Image}} {{.Ports}}'
} 2>&1 | tee evidence/platform.txt
