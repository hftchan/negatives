#!/bin/bash
# native/sim.sh <libs dir> <raw photo of a Fujifilm X-T3> <outdir> [device type] : on a Mac, builds the self-test app for the simulator, lets it run and collects its log and a picture of every screen.
# Negative Lab Pro is not used: test/standin.lua takes its place. Speed, heat and memory limits of a real iPhone cannot be seen here.
set -uo pipefail
H=$(cd "$(dirname "$0")" && pwd);RAW=$2;mkdir -p "$3";OUT=$(cd "$3" && pwd);DEV=${4:-iPhone 15 Pro};ID=local.lrhost.negatives.test;PORT=8790;W=$(mktemp -d);A=$W/b/Payload/Negatives.app
say(){ echo "[$(date +%T)] $*"; }
say build;"$H/build.sh" iphonesimulator "$1" "http://127.0.0.1:$PORT" Test "$W/b" 2>&1 | tee "$OUT/build.log" | tail -150;[ -f "$A/Info.plist" ]||exit 1
ICC="/System/Library/ColorSync/Profiles/ROMM RGB.icc";[ -f "$ICC" ]||ICC="/System/Library/ColorSync/Profiles/sRGB Profile.icc"
node "$H/../test/stand-in.mjs" "$W/pc" "$RAW" "$ICC" $PORT || exit 1;node "$H/../serve.mjs" "$W/pc/config.json" >"$OUT/mini-pc.log" 2>&1 & PC=$!
RT=$(xcrun simctl list runtimes -j | python3 -c "import json,sys;print([r['identifier'] for r in json.load(sys.stdin)['runtimes'] if r['isAvailable'] and r['platform']=='iOS'][-1])");say "$DEV, $RT"
U=$(xcrun simctl create negtest "$DEV" "$RT")||exit 1;trap 'kill $PC;xcrun simctl shutdown $U;xcrun simctl delete $U' EXIT
xcrun simctl boot "$U";(xcrun simctl bootstatus "$U" >/dev/null) & B=$!;for i in $(seq 300);do kill -0 $B 2>/dev/null||break;sleep 1;done;kill $B 2>/dev/null;say "simulator started"
xcrun simctl install "$U" "$A"||{ say "did not install";exit 1;};xcrun simctl privacy "$U" grant photos-add $ID;xcrun simctl status_bar "$U" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3 --cellularBars 4 2>/dev/null
go(){ xcrun simctl launch "$U" "$1"; };go $ID||{ say "did not launch";exit 1;};D=$(xcrun simctl get_app_container "$U" $ID data)/Library/Negatives/d/out/test
stops=0;last=;bg=0;T0=$SECONDS;while [ $((SECONDS-T0)) -lt ${MAX:-900} ];do
 IFS='|' read -r i cur shot wait fin < <(python3 -c "
import json
try: s=json.load(open('$D/state.json'))
except Exception: s={}
print('|'.join(str(s.get(k,'')) for k in('i','cur','shot','wait','done')))")
 [ "$i" = "$last" ]||{ last=$i;say "step $((${i:--1}+1)) $cur";};[ "$fin" = True ]&&break
 [ -z "$shot" ]||[ -f "$D/$shot.seen" ]||{ xcrun simctl io "$U" screenshot "$OUT/$shot.png" >/dev/null 2>&1;touch "$D/$shot.seen";}
 if [ "$wait" = background ]&&[ $bg = 0 ];then bg=1;sleep 2;go com.apple.Preferences >/dev/null;sleep 30;go $ID >/dev/null;say "back from another app";fi
 xcrun simctl spawn "$U" launchctl list 2>/dev/null|grep $ID >/dev/null||{ stops=$((stops+1));say "the app is gone ($stops)";[ $stops -gt 5 ]&&break;go $ID;}
 sleep 0.5;done
sleep 3;xcrun simctl io "$U" screenshot "$OUT/end.png" >/dev/null 2>&1;cp "$D/state.json" "$D"/sample* "$OUT/";cp ~/Library/Logs/DiagnosticReports/*Negatives* "$OUT/" 2>/dev/null
xcrun simctl spawn "$U" log show --last 15m --style compact --predicate 'process == "Negatives" AND messageType >= 16' 2>/dev/null|tail -200 >"$OUT/ios.log"
python3 - "$OUT" $stops <<'P'
import json,sys
o,stops=sys.argv[1],int(sys.argv[2])
try: s=json.load(open(o+'/state.json'))
except Exception: s={'log':[]}
bad=[l for l in s['log'] if l['ok'] is False];t=['| | Step | Seconds | Details |','|---|---|---|---|']
for l in s['log']:
    d={k:v for k,v in l.items() if k not in('n','step','ok','took')};t.append(f"| {'✅' if l['ok'] else '❌' if l['ok'] is False else '➖'} | {l['n']}. {l['step']} | {l['took']/1000:.1f} | `{json.dumps(d,ensure_ascii=False)[:600].replace('|','/')}` |")
t.append(f"\n{len(bad)} failed, {len(s['log'])} steps, the app stopped {stops} times by itself, {'finished' if s.get('done') else 'NOT finished'}")
open(o+'/summary.md','w').write('\n'.join(t)+'\n');print('\n'.join(t));sys.exit(bool(bad or stops or not s.get('done')))
P
