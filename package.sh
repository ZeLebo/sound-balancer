#!/bin/sh
set -eu
cd "$(dirname "$0")"

PUBLIC_BUILD=1 ./build.sh
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
archive="Sound-Balancer-v$version-macos-universal.zip"
mkdir -p dist/release
stage=$(mktemp -d .build/package.XXXXXX)
trap 'rm -rf "$stage"' EXIT
ditto -c -k --norsrc --keepParent 'dist/public/Sound Balancer.app' "$stage/$archive"
(cd "$stage" && shasum -a 256 "$archive" > SHA256SUMS)
mv "$stage/$archive" "$stage/SHA256SUMS" dist/release/
