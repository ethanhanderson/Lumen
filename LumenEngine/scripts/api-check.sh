#!/bin/sh
# Public API check for the LumenEngine module. The app, LumenExport and scenelib build against this API, so a change
# that removes or changes a public declaration must be a reviewed change to api/LumenEngine.json.
# Usage: ./scripts/api-check.sh            compare the built module with the baseline; fail on a breaking change
#        ./scripts/api-check.sh --update   write the baseline from the built module (commit it with the API change)
# Run from the package root, after `swift build`.
set -e
baseline=api/LumenEngine.json
bin=$(swift build --show-bin-path)
target="$(uname -m)-apple-macosx27.0"   # the deployment target in Package.swift
sdk=$(xcrun --show-sdk-path --sdk macosx)
work=$(mktemp -d "${TMPDIR:-/tmp}/lumen-api.XXXXXX")
trap 'rm -rf "$work"' EXIT
digest() { xcrun swift-api-digester -module LumenEngine -I "$bin" -sdk "$sdk" -target "$target" "$@"; }
if [ "$1" = "--update" ]; then
    mkdir -p "$(dirname "$baseline")"
    digest -dump-sdk -swift-only -avoid-location -avoid-tool-args -o "$baseline"
    echo "api-check: baseline written to $baseline"
    exit 0
fi
[ -f "$baseline" ] || { echo "api-check: no $baseline; run ./scripts/api-check.sh --update"; exit 1; }
# With -module, -diagnose-sdk loads the built module and compares it with the baseline.
digest -diagnose-sdk -baseline-path "$baseline" -o "$work/report.txt"
[ -s "$work/report.txt" ] || { echo "api-check: swift-api-digester wrote no report"; exit 1; }
# The report lists section headers ("/* Removed Decls */"); each other non-empty line is one breaking change.
breaks=$(grep -vE '^\s*$|^/\*.*\*/$' "$work/report.txt" || true)
if [ -n "$breaks" ]; then
    echo "api-check: breaking changes to the LumenEngine public API:"
    echo "$breaks"
    echo "api-check: if the change is intended, run ./scripts/api-check.sh --update and commit api/LumenEngine.json"
    exit 1
fi
echo "api-check: OK"
