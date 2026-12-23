#!/bin/sh
# prepare.sh <Install Negative Lab Pro v3.x.exe> [data-dir]
# Unpacks YOUR copy of the plug-in, its camera profiles, film looks and presets, unmodified, and writes config.json. Nothing here goes in git.
# Needs about 1.2 GB. Safe to run again after an update: your settings (prefs.lua) and an existing config.json are kept, only missing config lines are added.
set -e
I=$(realpath "$1"); D=${2:-$HOME/.local/share/lrhost}; mkdir -p "$D/x" "$D/files"; D=$(realpath "$D")
docker run --rm -v "$(dirname "$I")":/i:ro -v "$D/x":/x debian:13-slim sh -ec 'apt-get -qq update; apt-get -qq install -y 7zip >/dev/null 2>&1; trap "chown -R \"$2\" /x" EXIT; cd /x; 7z x -y -o/x "/i/$1" "Lightroom/*" "CameraRaw/CameraProfiles/*v2.3.dcp" "CameraRaw/Settings/*" "\$APPDATA/Negative Lab Pro/Presets/*" -r >/x/unpack.log || { tail -5 /x/unpack.log; exit 1; }; rm -rf /x/presets; mkdir /x/presets; mv "/x/\$APPDATA/Negative Lab Pro/Presets" /x/presets/; rm -r "/x/\$APPDATA"' - "$(basename "$I")" "$(id -u):$(id -g)"
P=$(ls -d "$D"/x/Lightroom/Modules/*.lrplugin | head -1); H=$(tailscale ip -4 2>/dev/null | head -1)
python3 - "$D" "$P" "${H:-127.0.0.1}" <<'P'
import json,os,sys
D,P,H=sys.argv[1:];f=D+'/config.json';c=json.load(open(f)) if os.path.exists(f) else {}
n=dict(plugin=P,dcp=D+'/x/CameraRaw/CameraProfiles/NegativeLab Camera Profiles',looks=D+'/x/CameraRaw/Settings/NLP Enhanced Settings',presets=D+'/x/presets/Presets',state=D+'/prefs.lua',files=D+'/files',host=H,port=8790,relay=[])
json.dump({**n,**c},open(f,'w'),indent=1)
for k in('dcp','looks','presets'):print(k,sum(len(x[2])for x in os.walk({**n,**c}[k])),'files')
P
echo "start: node $(dirname "$(realpath "$0")")/serve.mjs $D/config.json"
