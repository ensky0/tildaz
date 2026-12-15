#!/bin/sh
# TildaZ installer for Linux and macOS.
#
#   curl -LsSf https://tildaz.dev/install.sh | sh
#
# What it does:
#   1. Finds the latest release (or TILDAZ_VERSION) on GitHub.
#   2. Downloads the release file and its .sha256, and stops if they differ.
#   3. Linux: unpacks the release tarball into $XDG_DATA_HOME/tildaz and runs its
#      install.sh, which adds the app menu entry, the icon, ~/.local/bin/tildaz
#      and the GNOME / Cinnamon Shell extension.
#      macOS: copies TildaZ.app into /Applications (or ~/Applications), and
#      clears the permission records and auto-start entries of releases
#      before 0.11.0, which used another app ID.
#   4. Starts TildaZ once. TildaZ sets up auto-start itself on its first run.
#
# It always installs, even the version you already have, so running it again
# repairs a broken install. It also installs while TildaZ is running: the running
# TildaZ keeps its open shells and stays on the old version until you quit it
# and start it again. Windows (install.ps1) does the same. "tildaz --update"
# runs this script.
#
# Everything goes into your user account. No sudo is needed.
#
# Environment:
#   TILDAZ_VERSION=0.10.4   install this release instead of the latest
#   TILDAZ_NO_LAUNCH=1      do not start TildaZ after installing
#
# Source: https://github.com/ensky0/tildaz/blob/main/docs/install.sh
#
# The whole script is one function called on the last line, so a download cut
# off halfway runs nothing.

set -eu

REPO="ensky0/tildaz"

say() { printf '%s\n' "$*"; }
err() { printf 'error: %s\n' "$*" >&2; exit 1; }

CONNECT_FAILED="could not connect to GitHub. Check your network connection and try again."

# Downloads <url> to <file>. A failure tells apart a missing file (HTTP 404: the
# version does not exist), another HTTP error, and no answer at all.
download() { # <url> <file>
    if command -v curl >/dev/null 2>&1; then
        # No -f: an HTTP error still exits 0 and %{http_code} names it. A non-zero
        # exit means no answer came back.
        code=$(curl -sL --retry 3 -o "$2" -w '%{http_code}' "$1") || code=000
    elif command -v wget >/dev/null 2>&1; then
        # wget -S prints the status line of every response; the last one is the answer.
        if wget -q -S -O "$2" "$1" 2> "$2.headers"; then
            code=200
        else
            code=$(sed -n 's/^ *HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' "$2.headers" | tail -n 1)
            [ -n "$code" ] || code=000
        fi
        rm -f "$2.headers"
    else
        err "curl or wget is required"
    fi
    case "$code" in
        2??) ;;
        000) err "$CONNECT_FAILED" ;;
        404) err "TildaZ $TAG was not found. See https://github.com/$REPO/releases for the versions you can install." ;;
        *) err "download failed (HTTP $code): $1" ;;
    esac
}

# Reads the tag from the address GitHub redirects /releases/latest to. This avoids
# the GitHub API and its rate limit.
latest_tag() {
    url="https://github.com/$REPO/releases/latest"
    if command -v curl >/dev/null 2>&1; then
        final=$(curl -sLI -o /dev/null -w '%{url_effective}' "$url") || err "$CONNECT_FAILED"
    elif command -v wget >/dev/null 2>&1; then
        final=$(wget -q -S --spider "$url" 2>&1 | sed -n 's/^ *[Ll]ocation: *//p' | tail -n 1 | tr -d '\r')
        [ -n "$final" ] || err "$CONNECT_FAILED"
    else
        err "curl or wget is required"
    fi
    printf '%s\n' "${final##*/}"
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d ' ' -f 1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | cut -d ' ' -f 1
    else
        err "sha256sum or shasum is required to check the download"
    fi
}

# Downloads a release file and its .sha256 into $TMP, and checks one against the other.
fetch_verified() { # <file name>
    base="https://github.com/$REPO/releases/download/$TAG"
    say "Downloading $1"
    download "$base/$1" "$TMP/$1"
    download "$base/$1.sha256" "$TMP/$1.sha256"
    want=$(cut -d ' ' -f 1 < "$TMP/$1.sha256")
    got=$(sha256_of "$TMP/$1")
    [ -n "$want" ] && [ "$want" = "$got" ] || err "SHA-256 mismatch for $1 (expected $want, got $got). Nothing was installed."
    say "Checked SHA-256"
}

# Replaces <dest> with <new> so a failed copy never leaves a half-installed app.
swap_dir() { # <new> <dest>
    rm -rf "$2.old"
    if [ -e "$2" ]; then mv "$2" "$2.old"; fi
    mv "$1" "$2"
    rm -rf "$2.old"
}

# A running release TildaZ writes "v1 <pid>" into its instance lock file. This
# is how TildaZ itself tells whether an instance is running. Dev builds keep
# their lock files under tildaz-dev, so they do not count. The folder follows the
# app: ~/Library/Caches/tildaz/run on macOS, and on Linux XDG_RUNTIME_DIR, then
# XDG_CACHE_HOME, then ~/.cache. The lock is only read, never taken: holding it
# while a worker starts would make that worker exit.
#
# #926 - A running TildaZ does not stop the install. The install folder is
# swapped by rename, so the running process keeps the files it has open. This
# check only decides whether to start TildaZ afterwards: starting it next to a
# running one would ask to create another instance.
release_running() {
    case "$(uname -s)" in
        Darwin) run_dir=$HOME/Library/Caches/tildaz/run ;;
        *) case "${XDG_RUNTIME_DIR:-}" in
            /*) run_dir=$XDG_RUNTIME_DIR/tildaz/run ;;
            *) case "${XDG_CACHE_HOME:-}" in
                /*) run_dir=$XDG_CACHE_HOME/tildaz/run ;;
                *) run_dir=$HOME/.cache/tildaz/run ;;
            esac ;;
        esac ;;
    esac
    RUNNING_PIDS=
    for lock in "$run_dir"/instance*.lock; do
        [ -f "$lock" ] || continue
        pid=$(sed -n 's/^v1 \([0-9][0-9]*\)$/\1/p' "$lock" | head -n 1)
        [ -n "$pid" ] || continue
        # A crash can leave the PID behind. Count it only if it is still tildaz
        # (macOS ps shows the full path, Linux ps the name).
        name=$(ps -p "$pid" -o comm= 2>/dev/null) || continue
        if [ "${name##*/}" = tildaz ]; then RUNNING_PIDS="$RUNNING_PIDS $pid"; fi
    done
    [ -n "$RUNNING_PIDS" ]
}

# On Linux the install replaces the folder, so a running TildaZ sees its own
# path as "<path> (deleted)". A TildaZ that knows --update reads its path once
# at startup. An older one would write the deleted path into its menu and
# auto-start entries (#926). /proc/<pid>/exe still runs after the replace, so
# the running TildaZ itself is asked.
running_can_update_linux() {
    for pid in $RUNNING_PIDS; do
        "/proc/$pid/exe" --help 2>/dev/null | grep -q -- '--update' || return 1
    done
    return 0
}

install_linux() {
    case "$(uname -m)" in
        x86_64 | amd64) arch=x86_64 ;;
        aarch64 | arm64) arch=aarch64 ;;
        *) err "unsupported CPU: $(uname -m) (TildaZ ships x86_64 and aarch64)" ;;
    esac
    command -v bash >/dev/null 2>&1 || err "bash is required"
    command -v tar >/dev/null 2>&1 || err "tar is required"

    case "${XDG_DATA_HOME:-}" in
        /*) data_home=$XDG_DATA_HOME ;;
        *) data_home=$HOME/.local/share ;;
    esac
    case "${XDG_CONFIG_HOME:-}" in
        /*) config_home=$XDG_CONFIG_HOME ;;
        *) config_home=$HOME/.config ;;
    esac
    dest=$data_home/tildaz

    running=
    if release_running; then running=1; fi
    # Do not install a second copy next to a package or an AppImage. Both copies
    # would share the menu entry name, the auto-start entry and the Shell extension,
    # and whichever ran last would own them.
    if [ -e /usr/bin/tildaz ]; then
        err "TildaZ is already installed by your package manager (/usr/bin/tildaz). Update it with your package manager, or remove that package and run this installer again."
    fi
    # An AppImage records its own path in the entries it writes on its first run.
    appimage=$(sed -n 's/^Exec="\([^"]*\.AppImage\)".*/\1/p' \
        "$config_home/autostart/tildaz.desktop" \
        "$data_home/applications/tildaz.desktop" \
        "$data_home"/applications/tildaz.instance*.desktop 2>/dev/null | head -n 1)
    if [ -n "$appimage" ]; then
        err "TildaZ is already installed as an AppImage ($appimage). Keep using it, or run \"$appimage\" --desktop remove, delete the AppImage, and run this installer again."
    fi

    if [ -n "$running" ] && ! running_can_update_linux; then
        err "This TildaZ is too old to update while it runs. Quit it and run this installer again."
    fi

    name="tildaz-$TAG-linux-$arch"
    fetch_verified "$name.tar.gz"
    tar -xzf "$TMP/$name.tar.gz" -C "$TMP"
    [ -x "$TMP/$name/tildaz" ] || err "the release tarball has no tildaz binary"
    mkdir -p "$data_home"
    # Copy next to the destination first. $TMP may be on another file system.
    rm -rf "$dest.new"
    cp -R "$TMP/$name" "$dest.new"
    swap_dir "$dest.new" "$dest"

    # install.sh adds the menu entry, icon, ~/.local/bin link and Shell extensions.
    if ! bash "$dest/install.sh" --release > "$TMP/install.log" 2>&1; then
        cat "$TMP/install.log" >&2
        err "install.sh failed"
    fi
    say "Installed TildaZ $TAG to $dest"

    case ":$PATH:" in
        *":$HOME/.local/bin:"*) ;;
        *) say "Note: $HOME/.local/bin is not in PATH. The app menu entry works without it." ;;
    esac

    case ":${XDG_CURRENT_DESKTOP:-}:" in
        *:GNOME:*)
            say "GNOME loads the TildaZ Shell extension at login."
            say "Log out and back in. TildaZ then starts by itself."
            return
            ;;
    esac
    if [ -n "$running" ]; then
        say "TildaZ is still running the old version. Quit it and start it again to use $TAG."
        return
    fi
    if [ -n "${TILDAZ_NO_LAUNCH:-}" ] || [ -z "${WAYLAND_DISPLAY:-}" ]; then
        say "Start TildaZ from your app menu."
        return
    fi
    if command -v setsid >/dev/null 2>&1; then
        setsid "$dest/tildaz" > /dev/null 2>&1 < /dev/null &
    else
        nohup "$dest/tildaz" > /dev/null 2>&1 < /dev/null &
    fi
    say "Started TildaZ. Press its hotkey (F1 by default) to show or hide it."
}

# Homebrew keeps a record of each cask under <prefix>/Caskroom. brew may not be in
# PATH here, so the default prefixes are checked too.
brew_cask_installed() {
    for prefix in "$(brew --prefix 2>/dev/null)" /opt/homebrew /usr/local; do
        if [ -n "$prefix" ] && [ -d "$prefix/Caskroom/tildaz" ]; then return 0; fi
    done
    return 1
}

# #914 — Releases before 0.11.0 used the app IDs me.ensky0.tildaz and
# com.ensky0.tildaz. macOS keeps their permission records after the old app is
# gone, and while they are there it does not add the new TildaZ to the Input
# Monitoring and Device Control lists. tccutil only takes an app ID that an app
# on disk claims, so when the old app is gone we register a stub app with the
# old ID for a moment. The stub goes in <apps>: macOS does not look up apps in
# the temporary folder. Records of the current TildaZ (dev.tildaz) are kept.
reset_old_macos_ids() { # <apps>
    lsreg=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    for old_id in me.ensky0.tildaz com.ensky0.tildaz; do
        tccutil reset All "$old_id" >/dev/null 2>&1 && continue
        [ -x "$lsreg" ] || continue
        STUB_DIR=$1/.tildaz-old-id.$$
        stub=$STUB_DIR/old.app
        mkdir -p "$stub/Contents/MacOS"
        printf '#!/bin/sh\n' >"$stub/Contents/MacOS/old"
        chmod +x "$stub/Contents/MacOS/old"
        printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
            '<plist version="1.0"><dict>' \
            "<key>CFBundleIdentifier</key><string>$old_id</string>" \
            '<key>CFBundleExecutable</key><string>old</string>' \
            '<key>CFBundlePackageType</key><string>APPL</string>' \
            '</dict></plist>' >"$stub/Contents/Info.plist"
        "$lsreg" -f "$stub" >/dev/null 2>&1 || true
        tccutil reset All "$old_id" >/dev/null 2>&1 ||
            say "warning: could not clear the old permissions of $old_id"
        "$lsreg" -u "$stub" >/dev/null 2>&1 || true
        rm -rf "$STUB_DIR"
        STUB_DIR=
    done
    # Their auto-start entries would start the new TildaZ a second time at login.
    for label in me.ensky0.tildaz com.tildaz.app; do
        launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
        rm -f "$HOME/Library/LaunchAgents/$label.plist"
    done
}

install_macos() {
    command -v hdiutil >/dev/null 2>&1 || err "hdiutil is required"
    # Do not overwrite a Homebrew install. brew would keep the old version in its
    # record and replace this copy on the next brew upgrade.
    if brew_cask_installed; then
        err "TildaZ is already installed by Homebrew. Update it with: brew upgrade --cask tildaz"
    fi
    if [ -w /Applications ]; then
        apps=/Applications
    else
        apps=$HOME/Applications
    fi
    dest=$apps/TildaZ.app
    running=
    if release_running; then running=1; fi
    # Releases before 0.11.0 used another app ID. Clearing its permission records
    # (reset_old_macos_ids) while that TildaZ runs would take the hotkey away from
    # it, and keeping them would hide the new TildaZ from the permission lists
    # (#914). So that one upgrade still needs TildaZ to quit first.
    if [ -n "$running" ] && [ -f "$dest/Contents/Info.plist" ]; then
        old_id=$(/usr/bin/defaults read "$dest/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
        if [ "$old_id" != dev.tildaz ]; then
            err "A TildaZ older than 0.11.0 is running. Quit it (Cmd+Q) and run this installer again."
        fi
    fi

    name="tildaz-$TAG-macos.dmg"
    fetch_verified "$name"
    mnt=$TMP/mnt
    mkdir -p "$mnt"
    hdiutil attach -nobrowse -readonly -noautoopen -quiet -mountpoint "$mnt" "$TMP/$name" ||
        err "could not open $name"
    MOUNTED=$mnt
    [ -d "$mnt/TildaZ.app" ] || err "the disk image has no TildaZ.app"

    mkdir -p "$apps"
    rm -rf "$dest.new"
    ditto "$mnt/TildaZ.app" "$dest.new"
    # macOS checks who a running app is by the signature of its executable on
    # disk. If the old app folder is deleted while TildaZ runs, that check fails,
    # and the next time the permission records change the running TildaZ loses
    # its hotkey (#926). So the old folder is moved aside, not deleted. It is
    # deleted by the next install that finds TildaZ not running.
    kept=$HOME/Library/Caches/tildaz/replaced
    kept_near=$apps/.tildaz-replaced
    if [ -z "$running" ] || [ ! -e "$dest" ]; then
        rm -rf "$kept" "$kept_near"
        swap_dir "$dest.new" "$dest"
    else
        mkdir -p "$kept"
        # mv across volumes copies and deletes, which is the deletion to avoid.
        if [ "$(stat -f %d "$kept")" != "$(stat -f %d "$dest")" ]; then
            kept=$kept_near
            mkdir -p "$kept"
        fi
        aside=$kept/TildaZ-$$.app
        mv "$dest" "$aside"
        if ! mv "$dest.new" "$dest"; then
            mv "$aside" "$dest"
            err "could not install to $dest. Nothing was changed."
        fi
    fi
    hdiutil detach -quiet "$mnt" || true
    MOUNTED=
    reset_old_macos_ids "$apps"
    say "Installed TildaZ $TAG to $dest"

    if [ -n "$running" ]; then
        say "TildaZ is still running the old version. Quit it (Cmd+Q) and start it again to use $TAG."
        return
    fi
    if [ -n "${TILDAZ_NO_LAUNCH:-}" ]; then
        say "Start TildaZ from Launchpad or Spotlight."
        return
    fi
    open "$dest"
    # TildaZ names the permissions itself, in the words of this macOS version
    # (Accessibility became "Device Control and Data Access" in macOS 27).
    say "Started TildaZ. If a permission is missing, TildaZ shows which one to turn on."
    say "Turn it on so the hotkey (F1 by default) works."
}

cleanup() {
    if [ -n "${MOUNTED:-}" ]; then hdiutil detach -quiet "$MOUNTED" || true; fi
    if [ -n "${STUB_DIR:-}" ]; then
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
            -u "$STUB_DIR/old.app" >/dev/null 2>&1 || true
        rm -rf "$STUB_DIR"
    fi
    rm -rf "$TMP"
}

main() {
    case "${TILDAZ_VERSION:-}" in
        "") TAG=$(latest_tag) ;;
        v*) TAG=$TILDAZ_VERSION ;;
        *) TAG=v$TILDAZ_VERSION ;;
    esac
    case "$TAG" in
        v[0-9]*) ;;
        *) err "could not find the latest TildaZ release (got \"$TAG\")" ;;
    esac

    TMP=$(mktemp -d 2>/dev/null || mktemp -d -t tildaz)
    MOUNTED=
    trap cleanup EXIT
    trap 'exit 1' INT TERM

    case "$(uname -s)" in
        Linux) install_linux ;;
        Darwin) install_macos ;;
        *) err "unsupported OS: $(uname -s). On Windows, run in PowerShell: irm https://tildaz.dev/install.ps1 | iex" ;;
    esac
}

main "$@"
