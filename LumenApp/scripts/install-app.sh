#!/bin/sh
# Installs the Release app as the one copy that Spotlight lists: ~/Applications/Lumen.app (I-APP-RUN-4).
# Run it after each change to the app, the engine or the bundled libraries (CLAUDE.md, installed copy).
# The old copy is deleted, not merged, so no file of an older build stays in the bundle. Every other Launch Services
# record of org.ncbf.Lumen is removed, so Spotlight, `open` and the Dock start this copy. A running Lumen is quit first
# and opened again at the end.
# Usage: ./scripts/install-app.sh
set -e
bundle_id=org.ncbf.Lumen
dest=${LUMEN_INSTALL_DIR:-$HOME/Applications}/Lumen.app
# The folder name ends in .noindex, so Spotlight does not list the build itself. The trap removes it.
derived=${LUMEN_INSTALL_DERIVED:-/tmp/lumen-install.noindex}
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
built="$derived/Build/Products/Release/Lumen.app"
cleanup() {
    "$lsregister" -u "$built" 2>/dev/null || true
    rm -rf "$derived"
}
trap cleanup EXIT

xcodebuild -project Lumen.xcodeproj -scheme Lumen -configuration Release -derivedDataPath "$derived" -quiet build
id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$built/Contents/Info.plist")
if [ "$id" != "$bundle_id" ]; then echo "install-app: the build has bundle identifier $id, not $bundle_id"; exit 1; fi

# Quit a running Lumen the normal way, so it saves its store, before its bundle is replaced.
was_running=0
if pgrep -xq Lumen; then
    was_running=1
    osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
    i=0
    while pgrep -xq Lumen; do
        i=$((i + 1))
        if [ "$i" -gt 30 ]; then echo "install-app: Lumen did not quit in 30 s; quit it and run again"; exit 1; fi
        sleep 1
    done
fi

mkdir -p "$(dirname "$dest")"
"$lsregister" -u "$dest" 2>/dev/null || true
rm -rf "$dest"
ditto "$built" "$dest"
codesign --verify --deep --strict "$dest"

# Remove every other record of the bundle identifier (old installs, Xcode and test builds), then register the copy.
"$lsregister" -dump 2>/dev/null | awk -v id="$bundle_id" '
    /^path:/ { sub(/^path: +/, ""); sub(/ \(0x[0-9a-f]+\)$/, ""); path = $0 }
    /^identifier:/ && $2 == id { print path }' | sort -u | while IFS= read -r other; do
    [ "$other" = "$dest" ] || "$lsregister" -u "$other" 2>/dev/null || true
done
"$lsregister" -f "$dest"
mdimport "$dest" 2>/dev/null || true

others=$("$lsregister" -dump 2>/dev/null | awk -v id="$bundle_id" '
    /^path:/ { sub(/^path: +/, ""); sub(/ \(0x[0-9a-f]+\)$/, ""); path = $0 }
    /^identifier:/ && $2 == id { print path }' | sort -u | grep -vxF "$dest" || true)
if [ -n "$others" ]; then echo "install-app: other records of $bundle_id remain:"; echo "$others"; exit 1; fi

if [ "$was_running" = 1 ]; then open "$dest"; fi
echo "install-app: installed $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$dest/Contents/Info.plist") at $dest"
