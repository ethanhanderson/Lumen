#!/bin/sh
# Fails when a structural rule in INVARIANTS.md is broken. Run from the package root.
fail=0
allow() { # target, allowed modules (regex alternation)
  bad=$(grep -rhoE '^(@preconcurrency )?import [A-Za-z_.]+' "Sources/$1" | awk '{print $NF}' | sort -u | grep -vxE "$2")
  if [ -n "$bad" ]; then echo "Sources/$1 imports a module outside its allowlist: $bad"; fail=1; fi
}
# The engine renders with Metal only, so it runs in the app, in tools, and in tests. See I-ENG-1.
allow LumenEngine 'Foundation|Metal|QuartzCore|CoreGraphics|CoreText|ImageIO|simd|Accelerate|CryptoKit|Synchronization'
allow lumenctl 'Foundation|LumenEngine'
# The engine loads only the build-time default.metallib. See I-ENG-2.
if grep -rnE --include='*.swift' 'makeLibrary\(source|makeLibrary\(URL|makeLibrary\(filepath' Sources; then
  echo "Runtime shader compile or library file load"; fail=1
fi
# Tools are Swift, not Python. See I-ENG-3.
if find . -name '*.py' -not -path './.build/*' | grep .; then echo "Python file in the package"; fail=1; fi
# An escape hatch from data-race checking needs an invariant ID on the same line, or a line in the baseline.
hatches=$(grep -rnE --include='*.swift' '@unchecked Sendable|nonisolated\(unsafe\)|@preconcurrency' Sources | grep -vE '// I[-A-Z0-9]+' | sed -E 's/:[0-9]+:/:/')
new=$(printf '%s\n' "$hatches" | grep -vxFf scripts/escape-hatch-baseline.txt | grep .)
if [ -n "$new" ]; then echo "Concurrency escape hatch without an invariant reference:"; echo "$new"; fail=1; fi
exit $fail
