#!/bin/bash
# Renders a picture with the web `shaders` library (the visual reference of the engine), renders the same scene with
# the Metal engine, and prints the difference. Everything goes into a temporary folder that the script deletes.
#
# Usage: Tools/ReferenceRender/reference.sh <mode> --metal <scene.lumen.json> [--metal-args "<args>"] [--keep <dir>] \
#            -- <web arguments>
#   mode         shader: render.mjs (one component; web arguments such as --shader Glass --time 1 --size 256)
#                scene:  render-scene.mjs (a whole scene; web arguments such as --scene <file> --width 1920
#                        --height 1080 --frames 6 --tone aces)
#   --metal      the scene file that lumenexport renders for the comparison
#   --metal-args more `lumenexport still` arguments, such as "--width 640 --height 360" (match the web size)
#   --keep       copy ref.png and metal.png into this folder before the temporary folder goes
#   TAG=v4.0.5   use this tag of the library (default: the newest v* tag)
# Needs git, pnpm, npm, bun, node, the Xcode toolchain and Google Chrome. Run from the LumenEngine folder.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
engine=$(cd "$here/../.." && pwd)
usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

mode=${1:-}; shift || true
case "$mode" in shader) script=render.mjs ;; scene) script=render-scene.mjs ;; *) usage ;; esac
start=$(pwd)
metal="" metal_args="" keep=""
while [ $# -gt 0 ]; do
    case "$1" in
        --metal) metal=$2; shift 2 ;;
        --metal-args) metal_args=$2; shift 2 ;;
        --keep) keep=$2; shift 2 ;;
        --) shift; break ;;
        *) usage ;;
    esac
done
[ -n "$metal" ] && [ $# -gt 0 ] || usage
metal=$(cd "$(dirname "$metal")" && pwd)/$(basename "$metal")

W=$(mktemp -d "${TMPDIR:-/tmp}/shader-ref.XXXXXX")
trap 'rm -rf "$W"' EXIT
repo=https://github.com/shader-effects-inc/shaders.git
tag=${TAG:-$(git ls-remote --tags --refs "$repo" 'v*' | sed 's#.*refs/tags/##' | sort -V | tail -1)}
echo "reference: shaders $tag"
git clone --quiet --depth 1 --branch "$tag" "$repo" "$W/lib"
(cd "$W/lib" && pnpm install --silent --config.engine-strict=false)
# Makes presetRenderer.ts forward toneMapping (render-scene.mjs --tone). Exits 1 when the patch does not apply.
swift "$here/patch-preset.swift" "$W/lib/packages/core/src/presetRenderer.ts"
(cd "$W/lib/packages/core" && pnpm run --silent build)

cd "$W"
npm init -y >/dev/null && npm i --silent puppeteer-core >/dev/null
cp "$here/render.mjs" "$here/render-scene.mjs" "$W/"
sed "s#LIB#$W/lib#g" "$here/entry.js" > entry.js
bun build entry.js --target browser --outfile bundle.js >/dev/null
# Relative web arguments are relative to the folder the script was started in.
(cd "$start" && node "$W/$script" "$@" --out "$W/ref.png")

# compare.swift reads 8-bit bytes, and the web canvas is Display P3 (render-scene.mjs).
swift run --quiet -c release --package-path "$engine/../LumenExport" lumenexport still --scene "$metal" --format png8 --color displayP3 $metal_args --out "$W/metal.png"
swiftc -O "$here/compare.swift" -o "$W/compare"
"$W/compare" "$W/ref.png" "$W/metal.png"
if [ -n "$keep" ]; then mkdir -p "$keep" && cp "$W/ref.png" "$W/metal.png" "$keep/"; fi
