#!/bin/sh
# Look guard (I-APP-DB-3, C-PERF): every library scene, read from a fresh store and written with the canonical
# encoder, must render the same pixels as the baseline in scripts/baseline/ (recorded 2026-11-30 from the
# library files, before the store existed). It imports into a temporary store; it never touches a user store.
# One scene is left out: `examples/effects/illusion-envelope` gives one pixel that differs by 0.0005 on some runs
# with unchanged code (LumenEngine CAVEATS C-PERF; cause not found), so its hash is not stable.
# Usage: ./scripts/pixel-check.sh   (needs ../LumenEngine; takes about 1 minute)
set -e
root=$(cd "$(dirname "$0")/.." && pwd)
engine="$root/../LumenEngine"
work=$(mktemp -d /tmp/lpx.XXXXXX)
trap 'rm -rf "$work"' EXIT
swift build -c release --package-path "$root/Packages/LumenKit" --product lumen >/dev/null
swift build -c release --package-path "$engine" --product lumenctl >/dev/null
lumen="$root/Packages/LumenKit/.build/release/lumen"
fail=0
for dir in "$root"/Libraries/*/*/; do
    [ -f "$dir/library.json" ] || continue
    lib=$(basename "$dir")
    mkdir -p "$work/out/$lib"
    LUMEN_STORE="$work/store" LUMEN_SEED_LIBRARIES="$root/Libraries" "$lumen" library.import --path "$dir" >/dev/null
    LUMEN_STORE="$work/store" "$lumen" library.export --id "$lib" --path "$work/out/$lib" --canonical true >/dev/null
    ln -s "${dir}assets" "$work/out/$lib/assets"
    "$engine/.build/release/lumenctl" bench "$work/out/$lib" --frames 1 2>/dev/null | jq -c 'select(.id != null and .id != "examples/effects/illusion-envelope") | {id, hashes}' | sort > "$work/$lib.now"
    jq -c 'select(.id != null and .id != "examples/effects/illusion-envelope")' "$root/scripts/baseline/pixel-hashes.$lib.jsonl" | sort > "$work/$lib.base"
    if ! cmp -s "$work/$lib.now" "$work/$lib.base"; then
        echo "pixel-check: $lib differs from the baseline:"
        diff "$work/$lib.base" "$work/$lib.now" | head -20
        fail=1
    else
        echo "pixel-check: $lib equal ($(wc -l < "$work/$lib.now" | tr -d ' ') scenes)"
    fi
done
[ "$fail" -eq 0 ] && echo "pixel-check: OK" || { echo "pixel-check: FAILED"; exit 1; }
