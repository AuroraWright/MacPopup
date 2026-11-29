#!/bin/zsh
# Builds the hooks package, build/hooks/MacPopupHooks-<version>.zip (the version is hooks/VERSION), which Settings →
# Text Hooks imports. Usage: scripts/build-hooks.sh
# The package holds:
#   macpopup-hooks   the Mac helper (hooks/mac, with frida-core from Frida's devkit, checked against its SHA-256),
#                    signed as build.sh signs the app (MACPOPUP_SIGN_IDENTITY or
#                    .signing-identity), or with HOOKS_RELEASE=1 for notarization (a Developer ID certificate,
#                    the hardened runtime and a secure timestamp; scripts/release-hooks.sh sets it)
#   Windows/         the helper in Windows (hooks/windows, built with mingw-w64), LunaTranslator's DLLs from its
#                    release and Frida's frida-server (x86_64, for Agent's scripts), checked against their SHA-256,
#                    with their licenses; shared with the Parallels VM
#   Licenses/        Frida's license
#   manifest.json    the package's protocol (Hooks.protocolVersion) and version, LunaTranslator's and Frida's
# Agent's scripts aren't in it: MacPopup downloads them from their repository (Settings → Text Hooks).
#   LICENSE          MacPopup's (GPL-3), the helpers'
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="$(head -n 1 hooks/VERSION)"
PROTOCOL="$(sed -n 's/^ *static let protocolVersion = \([0-9][0-9]*\)$/\1/p' hooks/mac/Sources/macpopup-hooks/Hooks.swift)"
[[ -n "$PROTOCOL" ]] || { echo "error: no protocolVersion in hooks/mac/Sources/macpopup-hooks/Hooks.swift" >&2; exit 1; }
# The LunaTranslator release whose DLLs are used. Its C API changes now and then (see LunaHostDll.cpp), so a new one
# is tested before it's put here.
LUNA_VERSION="v12.1.4.2"
LUNA_SHA256=093cebdee7476b1848b6d56730bb58860a775fd7ed3d3bbd747cc657e270cc55

# Frida's (frida-core, for Agent's scripts): the version Agent's scripts were tested with (the 17s changed its
# JavaScript API).
FRIDA_VERSION="16.7.19"
FRIDA_SHA256=5de95aec89d35eab09820ddf0dbf59aa921620eb8bb47bb3987afcdf757be1dc
FRIDA_LICENSE_SHA256=5ea1544b51a28bc823b03159190d4108f9fb4f4ef912389f5137c6d295e175b2
# Its x86_64 frida-server, which hooks 32-bit and 64-bit games and runs in Windows 11 on Arm too.
FRIDA_SERVER_SHA256=1a8d08f61ca04065b9ff3f23a6d89a4d90ef7e8ab4febf0e798dce0ae84a7805

# fetch <url> <file> <sha256>: downloads url to file (kept in build/cache) unless it's there, and checks it.
fetch() {
    if [[ ! -f "$2" ]]; then
        mkdir -p "${2:h}"
        curl -fsSL -o "$2.part" "$1"
        mv "$2.part" "$2"
    fi
    if [[ "$(shasum -a 256 "$2" | cut -d' ' -f1)" != "$3" ]]; then
        echo "error: SHA-256 mismatch for $2 (expected from $1)" >&2
        exit 1
    fi
}

LUNA_ZIP="build/cache/LunaTranslator_x64-$LUNA_VERSION.zip"
fetch "https://github.com/HIllya51/LunaTranslator/releases/download/$LUNA_VERSION/LunaTranslator_x64.zip" "$LUNA_ZIP" "$LUNA_SHA256"

# frida-core's devkit, where hooks/mac's Package.swift finds it (hooks/mac/Frida, not in the repository).
FRIDA_DEVKIT="build/cache/frida-core-devkit-$FRIDA_VERSION-macos-arm64.tar.xz"
fetch "https://github.com/frida/frida/releases/download/$FRIDA_VERSION/frida-core-devkit-$FRIDA_VERSION-macos-arm64.tar.xz" \
    "$FRIDA_DEVKIT" "$FRIDA_SHA256"
FRIDA_SERVER="build/cache/frida-server-$FRIDA_VERSION-windows-x86_64.exe.xz"
fetch "https://github.com/frida/frida/releases/download/$FRIDA_VERSION/frida-server-$FRIDA_VERSION-windows-x86_64.exe.xz" \
    "$FRIDA_SERVER" "$FRIDA_SERVER_SHA256"
FRIDA_LICENSE="build/cache/frida-core-$FRIDA_VERSION-COPYING"
fetch "https://raw.githubusercontent.com/frida/frida-core/$FRIDA_VERSION/COPYING" "$FRIDA_LICENSE" "$FRIDA_LICENSE_SHA256"
if [[ "$(cat hooks/mac/Frida/version 2>/dev/null)" != "$FRIDA_VERSION" ]]; then
    mkdir -p hooks/mac/Frida/include
    tar -xJf "$FRIDA_DEVKIT" -C hooks/mac/Frida libfrida-core.a
    tar -xJf "$FRIDA_DEVKIT" -C hooks/mac/Frida/include frida-core.h
    print "$FRIDA_VERSION" > hooks/mac/Frida/version
fi

OUT="build/hooks"
PACKAGE="$OUT/MacPopupHooks"
ZIP="$OUT/MacPopupHooks-$VERSION.zip"
rm -rf "$PACKAGE" "$ZIP"
mkdir -p "$PACKAGE/Windows/Licenses" "$PACKAGE/Licenses"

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
MacPopupHooks.exe is part of MacPopup (GPL-3, see MacPopup.txt): https://github.com/AuroraWright/MacPopup
LunaHook32.dll, LunaHook64.dll, LunaHost64.dll, BakinClrHelper.dll, and LunaTmpFontLoader.dll are unmodified binaries from LunaTranslator $LUNA_VERSION (GPL-3, see LunaTranslator.txt; includes code from Textractor and MinHook):
https://github.com/HIllya51/LunaTranslator/releases/tag/$LUNA_VERSION
msvcp140.dll, vcruntime140.dll, and vcruntime140_1.dll are Microsoft Visual C++ runtime libraries redistributed with LunaTranslator.
frida-server.exe is an unmodified binary from Frida $FRIDA_VERSION (wxWindows Library Licence, see Frida.txt):
https://github.com/frida/frida/releases/tag/$FRIDA_VERSION
README
xz -dc "$FRIDA_SERVER" > "$PACKAGE/Windows/frida-server.exe"
cp "$FRIDA_LICENSE" "$PACKAGE/Windows/Licenses/Frida.txt"
cp LICENSE "$PACKAGE/Windows/Licenses/MacPopup.txt"
cp LICENSE "$PACKAGE/LICENSE"
cp "$FRIDA_LICENSE" "$PACKAGE/Licenses/Frida.txt"
cat > "$PACKAGE/Licenses/README.txt" <<README
macpopup-hooks is part of MacPopup (GPL-3, see ../LICENSE): https://github.com/AuroraWright/MacPopup
It includes frida-core $FRIDA_VERSION (wxWindows Library Licence, see Frida.txt): https://github.com/frida/frida
README
cat > "$PACKAGE/manifest.json" <<MANIFEST
{
  "protocol": $PROTOCOL,
  "version": "$VERSION",
  "lunaTranslator": "$LUNA_VERSION",
  "frida": "$FRIDA_VERSION"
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
    echo "error: no code-signing identity found (MacPopup requires the helper to be signed by its own team)" >&2
    exit 1
fi
"${SIGN[@]}" --sign "$IDENTITY" --identifier com.aury.macpopup.hooks "$PACKAGE/macpopup-hooks" >/dev/null

ABSOLUTE="${ZIP:A}"
(cd "$PACKAGE" && zip -q -r -X "$ABSOLUTE" .)
echo "Built $ZIP"
