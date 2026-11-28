#!/bin/zsh
# make-package.sh: a hooks package in $RUN/Hooks (where MACPOPUP_HOOKS_DIRECTORY=$RUN puts it) with fake-hooks.swift as
# its helper, signed as scripts/build.sh signs the test app (MacPopup only runs a helper signed by its own team).
set -euo pipefail
mkdir -p "$RUN/Hooks/Windows"
swiftc -O -o "$RUN/Hooks/macpopup-hooks" "${0:A:h}/fake-hooks.swift"
IDENTITY="${MACPOPUP_SIGN_IDENTITY:-}"
[[ -z "$IDENTITY" && -f "$REPO/.signing-identity" ]] && IDENTITY="$(head -n 1 "$REPO/.signing-identity")"
codesign --force --timestamp=none --sign "${IDENTITY:--}" --identifier com.aury.macpopup.hooks "$RUN/Hooks/macpopup-hooks"
print '{"format": 1, "protocol": 1, "version": "test", "lunaTranslator": "v12.1.4.2"}' > "$RUN/Hooks/manifest.json"
