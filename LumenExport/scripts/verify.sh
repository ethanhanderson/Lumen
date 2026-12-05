#!/bin/sh
# Runs every verifier for this package. Run from the package root. Fails on the first broken check.
set -e
swift build --build-tests                       # warnings are errors (Package.swift)
./scripts/check-swift-structure.sh              # dependency rule and escape hatches (I8)
swiftlint lint --quiet --strict --baseline .swiftlint-baseline.json  # erosion: McCabe above 10 in new code
stubs=$(grep -rn --include='*.swift' 'fatalError("not implemented")' Sources | wc -l | tr -d ' ')
echo "verify: OK; stubs left: $stubs"
