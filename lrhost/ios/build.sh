#!/bin/bash
# ios/build.sh <mini PC address | ask> [output.ipa] : builds the iPhone app on Linux. No Mac, no Apple SDK, no root. "ask": no address inside, the app asks for it once.
# The compiler (Debian's clang and lld, 340 MB) and the open Darwin C headers (from the Zig project) are fetched once into ~/.cache/lrhost-ios.
# The app holds this project's page only. Your plug-in is NOT in it: the app fetches your copy from your mini PC the first time.
set -euo pipefail
V=;[ -z "${TEST:-}" ]||V=Test   # TEST=1: the self-test app, installed next to the real one
PC=${1:?usage: build.sh http://<mini PC address>:8790 [output.ipa]};H=$(cd "$(dirname "$0")" && pwd);OUT=$(realpath -m "${2:-$HOME/.local/share/lrhost/files/Negatives$V.ipa}");T=${LRHOST_IOS:-$HOME/.cache/lrhost-ios}
[ "$PC" != ask ]||PC=;[[ -z $PC || $PC =~ ^http://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || { echo "The address must look like http://100.1.2.3:8790";exit 1;}
mkdir -p "$T"
if [ ! -x "$T/usr/lib/llvm-19/bin/clang" ];then mkdir -p "$T/deb";(cd "$T/deb";apt-get download clang-19 lld-19 llvm-19 libclang-cpp19 libclang-common-19-dev libllvm19;for d in *.deb;do dpkg -x "$d" ..;done);rm -r "$T/deb";fi
if [ ! -d "$T/ziglang" ];then curl -sfL -o "$T/z.whl" https://files.pythonhosted.org/packages/59/e3/2a34676370a11c36b7cd04ffb2439c1089c0530cf4b01408c77cf7f8d9c3/ziglang-0.17.1-py3-none-manylinux_2_12_x86_64.manylinux2010_x86_64.musllinux_1_1_x86_64.whl
 echo "ea6cc5d87b033cf0aedfbc8f9549a908cae6c50ac31f1698188fa48a74524b54  $T/z.whl"|sha256sum -c --quiet;unzip -qo "$T/z.whl" 'ziglang/lib/libc/include/any-darwin-any/*' 'ziglang/lib/libc/darwin/*' -d "$T";rm "$T/z.whl";fi
export LD_LIBRARY_PATH="$T/usr/lib/x86_64-linux-gnu:$T/usr/lib/llvm-19/lib";L=$T/usr/lib/llvm-19/bin;W=$(mktemp -d);trap 'rm -r "$W"' EXIT;S=$W/sdk;F=$S/System/Library/Frameworks;mkdir -p "$S/usr/lib" "$F"
CC=("$L/clang" -target arm64-apple-ios16.0 -isysroot "$S" -nostdinc -isystem "$T/usr/lib/llvm-19/lib/clang/19/include" -isystem "$T/ziglang/lib/libc/include/any-darwin-any" -O2 -fvisibility=hidden -Wall -Wno-nullability-completeness -Wno-format-truncation -Wno-misleading-indentation -Wno-objc-root-class)
"${CC[@]}" -std=gnu11 -c "$H/core.c" -o "$W/core.o";"${CC[@]}" -fobjc-arc -fblocks -c "$H/app.m" -o "$W/app.o"
# link stubs: which system library each used symbol lives in
sed 's/arm64e\.x1-macos/zz-macos/g;s/arm64e-macos/arm64-ios/g' "$T/ziglang/lib/libc/darwin/libSystem.tbd" | sed 's/, *zz-macos//g;s/zz-macos, *//g;s/x86_64-macos/x86_64-ios-simulator/g;s/x86_64-maccatalyst, *//g;s/, *arm64e-maccatalyst//g;s/, *arm64e.x1-maccatalyst//g;s/arm64e.x1-maccatalyst *//g' >"$S/usr/lib/libSystem.tbd"
stub(){ printf -- '--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-ios ]\ninstall-name: %s\ncurrent-version: 1\nexports:\n  - targets: [ arm64-ios ]\n    symbols: [ %s ]\n    objc-classes: [ %s ]\n...\n' "$1" "$2" "$3";}
OBJC=$("$L/llvm-nm" -u "$W/app.o"|awk '{print $NF}'|grep -E '^_objc_|^__objc_|^___objc_'|grep -v 'msgSend\$'|sort -u|sed "s/.*/'&'/"|paste -sd,)
stub /usr/lib/libobjc.A.dylib "$OBJC, '_objc_msgSend', '_objc_opt_class', '_object_getClass', '_object_getClassName', '_objc_getClass', '_sel_registerName'" NSObject >"$S/usr/lib/libobjc.tbd"
fw(){ mkdir -p "$F/$1.framework";stub "/System/Library/Frameworks/$1.framework/$1" "$2" "$3" >"$F/$1.framework/$1.tbd";}
fw CoreFoundation ___CFConstantStringClassReference '';fw Foundation _NSHomeDirectory '';fw UIKit _UIApplicationMain UIResponder;for f in WebKit AVFoundation PhotosUI UniformTypeIdentifiers;do fw $f '' '';done
A=$W/Payload/Negatives.app;mkdir -p "$A"
"$L/ld64.lld" -arch arm64 -platform_version ios 16.0 18.0 -syslibroot "$S" -L"$S/usr/lib" -F"$F" -lSystem -lobjc -framework CoreFoundation -framework Foundation -framework UIKit -framework WebKit -framework AVFoundation -framework PhotosUI -framework UniformTypeIdentifiers -adhoc_codesign -dead_strip -o "$A/Negatives" "$W/core.o" "$W/app.o"
node --input-type=module -e "import{pack}from'$H/../pack.mjs';import fs from'node:fs';const p=pack('$H/../web');fs.writeFileSync('$A/web.pack',p.data);console.log('page',p.v)"
cp -r "$H/../licenses" "$A/licenses"
for s in 120 180;do n=$([ $s = 120 ]&&echo @2x||echo @3x);convert "$H/../web/icon.png" -background '#161616' -flatten -resize ${s}x$s "PNG24:$A/Icon60$n.png";done
python3 -I - "$A/Info.plist" "$PC" "$(date +%Y%m%d.%H%M)" "$V" <<'P'
import plistlib,sys
t=sys.argv[4]
plistlib.dump({'SelfTest':bool(t),'CFBundleIdentifier':'local.lrhost.negatives'+('.test' if t else ''),'CFBundleName':'Negatives'+t,'CFBundleDisplayName':'Negatives'+(' '+t if t else ''),'CFBundleExecutable':'Negatives','CFBundlePackageType':'APPL','CFBundleInfoDictionaryVersion':'6.0','CFBundleShortVersionString':'1.0','CFBundleVersion':sys.argv[3],'CFBundleSupportedPlatforms':['iPhoneOS'],'DTPlatformName':'iphoneos','DTSDKName':'iphoneos18.0','MinimumOSVersion':'16.0','LSRequiresIPhoneOS':True,'UIDeviceFamily':[1,2],'UIRequiredDeviceCapabilities':['arm64'],'UILaunchScreen':{},'UIUserInterfaceStyle':'Dark','UIStatusBarStyle':'UIStatusBarStyleLightContent','UIViewControllerBasedStatusBarAppearance':False,'UISupportedInterfaceOrientations':['UIInterfaceOrientationPortrait','UIInterfaceOrientationLandscapeLeft','UIInterfaceOrientationLandscapeRight'],'UIBackgroundModes':['audio'],'CADisableMinimumFrameDurationOnPhone':True,'NSAppTransportSecurity':{'NSAllowsArbitraryLoads':True,'NSAllowsLocalNetworking':True},'NSLocalNetworkUsageDescription':'To fetch your plug-in and keep its settings on your own mini PC.','CFBundleIcons':{'CFBundlePrimaryIcon':{'CFBundleIconFiles':['Icon60'],'CFBundleIconName':'Icon60'}},'MiniPC':sys.argv[2]},open(sys.argv[1],'wb'))
P
chmod 755 "$A/Negatives";mkdir -p "$(dirname "$OUT")";(cd "$W";rm -f new.ipa;zip -qr -X new.ipa Payload);mv "$W/new.ipa" "$OUT";[ -z "${KEEP:-}" ]||cp "$A/Negatives" "$W/"*.o "$KEEP/";ls -la "$OUT"
