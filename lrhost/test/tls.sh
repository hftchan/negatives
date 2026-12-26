#!/bin/bash
# test/tls.sh <dir> <name> : a throwaway certificate authority and server certificate, for the simulator only
set -euo pipefail;mkdir -p "$1";cd "$1"
cat >ca.cnf <<X
[req]
distinguished_name=dn
prompt=no
x509_extensions=ca
[dn]
CN=Negatives simulator CA
[ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
X
cat >leaf.cnf <<X
[req]
distinguished_name=dn
prompt=no
[dn]
CN=$2
[leaf]
subjectAltName=DNS:$2
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
X
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 30 -config ca.cnf -keyout ca.key -out ca.pem 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -sha256 -config leaf.cnf -keyout key.pem -out req.pem 2>/dev/null
openssl x509 -req -in req.pem -CA ca.pem -CAkey ca.key -set_serial 4711 -days 30 -sha256 -extfile leaf.cnf -extensions leaf -out cert.pem 2>/dev/null
openssl verify -CAfile ca.pem cert.pem
