#!/bin/bash
# ios/sim.sh <raw photo of a Fujifilm X-T3> <outdir> [device type] : on a Mac with Xcode, builds the self-test app for the simulator, runs all steps and collects the log, screenshots and crash reports.
# Negative Lab Pro is not used (see test/stand-in.mjs), so the converting steps are left out. Speed, heat and memory limits of a real iPhone cannot be seen here.
set -uo pipefail
H=$(cd "$(dirname "$0")" && pwd);RAW=$1;OUT=$2;DEV=${3:-iPhone 15 Pro};ID=local.lrhost.negatives.test;PORT=8790;mkdir -p "$OUT";OUT=$(cd "$OUT" && pwd);W=$(mktemp -d);A=$W/Negatives.app;mkdir "$A"
say(){ echo "[$(date +%T)] $*"; }
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path);CC=(xcrun --sdk iphonesimulator clang -target "$(uname -m)-apple-ios16.0-simulator" -isysroot "$SDK" -O2 -fvisibility=hidden -Wno-nullability-completeness -Wno-objc-root-class)
"${CC[@]}" -std=gnu11 -c "$H/core.c" -o "$W/core.o" && "${CC[@]}" -fobjc-arc -fblocks -c "$H/app.m" -o "$W/app.o" && "${CC[@]}" -o "$A/Negatives" "$W/core.o" "$W/app.o" -framework CoreFoundation -framework Foundation -framework UIKit -framework WebKit -framework AVFoundation -framework PhotosUI -framework UniformTypeIdentifiers || { say "did not build";exit 1;}
node --input-type=module -e "import{pack}from'$H/../pack.mjs';import fs from'node:fs';fs.writeFileSync('$A/web.pack',pack('$H/../web').data)" && python3 "$H/plist.py" "$A/Info.plist" "http://127.0.0.1:$PORT" 1 Test sim && codesign -s - -f "$A" || exit 1
ICC="/System/Library/ColorSync/Profiles/ROMM RGB.icc";[ -f "$ICC" ]||ICC="/System/Library/ColorSync/Profiles/sRGB Profile.icc"
node "$H/../test/stand-in.mjs" "$W/pc" "$RAW" "$ICC" $PORT && { node "$H/../serve.mjs" "$W/pc/config.json" >"$OUT/mini-pc.log" 2>&1 & PC=$!; }
RT=$(xcrun simctl list runtimes -j | python3 -c "import json,sys;print([r['identifier'] for r in json.load(sys.stdin)['runtimes'] if r['isAvailable'] and r['platform']=='iOS'][-1])");say "$DEV, $RT"
U=$(xcrun simctl create negtest "$DEV" "$RT") || exit 1;trap 'kill $PC;xcrun simctl delete $U' EXIT
xcrun simctl boot "$U" && xcrun simctl bootstatus "$U" >/dev/null;say "simulator started";xcrun simctl install "$U" "$A" || { say "did not install";exit 1;}
go(){ xcrun simctl launch "$U" "$1"; };shot(){ xcrun simctl io "$U" screenshot "$OUT/$1.png" >/dev/null 2>&1; };go $ID || { say "did not launch";exit 1;}
D=$(xcrun simctl get_app_container "$U" $ID data)/Library/Negatives/d/out/test;st(){ python3 -c "
import json
try: s=json.load(open('$D/state.json'))
except Exception: s={}
print(json.dumps(s.get($1)))" 2>/dev/null; }
sleep 15;shot start;stops=0;last=;bg=0;T0=$SECONDS;while [ $((SECONDS-T0)) -lt ${MAX:-1200} ];do
 i=$(st "'i'");[ "$i" = "$last" ]||{ last=$i;say "step $((${i/null/-1}+1))";};[ "$(st "'done'")" = true ]&&break
 if [ $bg = 0 ]&&[ "$(st "'cur'")" = 29 ];then bg=1;sleep 9;shot home;go com.apple.Preferences >/dev/null;sleep 35;shot other-app;go $ID >/dev/null;say "back from another app";fi
 if ! xcrun simctl spawn "$U" launchctl list 2>/dev/null|grep -q $ID;then stops=$((stops+1));say "the app is gone ($stops)";[ $stops -gt 5 ]&&break;go $ID;fi
 sleep 3;done
sleep 6;shot end;[ "$(st "'done'")" = true ]||say "did not reach the end: step $last, $(st "'note'")"
cp "$D/state.json" "$D/"*.jpg "$OUT/" 2>/dev/null;cp -r "$W/pc/reports/"* "$OUT/" 2>/dev/null;cp ~/Library/Logs/DiagnosticReports/*Negatives* ~/Library/Logs/DiagnosticReports/*WebContent* "$OUT/" 2>/dev/null
xcrun simctl spawn "$U" log show --last 20m --style compact --predicate 'process == "Negatives" AND messageType >= 16' 2>/dev/null|tail -300 >"$OUT/ios.log"
python3 - "$OUT" $stops <<'P'
import json,sys
o,stops=sys.argv[1],int(sys.argv[2])
try: s=json.load(open(o+'/state.json'))
except Exception: s={'log':[]}
bad=[l for l in s['log'] if l['ok'] is False];t=['| | Step | Seconds | Details |','|---|---|---|---|']
for l in s['log']:
    d={k:v for k,v in l.items() if k not in('n','step','ok','took','curves')};t.append(f"| {'✅' if l['ok'] else '❌' if l['ok'] is False else '➖'} | {l['n']}. {l['step']} | {l['took']/1000:.1f} | `{json.dumps(d)[:300].replace('|','/')}` |")
t.append(f"\n{len(bad)} failed, {len(s['log'])} steps, the app stopped {stops} times by itself, {'finished' if s.get('done') else 'NOT finished'}")
open(o+'/summary.md','w').write('\n'.join(t)+'\n');print('\n'.join(t));sys.exit(bool(bad or stops or not s.get('done')))
P
