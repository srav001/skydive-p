#!/bin/bash
# A dedicated local signing identity, independent of the source tree and builds.
# Never silently mint a replacement or fall back to ad-hoc signing.
set +x
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
login="$HOME/Library/Keychains/login.keychain-db"
name="Skydive Local Code Signing"

fail() { echo "$*" >&2; exit 1; }
[[ $# == 1 ]] || fail "Usage: $0 --setup | path/to/Skydive.app"

if [[ $1 == --setup ]]; then
    [[ -f "$login" ]] || fail "A login keychain is required."
    if security find-certificate -c "$name" "$login" >/dev/null 2>&1; then
        fail "Skydive signing certificate already exists. Keep it; do not recreate it."
    elif [[ $? != 44 ]]; then
        fail "Cannot check the login keychain."
    fi
    tmp=$(mktemp -d /private/tmp/skydive-signing.XXXXXXXX)
    trap 'rm -rf "$tmp"' EXIT
    cat >"$tmp/cert.cnf" <<EOF
[req]
prompt = no
distinguished_name = dn
x509_extensions = usage
[dn]
CN = $name
[usage]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
    # Encrypt the temporary key as well as the import file. Only codesign
    # gets access to the non-exportable key. No system trust settings change.
    wrap=$(openssl rand -hex 32)
    printf '%s\n' "$wrap" | openssl req -newkey rsa:3072 -x509 -sha256 -days 7300 -config "$tmp/cert.cnf" \
        -passout stdin -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>"$tmp/request.log" || fail "Certificate creation failed."
    printf '%s\n%s\n' "$wrap" "$wrap" | openssl pkcs12 -export -passin stdin -passout stdin \
        -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -name "$name" -out "$tmp/identity.p12"
    # Authorize codesign on this key only. Never change the login keychain's
    # lock policy, partition lists, search order or other keys' permissions.
    printf 'import %s/identity.p12 -x -k "%s" -P %s -T /usr/bin/codesign\n' "$tmp" "$login" "$wrap" |
        security -i >/dev/null 2>&1 || fail "Could not import the Skydive identity into your login keychain."
    security find-certificate -c "$name" "$login" >/dev/null
    echo "Created the Skydive signing identity. Reuse it for all updates."
    exit 0
fi

app=$1
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist") == dev.srav001.Skydive ]] ||
    fail "Not a Skydive bundle."
if [[ -n ${SIGN_IDENTITY:-} ]]; then
    [[ "$SIGN_IDENTITY" != - ]] || fail "Ad-hoc signing loses permissions on updates."
    signer=(--sign "$SIGN_IDENTITY")
else
    security find-certificate -c "$name" "$login" >/dev/null 2>&1 ||
        fail "Skydive signing certificate missing. Restore it, or run scripts/sign-app.sh --setup on a new Mac."
    signer=(--sign "$name" --keychain "$login")
fi
for item in "$app"/Contents/Frameworks/*.dylib "$app"/Contents/Helpers/SkydiveEngine "$app"; do
    codesign --force --timestamp=none "${signer[@]}" "$item"
done
codesign --verify --deep --strict -R='identifier "dev.srav001.Skydive" and certificate leaf[subject.CN] exists' "$app"
