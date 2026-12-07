#!/bin/bash
# Creates a self-signed code signing identity for Pulse.
#
#   make-identity.sh --dev              the development identity, in a keychain of its own
#                                       ($PULSE_SIGNING_HOME/dev, default ~/.config/pulse-signing/dev);
#                                       does nothing if it exists. Builds sign with it from then on.
#   make-identity.sh --delete-dev       removes it (and the development launcher)
#   make-identity.sh --release [DIR]    the release identity, once, by the maintainer:
#                                       DIR/pulse-code-signing.p12, its password and the
#                                       public certificate (default ~/.config/pulse-signing/release)
#
# Never touches the login keychain and changes no trust settings. The release key
# must never be committed: keep DIR offline, and its contents in the SIGNING_P12
# and SIGNING_P12_PASSWORD secrets (CONTRIBUTING.md, Signing).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/common.sh"

# Key and certificate with the code signing extended key usage, 30 years.
make_certificate() { # name, directory
    local name="$1" dir="$2"
    cat > "$dir/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF
    openssl req -x509 -newkey rsa:3072 -nodes -days 10950 -config "$dir/cert.cnf" \
        -keyout "$dir/key.pem" -out "$dir/certificate.pem" 2>/dev/null
    rm -f "$dir/cert.cnf"
}

make_p12() { # name, directory, password, output
    # -legacy: macOS's security tool can't read the default PKCS#12 encryption of OpenSSL 3.
    openssl pkcs12 -export -legacy -inkey "$2/key.pem" -in "$2/certificate.pem" -name "$1" -out "$4" -passout "pass:$3" 2>/dev/null \
      || openssl pkcs12 -export -inkey "$2/key.pem" -in "$2/certificate.pem" -name "$1" -out "$4" -passout "pass:$3" \
           -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
}

sha1_of_certificate() {
    openssl x509 -in "$1" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f'
}

case "${1:-}" in
--dev)
    if [[ -f "$PULSE_DEV_KEYCHAIN" ]]; then
        echo "The development identity exists: $PULSE_DEV_KEYCHAIN"
        exit 0
    fi
    mkdir -p "$PULSE_DEV_DIR"
    chmod 700 "$PULSE_DEV_DIR"
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    make_certificate "$PULSE_DEV_CERT_NAME" "$WORK"
    make_p12 "$PULSE_DEV_CERT_NAME" "$WORK" "$PULSE_DEV_KEYCHAIN_PASSWORD" "$WORK/identity.p12"
    # create-keychain adds it to the user's search list: put the list back, the
    # scripts always name the keychain.
    SEARCH_LIST=()
    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        SEARCH_LIST+=("${line//\"/}")
    done < <(security list-keychains -d user)
    security create-keychain -p "$PULSE_DEV_KEYCHAIN_PASSWORD" "$PULSE_DEV_KEYCHAIN"
    security list-keychains -d user -s "${SEARCH_LIST[@]}"
    security set-keychain-settings "$PULSE_DEV_KEYCHAIN"   # never locks by itself
    security unlock-keychain -p "$PULSE_DEV_KEYCHAIN_PASSWORD" "$PULSE_DEV_KEYCHAIN"
    security import "$WORK/identity.p12" -k "$PULSE_DEV_KEYCHAIN" -P "$PULSE_DEV_KEYCHAIN_PASSWORD" -T /usr/bin/codesign >/dev/null
    # Lets codesign use the key without a dialog.
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PULSE_DEV_KEYCHAIN_PASSWORD" "$PULSE_DEV_KEYCHAIN" >/dev/null
    echo "Created \"$PULSE_DEV_CERT_NAME\" ($(sha1_of_certificate "$WORK/certificate.pem")) in $PULSE_DEV_KEYCHAIN"
    echo "make app now signs with it and builds a development launcher pinned to it."
    ;;
--delete-dev)
    security delete-keychain "$PULSE_DEV_KEYCHAIN" 2>/dev/null || true
    rm -rf "$PULSE_DEV_DIR"
    echo "Deleted $PULSE_DEV_DIR"
    ;;
--release)
    DIR="${2:-$PULSE_SIGNING_HOME/release}"
    P12="$DIR/pulse-code-signing.p12"
    if [[ -e "$P12" ]]; then
        echo "error: $P12 exists. The release identity is made once: a new one needs a new launcher," >&2
        echo "       and every user approves the service again." >&2
        exit 1
    fi
    mkdir -p "$DIR"
    chmod 700 "$DIR"
    umask 077
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    make_certificate "$PULSE_RELEASE_CERT_NAME" "$WORK"
    PASSWORD="$(openssl rand -base64 33 | tr -d '\n/+=')"
    make_p12 "$PULSE_RELEASE_CERT_NAME" "$WORK" "$PASSWORD" "$P12"
    printf '%s' "$PASSWORD" > "$DIR/pulse-code-signing.password"
    cp "$WORK/certificate.pem" "$DIR/pulse-code-signing.pem"
    SHA1="$(sha1_of_certificate "$DIR/pulse-code-signing.pem")"
    cat <<EOF
Created "$PULSE_RELEASE_CERT_NAME" (SHA-1 $SHA1):
  $P12                  the private key: never commit it
  $DIR/pulse-code-signing.password
  $DIR/pulse-code-signing.pem                  the public certificate

Next (CONTRIBUTING.md, Signing):
  1. Back up $DIR somewhere offline.
  2. gh secret set SIGNING_P12 --repo fstormacq/pulse < <(base64 -i "$P12")
     gh secret set SIGNING_P12_PASSWORD --repo fstormacq/pulse < "$DIR/pulse-code-signing.password"
  3. scripts/signing/build-launcher.sh --release "$DIR/pulse-code-signing.pem"
     then commit packaging/launcher in a pull request.
EOF
    ;;
*)
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
