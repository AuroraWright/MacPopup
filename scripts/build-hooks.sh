#!/bin/zsh
# Builds the hooks package, build/hooks/MacPopupHooks-<version>.zip (the version is hooks/VERSION), which Settings →
# Text Hooks imports. Usage: scripts/build-hooks.sh
# The package holds:
#   macpopup-hooks   the Mac helper (hooks/mac), signed as build.sh signs the app (MACPOPUP_SIGN_IDENTITY or
#                    .signing-identity), or with HOOKS_RELEASE=1 for notarization (a Developer ID certificate,
#                    the hardened runtime and a secure timestamp; scripts/release-hooks.sh sets it)
#   Windows/         the helper in Windows (hooks/windows, built with mingw-w64) and LunaTranslator's DLLs from its
#                    release, checked against its SHA-256, with their licenses; shared with the Parallels VM
#   manifest.json    the package's format, protocol (Hooks.protocolVersion) and version, and LunaTranslator's
#   LICENSE          MacPopup's (GPL-3), the helpers'
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="$(head -n 1 hooks/VERSION)"
PROTOCOL=1
# The LunaTranslator release whose DLLs are used. Its C API changes now and then (see LunaHostDll.cpp), so a new one
# is tested before it's put here.
LUNA_VERSION="v12.1.4.2"
LUNA_SHA256=093cebdee7476b1848b6d56730bb58860a775fd7ed3d3bbd747cc657e270cc55

LUNA_ZIP="build/cache/LunaTranslator_x64-$LUNA_VERSION.zip"
if [[ ! -f "$LUNA_ZIP" ]]; then
    mkdir -p build/cache
    curl -fsSL -o "$LUNA_ZIP.part" "https://github.com/HIllya51/LunaTranslator/releases/download/$LUNA_VERSION/LunaTranslator_x64.zip"
    mv "$LUNA_ZIP.part" "$LUNA_ZIP"
fi
if [[ "$(shasum -a 256 "$LUNA_ZIP" | cut -d' ' -f1)" != "$LUNA_SHA256" ]]; then
    echo "error: $LUNA_ZIP isn't LunaTranslator $LUNA_VERSION's release (its SHA-256 differs)" >&2
    exit 1
fi

OUT="build/hooks"
PACKAGE="$OUT/MacPopupHooks"
ZIP="$OUT/MacPopupHooks-$VERSION.zip"
rm -rf "$PACKAGE" "$ZIP"
mkdir -p "$PACKAGE/Windows/Licenses"

(cd hooks/mac && swift build -c release)
cp "$(cd hooks/mac && swift build -c release --show-bin-path)/macpopup-hooks" "$PACKAGE/macpopup-hooks"

hooks/windows/build.sh "$PACKAGE/Windows"
STAGING="$(mktemp -d -t macpopup-hooks-luna)"
unzip -q "$LUNA_ZIP" 'LunaTranslator_x64/files/LunaHook/*' 'LunaTranslator_x64/files/runtime3.13-64/msvcp140.dll' \
    'LunaTranslator_x64/files/runtime3.13-64/vcruntime140.dll' 'LunaTranslator_x64/files/runtime3.13-64/vcruntime140_1.dll' \
    'LunaTranslator_x64/LICENSES/LICENSE.LunaTranslator' 'LunaTranslator_x64/LICENSES/LICENSE.Artikash.Textractor' \
    'LunaTranslator_x64/LICENSES/LICENSE.TsudaKageyu.minhook' -d "$STAGING"
cp "$STAGING"/LunaTranslator_x64/files/LunaHook/*.dll "$STAGING"/LunaTranslator_x64/files/runtime3.13-64/*.dll "$PACKAGE/Windows/"
for license in "$STAGING"/LunaTranslator_x64/LICENSES/LICENSE.*; do
    cp "$license" "$PACKAGE/Windows/Licenses/${${license:t}#LICENSE.}.txt"
done
cat > "$PACKAGE/Windows/Licenses/README.txt" <<README
MacPopupHooks.exe is MacPopup's (GPL-3, see MacPopup.txt): https://github.com/AuroraWright/MacPopup
LunaHook32.dll, LunaHook64.dll, LunaHost64.dll, BakinClrHelper.dll and LunaTmpFontLoader.dll are LunaTranslator
$LUNA_VERSION's, unmodified (GPL-3, see LunaTranslator.txt, with code from Textractor and MinHook):
https://github.com/HIllya51/LunaTranslator/releases/tag/$LUNA_VERSION
msvcp140.dll, vcruntime140.dll and vcruntime140_1.dll are Microsoft's Visual C++ runtime, as LunaTranslator ships it.
README
cp LICENSE "$PACKAGE/Windows/Licenses/MacPopup.txt"
cp LICENSE "$PACKAGE/LICENSE"
cat > "$PACKAGE/manifest.json" <<MANIFEST
{
  "format": 1,
  "protocol": $PROTOCOL,
  "version": "$VERSION",
  "lunaTranslator": "$LUNA_VERSION"
}
MANIFEST

IDENTITY="${MACPOPUP_SIGN_IDENTITY:-}"
SIGN=(codesign --force --timestamp=none)
if [[ "${HOOKS_RELEASE:-}" == 1 ]]; then
    IDENTITY="${MACPOPUP_NOTARY_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/^.*"\(Developer ID Application: .*\)"$/\1/p' | head -n 1)}"
    SIGN=(codesign --force --timestamp --options runtime)
elif [[ -z "$IDENTITY" && -f .signing-identity ]]; then
    IDENTITY="$(head -n 1 .signing-identity)"
fi
if [[ -z "$IDENTITY" ]] || ! security find-identity -v -p codesigning | grep -qF "\"$IDENTITY\""; then
    echo "error: no code signing identity (MacPopup only runs a helper signed by its own team)" >&2
    exit 1
fi
"${SIGN[@]}" --sign "$IDENTITY" --identifier com.aury.macpopup.hooks "$PACKAGE/macpopup-hooks" >/dev/null

ABSOLUTE="${ZIP:A}"
(cd "$PACKAGE" && zip -q -r -X "$ABSOLUTE" .)
echo "Built $ZIP"
