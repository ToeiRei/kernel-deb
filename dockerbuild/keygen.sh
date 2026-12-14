#!/usr/bin/env bash
# Creates the kernel-deb signing key (run inside the build image by 'make keygen').
# One key signs both the modules and the kernel image (Secure Boot via MOK).
set -euo pipefail

KEY=/keys/signing_key.pem      # private key + certificate (MODULE_SIG_KEY wants both)
CERT=/keys/signing_cert.pem    # certificate only (sbsign/sbverify)
DER=/certs/kernel-deb-signing.der   # public, committed, for mokutil --import

if [[ -e "$KEY" ]]; then
    echo "A signing key already exists at keys/signing_key.pem; refusing to overwrite it." >&2
    echo "Every machine and every user's MOK enrollment depends on it. Remove it by hand only if you really mean to rotate." >&2
    exit 1
fi

tmp=$(mktemp -d)
cat > "$tmp/x509.genkey" <<'EOF'
[ req ]
default_bits = 4096
distinguished_name = req_distinguished_name
prompt = no
string_mask = utf8only
x509_extensions = exts

[ req_distinguished_name ]
O = kernel-deb
CN = toeirei kernel-deb signing key

[ exts ]
basicConstraints = critical,CA:FALSE
keyUsage = digitalSignature
extendedKeyUsage = codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF

openssl req -new -x509 -nodes -utf8 -sha256 -days 3650 -batch \
    -config "$tmp/x509.genkey" -keyout "$tmp/key.pem" -out "$tmp/cert.pem"

mkdir -p /certs
umask 077
cat "$tmp/key.pem" "$tmp/cert.pem" > "$KEY"
cp "$tmp/cert.pem" "$CERT"
openssl x509 -in "$tmp/cert.pem" -outform DER -out "$DER"
chmod 600 "$KEY" "$CERT"
chmod 644 "$DER"
chown "${HOST_UID:-0}:${HOST_GID:-0}" "$KEY" "$CERT" "$DER"
rm -rf "$tmp"

echo "Created keys/signing_key.pem, keys/signing_cert.pem and certs/kernel-deb-signing.der"
openssl x509 -in "$CERT" -noout -subject -enddate -fingerprint -sha256
echo
echo "Back up dockerbuild/keys/ somewhere safe that is not a build machine."
echo "Losing it means every Secure Boot user has to enroll a new key."
