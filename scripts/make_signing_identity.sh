#!/usr/bin/env bash
# OPTIONAL, opt-in: create a local self-signed code-signing identity "StudioRec Local Signing".
#
# Why: build_app.sh signs ad-hoc with a requirement pinned to the bundle id, which already keeps
# the identity stable across rebuilds. A real (even self-signed) certificate is the belt-and-braces
# option: macOS then ties Screen Recording / Camera / Microphone grants to that certificate, so
# they survive rebuilds, reinstalls and macOS updates. build_app.sh picks the identity up
# automatically once it exists.
#
# This does NOT make the app notarized and does NOT bypass Gatekeeper on other Macs.
# Nothing is created unless you run this script and confirm.
#
# Usage:  scripts/make_signing_identity.sh [--yes] | --remove
set -euo pipefail

NAME="StudioRec Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

have_identity() { security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$NAME\""; }

if [[ "${1:-}" == --remove ]]; then
  if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    security delete-identity -c "$NAME" "$KEYCHAIN"
    echo "Removed identity \"$NAME\". Builds fall back to ad-hoc signing."
  else
    echo "Identity \"$NAME\" not found; nothing to remove."
  fi
  exit 0
fi

if [[ "$(uname -s)" != Darwin ]]; then echo "macOS only." >&2; exit 1; fi
if have_identity; then
  echo "Identity \"$NAME\" already exists. Nothing to do."
  exit 0
fi

if [[ "${1:-}" != --yes ]]; then
  cat <<EOF
This will create a self-signed code-signing certificate "$NAME"
(valid 10 years, local to this Mac) in your login keychain and trust it for code signing.
macOS may ask for your login password. Remove it later with: scripts/make_signing_identity.sh --remove
EOF
  read -r -p "Continue? [y/N] " answer
  [[ "$answer" == [yY]* ]] || { echo "Cancelled."; exit 1; }
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chmod 700 "$work"
pass="$(/usr/bin/openssl rand -hex 16)"

cat > "$work/openssl.cnf" <<EOF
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

# /usr/bin/openssl (LibreSSL) writes a PKCS#12 that the macOS keychain can import.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/openssl.cnf" \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" \
  -name "$NAME" -out "$work/id.p12" -passout "pass:$pass"

security import "$work/id.p12" -k "$KEYCHAIN" -P "$pass" -T /usr/bin/codesign >/dev/null
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$work/cert.pem"

if have_identity; then
  echo "Created identity \"$NAME\"."
  echo "Rebuild with scripts/build_app.sh (it is used automatically)."
  echo "You must grant Screen Recording / Camera / Microphone once more for the new signature."
else
  echo "Certificate imported but not listed as a valid code-signing identity yet." >&2
  echo "Open Keychain Access, find \"$NAME\" and set Trust > Code Signing to Always Trust." >&2
  exit 1
fi
