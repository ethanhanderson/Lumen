#!/bin/sh
# Fails when a structural rule in INVARIANTS.md is broken. Run from the package root.
fail=0
# An escape hatch from data-race checking needs an invariant ID on the same line. See I8.
if grep -rnE --include='*.swift' '@unchecked Sendable|nonisolated\(unsafe\)|@preconcurrency' Sources | grep -vE '// I[0-9]+'; then
  echo "Concurrency escape hatch without an invariant reference"; fail=1
fi
exit $fail
