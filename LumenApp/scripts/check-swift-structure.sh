#!/bin/sh
# Fails when a structural rule in INVARIANTS.md is broken. Run from the project root.
fail=0
K=Packages/LumenKit/Sources
# The scene model is plain Foundation code. See I-APP-STR-1.
bad=$(grep -rhoE '^(@preconcurrency )?import [A-Za-z_.]+' $K/LumenComponents | awk '{print $NF}' | sort -u | grep -vxE 'Foundation')
if [ -n "$bad" ]; then echo "LumenComponents imports a module other than Foundation: $bad"; fail=1; fi
# Library and category code lives only in LumenComponents. See I-APP-STR-2.
if grep -rlnE --include='*.swift' '(struct|enum|class) (LibraryManifest|CategoryManifest|LibraryLoader)\b' Lumen Tools/SceneLibrary/Sources $K/LumenEdit $K/LumenStore $K/LumenControl $K/lumen; then
  echo "Library model type declared outside LumenComponents"; fail=1
fi
# Metal pipelines are built only by the engine; the app draws through ShaderRenderer. See I-APP-STR-3.
if grep -rnE --include='*.swift' 'makeComputePipelineState|makeRenderPipelineState|makeLibrary\(' Lumen $K | grep -vE '^Lumen/(MetalCanvasView|StubRenderer|PageCanvasView|FrameRenderPool|FrameCache)\.swift:'; then
  echo "Metal pipeline or library created outside the allowed app files"; fail=1
fi
# Shaders are built at build time; no Metal source compiles at runtime. See I-APP-STR-3.
if grep -rnE --include='*.swift' 'makeLibrary\(source' Lumen $K Tools/SceneLibrary/Sources; then
  echo "Runtime shader compile"; fail=1
fi
# Only LumenStore imports SwiftData. See I-APP-DB-1.
if grep -rnE --include='*.swift' '^(@preconcurrency |internal |public )?import SwiftData\b' Lumen $K Tools/SceneLibrary/Sources | grep -v "^$K/LumenStore/"; then
  echo "SwiftData imported outside LumenStore"; fail=1
fi
# The control surface does not reach the database, the GPU, the engine or the MCP SDK. See I-APP-DB-1.
if grep -rnE --include='*.swift' '^(@preconcurrency |internal |public )?import (SwiftData|Metal|LumenEngine|MCP)\b' $K/LumenControl; then
  echo "LumenControl imports SwiftData, Metal, LumenEngine or MCP"; fail=1
fi
# Tools are Swift, not Python. See I-APP-STR-4.
if find . -name '*.py' -not -path './.build/*' -not -path '*/.build/*' | grep .; then echo "Python file in the project"; fail=1; fi
# Every library folder is listed as an opaque folder in the project file. See I-APP-STR-5.
for lib in $(ls Libraries); do
  if [ -d "Libraries/$lib" ] && ! grep -E '"opaque-folders"' Lumen.xcodeproj/project.xcproj | grep -q "\"$lib\""; then
    echo "Libraries/$lib is not in opaque-folders in Lumen.xcodeproj/project.xcproj"; fail=1
  fi
done
# An escape hatch from data-race checking needs an invariant ID on the same line, or a line in the baseline.
hatches=$(grep -rnE --include='*.swift' '@unchecked Sendable|nonisolated\(unsafe\)|@preconcurrency' Lumen $K Tools/SceneLibrary/Sources | grep -vE '// I[-A-Z0-9]+' | sed -E 's/:[0-9]+:/:/')
new=$(printf '%s\n' "$hatches" | grep -vxFf scripts/escape-hatch-baseline.txt | grep .)
if [ -n "$new" ]; then echo "Concurrency escape hatch without an invariant reference:"; echo "$new"; fail=1; fi
# A UI test drives only the test copy: XCUIApplication.launch() quits a running app of the same bundle identifier, so only
# TestCopy.launch creates an XCUIApplication (from the path that scripts/e2e.sh built), and no test names the user's bundle
# identifier. See I-APP-E2E-1.
if grep -rnE --include='*.swift' 'XCUIApplication\(|"org\.ncbf\.Lumen"' LumenUITests | grep -vE '^LumenUITests/TestCopy\.swift:[0-9]+:.*XCUIApplication\(url:'; then
  echo "LumenUITests starts an app outside TestCopy.launch, or names the user's bundle identifier"; fail=1
fi
exit $fail
