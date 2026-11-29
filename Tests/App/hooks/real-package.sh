#!/bin/zsh
# real-package.sh: the hooks package scripts/build-hooks.sh built (build/hooks/MacPopupHooks, its helper signed by the
# same team as the test app) copied to $RUN/Hooks, where MACPOPUP_HOOKS_DIRECTORY=$RUN puts it.
set -euo pipefail
PACKAGE="$REPO/build/hooks/MacPopupHooks"
[[ -x "$PACKAGE/macpopup-hooks" ]] || { echo "no hooks package: run scripts/build-hooks.sh first"; exit 1; }
ditto "$PACKAGE" "$RUN/Hooks"
