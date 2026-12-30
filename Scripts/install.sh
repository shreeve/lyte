#!/usr/bin/env bash
# The installer moved to install.sh at the top of the repository. This runs it for old links.
set -euo pipefail
[ -z "${LYTE_DEST:-}" ] || export DEST="$LYTE_DEST"
curl -fsSL https://raw.githubusercontent.com/shreeve/lyte/main/install.sh | bash -s -- "$@"
