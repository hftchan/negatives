#!/bin/bash
# native/sim.sh <libs dir> <raw photo of a Fujifilm X-T3> <outdir> [device type] [tailnet|public] : on a Mac, builds the self-test app for the simulator, lets it run and collects its log and a picture of every screen.
# Negative Lab Pro is not used: test/standin.lua takes its place. Speed, heat and memory limits of a real iPhone cannot be seen here.
# The mini PC is reached as on a real device: over http at a Tailscale-style 100.x address (iOS treats that differently from 127.0.0.1), or over https with the secret path.
set -uo pipefail
H=$(cd "$(dirname "$0")" && pwd);RAW=$2;mkdir -p "$3";OUT=$(cd "$3" && pwd);DEV=${4:-iPhone 15 Pro};WAY=${5:-tailnet};TOK=simulator-only-0123456789;IP=100.99.88.77;NAME=minipc.negatives.test;ID=local.lrhost.negatives.test;PORT=8790;W=$(mktemp -d);A=$W/b/Payload/Negatives.app
say(){ echo "[$(date +%T)] $*"; }
sudo ifconfig lo0 alias $IP 255.255.255.255 || exit 1;ADDR=http://$IP:$PORT
if [ $WAY = public ];then ADDR=https://$NAME:10000/$TOK;echo "127.0.0.1 $NAME" | sudo tee -a /etc/hosts >/dev/null;fi
say "build for $WAY";"$H/build.sh" iphonesimulator "$1" "$ADDR" Test "$W/b" 2>&1 | tee "$OUT/build.log" | tail -150;[ -f "$A/Info.plist" ]||exit 1
ICC="/System/Library/ColorSync/Profiles/ROMM RGB.icc";[ -f "$ICC" ]||ICC="/System/Library/ColorSync/Profiles/sRGB Profile.icc"
HOST=$IP PUBLIC=8791 node "$H/../test/stand-in.mjs" "$W/pc" "$RAW" "$ICC" $PORT || exit 1;echo $TOK >"$W/pc/token";node "$H/../serve.mjs" "$W/pc/config.json" >"$OUT/mini-pc.log" 2>&1 & PC=$!
if [ $WAY = public ];then "$H/../test/tls.sh" "$W/tls" $NAME && node "$H/../test/tls.mjs" "$W/tls" 10000 8791 >>"$OUT/mini-pc.log" 2>&1 & fi
RT=$(xcrun simctl list runtimes -j | python3 -c "import json,sys;print([r['identifier'] for r in json.load(sys.stdin)['runtimes'] if r['isAvailable'] and r['platform']=='iOS'][-1])");say "$DEV, $RT"
U=$(xcrun simctl create negtest "$DEV" "$RT")||exit 1;trap 'kill $PC $(jobs -p) 2>/dev/null;xcrun simctl shutdown $U;xcrun simctl delete $U' EXIT
xcrun simctl boot "$U";(xcrun simctl bootstatus "$U" >/dev/null) & B=$!;for i in $(seq 300);do kill -0 $B 2>/dev/null||break;sleep 1;done;kill $B 2>/dev/null;say "simulator started"
[ $WAY != public ]||xcrun simctl keychain "$U" add-root-cert "$W/tls/ca.pem"||exit 1
CA=();[ $WAY != public ]||CA=(-k) # whether the certificate is right is for iOS to say
for i in $(seq 12);do curl -sS -f --noproxy '*' --max-time 20 ${CA[@]+"${CA[@]}"} "$ADDR/sync/ping" && break;kill -0 $PC || cat "$OUT/mini-pc.log";sleep 5;done;echo
curl -s -f --noproxy '*' --max-time 20 ${CA[@]+"${CA[@]}"} -o /dev/null "$ADDR/sync/ping"||{ say "the stand-in mini PC does not answer at $WAY";exit 1;}
xcrun simctl install "$U" "$A"||{ say "did not install";exit 1;};xcrun simctl privacy "$U" grant photos-add $ID;xcrun simctl status_bar "$U" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3 --cellularBars 4 2>/dev/null
if [ "${SAN:-}" = thread ];then # does the detector work in this simulator at all?
 printf '#include <pthread.h>\n#include <unistd.h>\nint planted;void*f(void*x){for(int i=0;i<200;i++){planted++;usleep(1000);}return x;}int main(){pthread_t a,b;pthread_create(&a,0,f,0);pthread_create(&b,0,f,0);pthread_join(a,0);pthread_join(b,0);}' >"$W/r.c"
 xcrun --sdk iphonesimulator clang -target arm64-apple-ios17.0-simulator -fsanitize=thread -g "$W/r.c" -o "$W/r" && for o in "" ":log_path=$OUT/small-file";do SIMCTL_CHILD_TSAN_OPTIONS="halt_on_error=0$o" xcrun simctl spawn "$U" "$W/r" >>"$OUT/small-stderr.log" 2>&1;done;grep -c "WARNING: ThreadSanitizer" "$OUT"/small-*;fi
go(){ local o=();[ -z "${SAN:-}" ]||[ "$1" != $ID ]||o=(--stderr="$OUT/sanitizer-$SECONDS.log");SIMCTL_CHILD_TSAN_OPTIONS=halt_on_error=0:report_signal_unsafe=0:log_path="$OUT/sanitizer-report" SIMCTL_CHILD_ASAN_OPTIONS=detect_leaks=0 xcrun simctl launch ${o[@]+"${o[@]}"} "$U" "$1"; };go $ID||{ say "did not launch";exit 1;};D=$(xcrun simctl get_app_container "$U" $ID data)/Library/Negatives/d/out/test
stops=0;last=;bg=0;T0=$SECONDS;while [ $((SECONDS-T0)) -lt ${MAX:-1100} ];do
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
xcrun simctl spawn "$U" log show --last 15m --style compact --predicate 'process == "Negatives" AND (messageType >= 16 OR eventMessage CONTAINS[c] "transport security")' 2>/dev/null|tail -200 >"$OUT/ios.log"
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
R=$?
if [ "${SAN:-}" = thread ];then echo "races:";cat "$OUT"/sanitizer* 2>/dev/null|grep "^SUMMARY"|sort|uniq -c
 cat "$OUT"/sanitizer* 2>/dev/null|grep -q deliberateRace||{ say "the planted race was not reported, so an empty list means nothing";exit 1;};fi
exit $R
