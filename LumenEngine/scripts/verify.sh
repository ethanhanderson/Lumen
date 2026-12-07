#!/bin/sh
# Runs every verifier for this package. Run from the package root. Fails on the first broken check.
set -e
swift build --build-tests                       # warnings are errors (Package.swift)
./scripts/check-swift-structure.sh              # dependency rule and escape hatches (I-ENG-1..3, escape hatches)
swiftlint lint --quiet --strict --baseline .swiftlint-baseline.json  # erosion: McCabe above 10 in new code
./scripts/api-check.sh                          # public API against api/LumenEngine.json
stubs=$(grep -rn --include='*.swift' 'fatalError("not implemented")' Sources | wc -l | tr -d ' ')
echo "verify: OK; stubs left: $stubs"
