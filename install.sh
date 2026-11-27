#!/bin/sh
set -eu

version=v0.2.1
archive="Sound-Balancer-$version-macos-universal.zip"
release="https://github.com/ZeLebo/sound-balancer/releases/download/$version"
apps="$HOME/Applications"
installed="$apps/Sound Balancer.app"
identifier=local.soundbalancer.macos

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

check_app() {
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$1/Contents/Info.plist") || return 1
    [ "$bundle_id" = "$identifier" ] && [ ! -L "$1" ] && codesign --verify --strict "$1"
}

check_replaceable() {
    check_app "$installed" || die "Another item is already at $installed."
    codesign -dvv "$installed" 2>&1 | grep -Fxq 'Signature=adhoc' \
        || die "The existing app is signed with a different identity. Keep it or move it before installing the public build."
    if ps -axo comm= | awk -v executable="$installed/Contents/MacOS/SoundBalancer" '
        { sub(/^[[:space:]]+/, ""); if ($0 == executable) found = 1 }
        END { exit !found }
    '; then
        die 'Quit Sound Balancer from its menu and run this command again.'
    fi
}

case "${1:-install}" in
    install)
        [ "$(uname -s)" = Darwin ] || die 'Sound Balancer requires macOS.'
        macos=$(sw_vers -productVersion)
        [ "${macos%%.*}" -ge 15 ] || die 'Sound Balancer requires macOS 15 or later.'

        mkdir -p "$apps"
        if [ -e "$installed" ] || [ -L "$installed" ]; then check_replaceable; fi
        stage=$(mktemp -d "$apps/.sound-balancer.XXXXXX")
        trap 'rm -rf "$stage"' EXIT
        curl -fLsS "$release/$archive" -o "$stage/$archive"
        curl -fLsS "$release/SHA256SUMS" -o "$stage/SHA256SUMS"
        (cd "$stage" && grep -F "  $archive" SHA256SUMS | shasum -a 256 -c -)

        ditto -x -k "$stage/$archive" "$stage"
        candidate="$stage/Sound Balancer.app"
        check_app "$candidate" || die 'The downloaded app did not pass signature verification.'
        if [ -e "$installed" ]; then
            check_replaceable
            mv "$installed" "$stage/previous.app"
            if ! mv "$candidate" "$installed"; then
                if ! mv "$stage/previous.app" "$installed"; then
                    trap - EXIT
                    die "The previous app is available in $stage/previous.app."
                fi
                exit 1
            fi
        else
            mv "$candidate" "$installed"
        fi
        printf 'Installed at %s\n' "$installed"
        ;;
    uninstall)
        if [ ! -e "$installed" ] && [ ! -L "$installed" ]; then
            printf '%s\n' 'Sound Balancer is not installed in ~/Applications.'
            exit 0
        fi
        check_replaceable
        [ -d "$HOME/.Trash" ] || mkdir -p "$HOME/.Trash"
        trashed="$HOME/.Trash/Sound Balancer ($(uuidgen)).app"
        mv "$installed" "$trashed"
        printf '%s\n' 'Moved Sound Balancer to the Trash. Preferences are kept.'
        ;;
    *) die 'Usage: sh install.sh [install|uninstall]' ;;
esac
