// Makes the web library's `presetRenderer.ts` forward `toneMapping`, so the reference render can use ACES.
// Usage: swift patch-preset.swift <path to packages/core/src/presetRenderer.ts>
// The patch does nothing when the text is already there. If the source changed and the patch does not apply,
// the script exits with status 1: check the file by hand.
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift patch-preset.swift <presetRenderer.ts>\n".utf8))
    exit(2)
}
let url = URL(fileURLWithPath: arguments[1])
let source = try String(contentsOf: url, encoding: .utf8)
if source.contains("toneMapping: (options as any)") {
    print("presetRenderer.ts already forwards toneMapping")
    exit(0)
}
let old = "forceFullFrameRate: options?.forceFullFrameRate || false\n    })"
let new = "forceFullFrameRate: options?.forceFullFrameRate || false,\n      toneMapping: (options as any)?.toneMapping\n    })"
guard let range = source.range(of: old) else {
    FileHandle.standardError.write(Data("the toneMapping patch does not apply: check presetRenderer.ts by hand\n".utf8))
    exit(1)
}
try source.replacingCharacters(in: range, with: new).write(to: url, atomically: true, encoding: .utf8)
print("patched presetRenderer.ts")
