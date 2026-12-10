#!/usr/bin/env bash
set -euo pipefail

# Create a self-signed local Code Signing certificate ("AgySense Dev") in the user's login keychain.
# Why: macOS TCC pins ad-hoc signed apps by binary CDHash, so every rebuild breaks permissions.
# Signing with a stable certificate gives AgySense.app a stable Designated Requirement so
# Microphone / Screen Recording / Accessibility permissions survive every future rebuild!

CERT_NAME="${1:-AgySense Dev}"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "${KEYCHAIN}" 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
  echo "✅ Certificate '${CERT_NAME}' already exists in login keychain."
  exit 0
fi

TMP_DIR="$(mktemp -d /tmp/agy-cert.XXXXXX)"
trap 'rm -rf "${TMP_DIR}"' EXIT

cat > "${TMP_DIR}/cert.cfg" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = codesign_ext
prompt             = no

[ req_dn ]
CN = ${CERT_NAME}

[ codesign_ext ]
keyUsage         = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "${TMP_DIR}/key.pem" \
  -out "${TMP_DIR}/cert.pem" \
  -days 3650 \
  -config "${TMP_DIR}/cert.cfg" 2>/dev/null

# Package as PKCS#12 (using legacy algorithm flags for macOS security import compatibility)
openssl pkcs12 -export \
  -inkey "${TMP_DIR}/key.pem" \
  -in "${TMP_DIR}/cert.pem" \
  -out "${TMP_DIR}/cert.p12" \
  -passout pass:agysense \
  -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 2>/dev/null \
|| openssl pkcs12 -export \
  -inkey "${TMP_DIR}/key.pem" \
  -in "${TMP_DIR}/cert.pem" \
  -out "${TMP_DIR}/cert.p12" \
  -passout pass:agysense 2>/dev/null

echo "Importing '${CERT_NAME}' into login keychain (macOS may ask to confirm trust for Code Signing)..."
security import "${TMP_DIR}/cert.p12" -k "${KEYCHAIN}" -P agysense -T /usr/bin/codesign
security add-trusted-cert -r trustRoot -p codeSign -k "${KEYCHAIN}" "${TMP_DIR}/cert.pem"

echo ""
security find-identity -v -p codesigning "${KEYCHAIN}" | grep "${CERT_NAME}" || true
echo "✅ Done! Future rebuilds signed with '${CERT_NAME}' will keep macOS TCC permissions permanently."
