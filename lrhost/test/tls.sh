#!/bin/bash
# test/tls.sh <dir> <name> : a throwaway certificate authority and server certificate, for the simulator only
set -euo pipefail;mkdir -p "$1";cd "$1"
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 2 -keyout ca.key -out ca.pem -subj "/CN=Negatives simulator CA" -addext basicConstraints=critical,CA:TRUE 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout key.pem -out req.pem -subj "/CN=$2" 2>/dev/null
printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' "$2" >ext
openssl x509 -req -in req.pem -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -sha256 -extfile ext -out cert.pem 2>/dev/null
