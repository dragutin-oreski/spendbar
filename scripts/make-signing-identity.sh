#!/bin/zsh
# Creates a stable self-signed code-signing identity "SpendBar Dev" in the login keychain.
# Run ONCE. Without this, every rebuild is ad-hoc signed with a new cdhash and the Keychain
# re-prompts for the Claude Code credential items on every build.
#
# Expect up to two GUI password prompts: importing the key, and trusting the cert.
set -euo pipefail

NAME="SpendBar Dev"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$NAME\""; then
  echo "identity '$NAME' already present:"
  security find-identity -v -p codesigning | grep "$NAME"
  exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/req.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions    = ext
prompt             = no
[dn]
CN = $NAME
[ext]
basicConstraints       = critical, CA:false
keyUsage               = critical, digitalSignature
extendedKeyUsage       = critical, codeSigning
subjectKeyIdentifier   = hash
CNF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/req.cnf" >/dev/null 2>&1

# macOS `security import` rejects OpenSSL 3's default PKCS#12 encryption; use -legacy when available.
if ! openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
      -out "$TMP/id.p12" -passout pass:spendbar -name "$NAME" 2>/dev/null; then
  openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
      -out "$TMP/id.p12" -passout pass:spendbar -name "$NAME"
fi

# -T: let codesign use the private key without a per-use prompt.
security import "$TMP/id.p12" -k "$KEYCHAIN" -P spendbar -f pkcs12 \
  -T /usr/bin/codesign -T /usr/bin/security -T /usr/bin/productbuild

# User-level trust for code signing (no sudo). This is the step that may prompt for your login password.
security add-trusted-cert -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"

echo
security find-identity -v -p codesigning | grep "$NAME" || {
  echo "identity not visible to codesign yet - open Keychain Access, find '$NAME', set Code Signing trust to Always Trust." >&2
  exit 1
}
echo "done."
