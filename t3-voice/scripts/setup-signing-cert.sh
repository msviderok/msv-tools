#!/bin/bash
set -euo pipefail

identity_name='T3 Voice Local Dev'
keychain="$HOME/Library/Keychains/login.keychain-db"

find_identity() {
    # Include identities with no explicit trust setting.
    security find-identity -p codesigning "$keychain" |
        awk -v name="\"$identity_name\"" '!found && index($0, name) { print $2; found = 1 }'
}

identity="$(find_identity)"
if [[ -z "$identity" ]]; then
    if security find-certificate -c "$identity_name" "$keychain" >/dev/null 2>&1; then
        printf 'Certificate "%s" exists without a usable private key in the login keychain.\n' "$identity_name" >&2
        exit 1
    fi

    umask 077
    temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/t3-voice-signing.XXXXXX")"
    trap 'rm -rf -- "$temp_dir"' EXIT
    trap 'exit 1' HUP INT TERM
    cat > "$temp_dir/openssl.cnf" <<'OPENSSL'
[req]
prompt = no
distinguished_name = subject
x509_extensions = signing

[subject]
CN = T3 Voice Local Dev

[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
OPENSSL

    /usr/bin/openssl req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 3653 \
        -config "$temp_dir/openssl.cnf" -keyout "$temp_dir/key.pem" -out "$temp_dir/cert.pem"
    passphrase="$(/usr/bin/openssl rand -hex 32)"
    /usr/bin/openssl pkcs12 -export -inkey "$temp_dir/key.pem" -in "$temp_dir/cert.pem" \
        -name "$identity_name" -out "$temp_dir/identity.p12" -passout fd:3 3<<<"$passphrase"
    security import "$temp_dir/identity.p12" -k "$keychain" -f pkcs12 -P "$passphrase" \
        -T /usr/bin/codesign -T /usr/bin/security >&2
    identity="$(find_identity)"
    if [[ -z "$identity" ]]; then
        printf 'Could not find the imported signing identity "%s".\n' "$identity_name" >&2
        exit 1
    fi
fi

printf '%s "%s"\n' "$identity" "$identity_name"
