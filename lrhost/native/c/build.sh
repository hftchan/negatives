#!/bin/bash
# native/c/build.sh <libs dir> <out.a> [flags]: our own C and C++ as one static library
set -e;H=$(cd "$(dirname "$0")" && pwd);O=$(cd "$1" && pwd);A=$2;shift 2;T=$(mktemp -d);: "${CC:=clang}" "${CXX:=clang++}" "${AR:=ar}"
F=("$@" -O3 -fPIC -I"$H" -I"$O/include" -Wall -Wno-unused-function -Wno-deprecated-declarations)
for f in film tools render xtrans xfilm optics orient lua jxl net ljpeg zip;do $CC "${F[@]}" -std=gnu11 -ffp-contract=fast -c "$H/$f.c" -o "$T/$f.o" & P+=($!);done
$CC "${F[@]}" -DMAGICKCORE_QUANTUM_DEPTH=16 -DMAGICKCORE_HDRI_ENABLE=1 -std=gnu11 -c "$H/magick.c" -o "$T/magick.o" & P+=($!);$CXX "${F[@]}" -std=c++17 -DLIBRAW_NODLL -c "$H/raw.cpp" -o "$T/raw.o" & P+=($!)
for p in "${P[@]}";do wait "$p";done;rm -f "$A";$AR rcs "$A" "$T"/*.o;rm -rf "$T"
