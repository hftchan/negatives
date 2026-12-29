#!/bin/bash
# tools/get_orient.sh <orient.bin> : fetches the weights that tell which way up a photo is (tinylens/image-orientation-small, Apache 2.0, see licenses/) and packs them for native/c/orient.c
set -euo pipefail
O=$1;H=$(cd "$(dirname "$0")" && pwd);REV=dfe36fa8bc66cd6242cde1fc85baba2053c60763;SUM=6360bc188587673af07e9b28fc342a5d57e7023456fab725fa787d0947f3344e
sum(){ if command -v sha256sum >/dev/null;then sha256sum "$1";else shasum -a 256 "$1";fi|cut -d' ' -f1;}
[ ! -f "$O" ]||[ "$(sum "$O")" != $SUM ]||exit 0
T=$(mktemp -d);trap 'rm -rf "$T"' EXIT
curl -sfL --retry 4 -o "$T/m.safetensors" "https://huggingface.co/tinylens/image-orientation-small/resolve/$REV/model.safetensors"
P=python3;python3 -c 'import numpy' 2>/dev/null||{ python3 -m venv "$T/v";"$T/v/bin/pip" -q install numpy;P=$T/v/bin/python;}
"$P" "$H/orient_weights.py" "$T/m.safetensors" "$T/o"
[ "$(sum "$T/o")" = $SUM ]||{ echo "orient.bin is not what it should be: $(sum "$T/o")" >&2;exit 1;}
mkdir -p "$(dirname "$O")";mv "$T/o" "$O"
