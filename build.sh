#!/bin/sh
set -eu
cd "$(dirname "$0")"

mkdir -p .build dist
stage=$(mktemp -d .build/stage.XXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Sound Balancer.app"
destination="dist/Sound Balancer.app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources"
for language in en ru; do
    target="$app/Contents/Resources/$language.lproj"
    mkdir -p "$target"
    cp Resources/"$language.lproj/"*.strings "$target/"
done
export MACOSX_DEPLOYMENT_TARGET
MACOSX_DEPLOYMENT_TARGET=$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' Info.plist)
if [ "${PUBLIC_BUILD:-0}" = 1 ]; then
    for arch in arm64 x86_64; do
        swiftc -target "$arch-apple-macosx$MACOSX_DEPLOYMENT_TARGET" -swift-version 6 -O \
            -module-cache-path .build/modules Sources/*.swift -o "$stage/SoundBalancer-$arch"
    done
    lipo -create "$stage/SoundBalancer-arm64" "$stage/SoundBalancer-x86_64" \
        -output "$app/Contents/MacOS/SoundBalancer"
    codesign --force --sign - "$app"
else
    swiftc -swift-version 6 -O -module-cache-path .build/modules Sources/*.swift -o "$app/Contents/MacOS/SoundBalancer"
fi

if [ "${PUBLIC_BUILD:-0}" = 1 ]; then
    destination="dist/public/Sound Balancer.app"
elif [ -n "${SIGNING_IDENTITY:-}" ]; then
    codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none "$app"
else
    signer="${RCODESIGN:-.build/tools/apple-codesign-0.29.0-aarch64-apple-darwin/rcodesign}"
    if [ ! -x "$signer" ]; then
        echo 'Set RCODESIGN to rcodesign or SIGNING_IDENTITY to an existing Apple signing identity.' >&2
        exit 1
    fi
    cert=.signing/certificate.pem
    key=.signing/private-key.pem
    if [ ! -d .signing ]; then
        (
            umask 077
            mkdir .signing
            openssl req -new -newkey rsa:3072 -nodes -x509 -days 7300 \
                -subj '/CN=Sound Balancer Local Code Signing' \
                -addext 'basicConstraints=critical,CA:FALSE' \
                -addext 'keyUsage=critical,digitalSignature' \
                -addext 'extendedKeyUsage=codeSigning' \
                -keyout "$stage/key.pem" -out "$cert"
            openssl pkcs8 -topk8 -nocrypt -in "$stage/key.pem" -out "$key"
        )
    fi
    if [ ! -s "$key" ] || [ ! -s "$cert" ]; then
        echo 'Restore the original .signing certificate and key before rebuilding.' >&2
        exit 1
    fi
    openssl x509 -in "$cert" -outform DER -out "$stage/certificate.der"
    fingerprint=$(shasum "$stage/certificate.der" | cut -d ' ' -f 1)
    identifier=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' Info.plist)
    csreq -r="identifier \"$identifier\" and certificate leaf = H\"$fingerprint\"" -b "$stage/requirement"
    "$signer" sign --timestamp-url none --pem-file "$cert" --pem-file "$key" \
        --code-requirements-file "$stage/requirement" "$app"
fi
codesign --verify --strict --verbose=2 "$app"
codesign -d -r- "$app"
mkdir -p "$(dirname "$destination")"
if [ -e "$destination" ]; then
    mv "$destination" "$stage/previous.app"
    if ! mv "$app" "$destination"; then
        mv "$stage/previous.app" "$destination"
        exit 1
    fi
else
    mv "$app" "$destination"
fi
