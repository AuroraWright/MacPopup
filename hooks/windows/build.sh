#!/bin/zsh
# build.sh <folder>: builds MacPopupHooks.exe (x64) and MacPopupHooks32.exe (x86, for loading LunaHook32.dll into 32-bit
# games) into <folder>, the hooks package's Windows folder (scripts/build-hooks.sh), with mingw-w64 (brew install
# mingw-w64), and writes its build-id there (the Mac helper replaces a running helper of another build).
set -euo pipefail
out=${1:A}
cd ${0:A:h}
mkdir -p $out
objects=$(mktemp -d -t macpopup-hooks-windows)
id=$(date +%Y%m%d%H%M%S)
for arch in x86_64 i686; do
    name=MacPopupHooks$([[ $arch = i686 ]] && echo 32 || true).exe
    rm -f $out/$name
    $arch-w64-mingw32-windres MacPopupHooks.rc -O coff -o $objects/resources-$arch.o
    $arch-w64-mingw32-g++ -O2 -std=c++17 -municode -mwindows -static -s MacPopupHooks.cpp $objects/resources-$arch.o -o $out/$name \
        -lws2_32 -lshell32 -ladvapi32
done
print -n $id > $out/build-id
