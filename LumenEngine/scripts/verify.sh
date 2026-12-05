#!/bin/sh
# Runs every verifier for this package. Run from the package root. Fails on the first broken check.
set -e
swift build --build-tests                       # warnings are errors (Package.swift)
./scripts/check-swift-structure.sh              # dependency rule and escape hatches (I-ENG-1..3, escape hatches)
swiftlint lint --quiet --strict --baseline .swiftlint-baseline.json  # erosion: McCabe above 10 in new code
swift package diagnose-api-breaking-changes "${API_BASE:-a95dac2}" --products LumenEngine  # frozen public API (REPO_MAP data flow)
stubs=$(grep -rn --include='*.swift' 'fatalError("not implemented")' Sources | wc -l | tr -d ' ')
echo "verify: OK; stubs left: $stubs"
