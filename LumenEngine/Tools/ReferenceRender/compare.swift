import Foundation
import ImageIO
import CoreGraphics
// Usage: compare <ref.png> <metal.png>  → max/mean channel delta, and sample pixels.
func load(_ path: String) -> (Int, Int, [UInt8]) {
    let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)!
    let img = CGImageSourceCreateImageAtIndex(src, 0, nil)!
    // Raw bytes as stored (no color conversion): copy the data provider.
    let data = img.dataProvider!.data! as Data
    let bpr = img.bytesPerRow
    var out = [UInt8](repeating: 0, count: img.width * img.height * 4)
    let alphaFirst = [CGImageAlphaInfo.first, .premultipliedFirst, .noneSkipFirst].contains(img.alphaInfo)
    let bpp = img.bitsPerPixel / 8
    for y in 0..<img.height { for x in 0..<img.width {
        let o = y * bpr + x * bpp
        for c in 0..<4 {
            var v: UInt8 = 255
            if bpp == 4 { v = data[o + (alphaFirst ? (c + 1) % 4 : c)] } else if c < 3 { v = data[o + c] }
            out[(y * img.width + x) * 4 + c] = v
        }
    }}
    return (img.width, img.height, out)
}
let p3 = CommandLine.arguments.contains("--p3")
let a = load(CommandLine.arguments[1])
var b = load(CommandLine.arguments[2])
if p3 {
    // Re-encode the Metal sRGB-primaries bytes as Display P3 bytes (linear 3x3, sRGB transfer).
    func lin(_ c: Double) -> Double { let v = c / 255; return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    func enc(_ c: Double) -> UInt8 { let v = min(max(c, 0), 1); let e = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055; return UInt8((e * 255).rounded()) }
    let m = [[0.8224621, 0.177538, 0.0], [0.0331941, 0.9668058, 0.0], [0.0170827, 0.0723974, 0.9105199]]
    for i in stride(from: 0, to: b.2.count, by: 4) {
        let rgb = (0..<3).map { lin(Double(b.2[i + $0])) }
        for c in 0..<3 { b.2[i + c] = enc(m[c][0] * rgb[0] + m[c][1] * rgb[1] + m[c][2] * rgb[2]) }
    }
}
guard a.0 == b.0, a.1 == b.1 else { print("size mismatch \(a.0)x\(a.1) vs \(b.0)x\(b.1)"); exit(1) }
var maxD = 0, sum = 0, over8 = 0
for i in 0..<a.2.count { let d = abs(Int(a.2[i]) - Int(b.2[i])); maxD = max(maxD, d); sum += d; if d > 8 { over8 += 1 } }
print(String(format: "max %d mean %.3f  channels>8: %d / %d", maxD, Double(sum)/Double(a.2.count), over8, a.2.count))
for (x, y) in [(0,0),(128,128),(64,128),(128,64),(200,200),(128,10),(40,128)] {
    let i = (y * a.0 + x) * 4
    print("(\(x),\(y)) ref \(Array(a.2[i..<i+4]))  metal \(Array(b.2[i..<i+4]))")
}
// Worst pixels and the box of pixels with any channel delta > 8.
var worst: [(Int, Int, Int)] = []
var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
for y in 0..<a.1 { for x in 0..<a.0 {
    let i = (y * a.0 + x) * 4
    let d = (0..<4).map { abs(Int(a.2[i + $0]) - Int(b.2[i + $0])) }.max()!
    if d > 8 { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) }
    worst.append((d, x, y))
}}
worst.sort { $0.0 > $1.0 }
print("box>8: x \(minX)...\(maxX) y \(minY)...\(maxY)")
for w in worst.prefix(6) { let i = (w.2 * a.0 + w.1) * 4; print("  d\(w.0) (\(w.1),\(w.2)) ref \(Array(a.2[i..<i+4])) metal \(Array(b.2[i..<i+4]))") }
