#!/bin/zsh
# Publishes the hooks package (scripts/build-hooks.sh) as a GitHub release of its own, hooks-<version> (hooks/VERSION),
# not marked latest, so MacPopup's own releases stay the latest: the helper is signed with the Developer ID
# (HOOKS_RELEASE=1) and notarized (the notarytool keychain profile as for notarize.sh), then the zip is uploaded with gh.
# Only run when a release is wanted.
set -euo pipefail
cd "${0:A:h:h}"

PROFILE="${MACPOPUP_NOTARY_PROFILE:-}"
if [[ -z "$PROFILE" && -f .notary-profile ]]; then
    PROFILE="$(head -n 1 .notary-profile)"
fi
if [[ -z "$PROFILE" ]]; then
    echo "error: no notarytool keychain profile set (MACPOPUP_NOTARY_PROFILE or .notary-profile)" >&2
    exit 1
fi
VERSION="$(head -n 1 hooks/VERSION)"
TAG="hooks-$VERSION"
if gh release view "$TAG" >/dev/null 2>&1; then
    echo "error: release $TAG already exists (bump hooks/VERSION)" >&2
    exit 1
fi

HOOKS_RELEASE=1 scripts/build-hooks.sh
ZIP="build/hooks/MacPopupHooks-$VERSION.zip"
OUT="build/hooks/notarization"
mkdir -p "$OUT"
# The helper alone is sent: the package's Windows files aren't Mac code.
SUBMIT="$OUT/macpopup-hooks.zip"
rm -f "$SUBMIT"
ditto -c -k build/hooks/MacPopupHooks/macpopup-hooks "$SUBMIT"
echo "Submitting the helper to Apple's notary service (this usually takes a few minutes)..."
xcrun notarytool submit "$SUBMIT" --keychain-profile "$PROFILE" --wait --output-format json >"$OUT/notarization.json"
STATUS="$(plutil -extract status raw "$OUT/notarization.json")"
if [[ "$STATUS" != Accepted ]]; then
    SUBMISSION="$(plutil -extract id raw "$OUT/notarization.json")"
    xcrun notarytool log "$SUBMISSION" --keychain-profile "$PROFILE" "$OUT/notarization-log.json" >/dev/null || true
    echo "error: notarization $STATUS (submission $SUBMISSION); see $OUT/notarization-log.json" >&2
    exit 1
fi
# (A bare executable can't be stapled: Gatekeeper finds its ticket online.)

LUNA="$(plutil -extract lunaTranslator raw build/hooks/MacPopupHooks/manifest.json)"
gh release create "$TAG" "$ZIP" --latest=false --title "Hooks package $VERSION" --notes "Hooks package for MacPopup text hooks (Settings → Text Hooks → Import…), including LunaHook from LunaTranslator $LUNA."
echo "Released $TAG"
