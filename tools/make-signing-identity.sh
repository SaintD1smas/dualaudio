#!/bin/zsh
# Creates a local code-signing identity "DualAudio Local Signing" in the login keychain, once.
# Why: the app is signed ad hoc, so every rebuild looks like a new app to macOS, which asks again for the
# System Audio Recording permission. A fixed identity keeps the permission across rebuilds.
# Only this machine trusts it; it is not a Developer ID. The private key stays in the keychain.
# macOS will ask for your login password and for access to the key; choose "Always Allow" for codesign.
set -e
NAME="DualAudio Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
# The system openssl: newer ones write containers that the keychain cannot read
OPENSSL=/usr/bin/openssl

if security find-identity -v -p codesigning | grep -q "$NAME"; then
  echo "The identity \"$NAME\" already exists and is trusted:"
  security find-identity -v -p codesigning | grep "$NAME"
  exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

echo "1/4 creating the key and certificate (valid 10 years)"
$OPENSSL req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$WORK/openssl.cnf" \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null

echo "2/4 importing into the login keychain"
PASS=$($OPENSSL rand -hex 12)
$OPENSSL pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$NAME" -out "$WORK/id.p12" -passout "pass:$PASS" 2>/dev/null
security import "$WORK/id.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign -T /usr/bin/security >/dev/null

echo "3/4 trusting it for code signing on this Mac (macOS asks for your password)"
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$WORK/cert.pem"

echo "4/4 result:"
security find-identity -v -p codesigning | grep "$NAME" || { echo "The identity is not listed as valid"; exit 1; }
