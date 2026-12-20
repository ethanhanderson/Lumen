#!/bin/sh
# End-to-end flows (LumenUITests, I-APP-E2E-1). Builds a test copy of the app with the bundle identifier
# org.ncbf.LumenTest, runs the UI tests against it, and removes the copy and its defaults at the end. The stores live in
# the container of the test runner (TestCopy.storeRoot); the tests delete them.
# The tests move the real pointer and type on the real keyboard: do not use the Mac while they run.
# macOS asks for authentication to enable Automation Mode at each run (`automationmodetool` shows the state).
# Usage: ./scripts/e2e.sh [xcodebuild test options, for example -only-testing:LumenUITests/FlowTests/testLaunch]
set -e
# The folder name ends in .noindex, so Spotlight does not list the test copy (CLAUDE.md, build folders).
derived=${LUMEN_E2E_DERIVED:-/tmp/lumen-e2e.noindex}
test_id=org.ncbf.LumenTest
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
cleanup() {
    pkill -f "$derived/Build/Products/Debug/Lumen.app/Contents/MacOS/Lumen" 2>/dev/null || true
    # The test runner app is registered too, so unregister every app of the build.
    for app in "$derived"/Build/Products/Debug/*.app; do "$lsregister" -u "$app" 2>/dev/null || true; done
    rm -rf "$derived"
    defaults delete "$test_id" 2>/dev/null || true
}
trap cleanup EXIT
defaults delete "$test_id" 2>/dev/null || true
xcodebuild -project Lumen.xcodeproj -scheme LumenE2E -configuration Debug -derivedDataPath "$derived" \
    -destination 'platform=macOS' LUMEN_APP_BUNDLE_ID="$test_id" -quiet build-for-testing
app="$derived/Build/Products/Debug/Lumen.app"
built=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
if [ "$built" != "$test_id" ]; then echo "e2e: the test copy has bundle id $built, not $test_id; stopping"; exit 1; fi
# A test that stops (a covered window, a lost event) fails at its time limit and does not block the run.
# xcodebuild passes TEST_RUNNER_<name> to the test runner as <name>: TestCopy.launch starts exactly this app.
TEST_RUNNER_LUMEN_E2E_APP="$app" xcodebuild -project Lumen.xcodeproj -scheme LumenE2E -configuration Debug \
    -derivedDataPath "$derived" -destination 'platform=macOS' LUMEN_APP_BUNDLE_ID="$test_id" \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 120 -maximum-test-execution-time-allowance 180 \
    test-without-building "$@"
echo "e2e: OK"
