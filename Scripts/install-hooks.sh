#!/usr/bin/env bash
# Makes git run the hooks in Scripts/hooks for this clone.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
git config core.hooksPath Scripts/hooks
echo "core.hooksPath -> Scripts/hooks"
