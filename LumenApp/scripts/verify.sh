#!/bin/sh
# Runs every verifier for this project. Run from the project root. Fails on the first broken check.
set -e
xcodebuild -project Lumen.xcodeproj -scheme Lumen -configuration Debug -quiet build   # compiler checks
swift build --package-path Tools/SceneLibrary                                          # scenelib compiles
swift build --package-path Packages/LumenKit --build-tests                             # package targets and tests compile
Packages/LumenKit/.build/debug/lumen catalog check Packages/LumenKit/Sources/LumenEdit/Resources/components.v1.json  # shipped catalog is valid
swift test --skip-build --package-path Packages/LumenKit --filter LumenComponentsTests.LibraryTests  # Libraries/ loads with no errors, and every scene file is listed (I-APP-LIB-2)
./scripts/check-swift-structure.sh       # module rules, opaque folders, escape hatches (I-APP-STR-*, I-APP-DB-1)
swiftlint lint --quiet --strict --baseline .swiftlint-baseline.json  # erosion: McCabe above 10 in new code
stubs=$(grep -rn --include='*.swift' 'fatalError("not implemented")' Lumen LumenUITests Packages/LumenKit/Sources Tools/SceneLibrary/Sources | wc -l | tr -d ' ')
echo "verify: OK; stubs left: $stubs"
