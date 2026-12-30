#!/bin/bash
# native/build.sh <iphoneos|iphonesimulator> <libs dir> <mini PC address | ask> <Test|''> <out dir> : on a Mac with Xcode, builds the app from the libraries made by deps.sh. "ask": no address inside, the app asks for it once.
# Negative Lab Pro is NOT in it: the app fetches your copy from your mini PC the first time.
set -euo pipefail
K=$1;L=$(cd "$2" && pwd);PC=$3;V=$4;mkdir -p "$5";OUT=$(cd "$5" && pwd);H=$(cd "$(dirname "$0")" && pwd);[ "$PC" != ask ]||PC=
R=$(xcrun --sdk $K --show-sdk-path);T=arm64-apple-ios17.0;SIM=;[ $K = iphoneos ]||{ T=$T-simulator;SIM=sim;}
A=$OUT/Payload/Negatives.app;rm -rf "$OUT/Payload";mkdir -p "$A"
CC="$(xcrun -f clang)" CXX="$(xcrun -f clang++)" AR="$(xcrun -f ar)" "$H/c/build.sh" "$L" "$OUT/libneg.a" -target $T -isysroot "$R" ${SAN:+-fsanitize=$SAN -g}
xcrun --sdk $K swiftc ${SAN:+-sanitize=$SAN -g -D SANITIZED} -O -wmo -swift-version 5 -parse-as-library -target $T -sdk "$R" -module-name Negatives -import-objc-header "$H/c/native.h" "$H"/engine/*.swift "$H"/app/*.swift -o "$A/Negatives" "$OUT/libneg.a" "$L"/lib/{libraw,liblua,libmagickwand,libmagick,libtiff,liblcms2,libjxl,libjxl_threads,libjxl_cms,libbrotlienc,libbrotlidec,libbrotlicommon,libhwy}.a -lc++ -lz -Xlinker -dead_strip 2>&1 | grep -E "error|warning: unre|Undefined|referenced|ld:|symbol" -A3 | cut -c1-420 || true
[ -x "$A/Negatives" ]
cp "$H/../web/host.lua" "$H/../web/lrsdk.lua" "$A/";cp -r "$H/../licenses" "$A/licenses";"$H/../tools/get_orient.sh" "$H/orient.bin";cp "$H/orient.bin" "$A/"
for s in 120 180;do n=$([ $s = 120 ]&&echo @2x||echo @3x);sips -s format png -z $s $s "$H/../web/icon.png" --out "$A/Icon60$n.png" >/dev/null;done
NATIVE=1 NATIVE_SDK="$K$(xcrun --sdk "$K" --show-sdk-version)" python3 "$H/../ios/plist.py" "$A/Info.plist" "$PC" "$(date +%Y%m%d.%H%M)" "$V" $SIM
[ -z "$SIM" ]||codesign -s - -f "$A";[ -n "$SIM" ]||{ strip -x "$A/Negatives";codesign -s - -f "$A/Negatives";(cd "$OUT";rm -f "Negatives$V.ipa";zip -qr -X "Negatives$V.ipa" Payload);};ls -la "$OUT" "$A"
