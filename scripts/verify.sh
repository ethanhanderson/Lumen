#!/bin/sh
# Runs the verifier of each project, engine first (the app and the export package build against it).
# Stops at the first project that fails.
set -e
root=$(cd "$(dirname "$0")/.." && pwd)
for project in LumenEngine LumenExport LumenApp; do
    echo "== $project"
    (cd "$root/$project" && ./scripts/verify.sh)
done
