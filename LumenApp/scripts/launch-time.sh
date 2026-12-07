#!/bin/sh
# Launch budget check (I-APP-RUN-3). Builds the Release app, launches it RUNS times, and fails when the
# median time from process start to the first live frame of the open scene is above BUDGET_MS.
# The first launch after a build is slower (code signature check) and is not counted.
# Usage: ./scripts/launch-time.sh [BUDGET_MS] [RUNS]
set -e
budget=${1:-450}
runs=${2:-5}
# The folder name ends in .noindex, so Spotlight does not list this Release copy of the app. The trap removes the build
# and its Launch Services record, so no extra Lumen.app stays on the Mac after the check.
derived=${LUMEN_LAUNCH_DERIVED:-/tmp/lumen-launch-time.noindex}
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
cleanup() {
    "$lsregister" -u "$derived/Build/Products/Release/Lumen.app" 2>/dev/null || true
    rm -rf "$derived"
}
trap cleanup EXIT
xcodebuild -project Lumen.xcodeproj -scheme Lumen -configuration Release -derivedDataPath "$derived" -quiet build
app="$derived/Build/Products/Release/Lumen.app/Contents/MacOS/Lumen"
# A store of its own, so the check never touches the user's store. The uncounted first launch seeds it (it imports the
# libraries). Every launch below uses it: the app opens it, reads the libraries from it and serves its socket.
rm -rf "$derived/store"
export LUMEN_STORE="$derived/store"
LUMEN_LAUNCH_PROFILE=exit "$app" >/dev/null 2>&1 || true
times=""
i=0
while [ "$i" -lt "$runs" ]; do
    ms=$(LUMEN_LAUNCH_PROFILE=exit "$app" 2>&1 | awk '/^launch .* live frame$/ { print $2; exit }')
    if [ -z "$ms" ]; then echo "launch-time: run $i showed no live frame"; exit 1; fi
    times="$times $ms"
    i=$((i + 1))
done
median=$(printf '%s\n' $times | sort -n | awk '{ v[NR] = $1 } END { print v[int((NR + 1) / 2)] }')
echo "launch-time: live frame after$times ms; median $median ms; budget $budget ms"
awk -v m="$median" -v b="$budget" 'BEGIN { exit (m <= b) ? 0 : 1 }' || { echo "launch-time: FAILED"; exit 1; }
echo "launch-time: OK"
