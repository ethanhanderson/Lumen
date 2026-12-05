import CoreGraphics
import Foundation

/// Filled paths from one PDF page (also `.ai` files saved with PDF compatibility).
/// Reads path and fill operators and the CTM. Text, images, and strokes are skipped.
enum PDFPathExtractor {
    static func shape(url: URL, page pageNumber: Int) throws -> VectorShape {
        guard let document = CGPDFDocument(url as CFURL) else {
            throw VectorError.parse("\(url.lastPathComponent) is not a PDF")
        }
        guard let page = document.page(at: pageNumber) else {
            throw VectorError.parse("\(url.lastPathComponent) has no page \(pageNumber)")
        }
        let box = page.getBoxRect(.cropBox)
        let state = ScanState()
        // PDF is y up. Flip into a y-down space whose origin is the crop box top-left.
        state.ctm = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -box.minX, ty: box.maxY)

        guard let table = CGPDFOperatorTableCreate() else {
            throw VectorError.parse("PDF operator table")
        }
        Operators.install(table)
        let stream = CGPDFContentStreamCreateWithPage(page)
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(state).toOpaque())
        let ok = CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFContentStreamRelease(stream)
        CGPDFOperatorTableRelease(table)
        guard ok else { throw VectorError.parse("\(url.lastPathComponent): content stream scan failed") }
        guard let merged = PathUnion.merge(state.filled), !merged.isEmpty else {
            throw VectorError.empty("\(url.lastPathComponent) page \(pageNumber) has no filled paths")
        }
        return VectorShape(path: merged, viewBox: CGRect(origin: .zero, size: box.size), parts: state.filled)
    }
}

private final class ScanState {
    var ctm = CGAffineTransform.identity
    var stack: [CGAffineTransform] = []
    var current = CGMutablePath()
    var filled: [FilledPath] = []

    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(ctm) }

    func fill(evenOdd: Bool) {
        if !current.isEmpty { filled.append(FilledPath(path: current, evenOdd: evenOdd)) }
        current = CGMutablePath()
    }
}

private func pdfState(_ info: UnsafeMutableRawPointer?) -> ScanState {
    Unmanaged<ScanState>.fromOpaque(info!).takeUnretainedValue()
}

private func pdfNumbers(_ scanner: CGPDFScannerRef, _ count: Int) -> [CGFloat]? {
    var values = [CGFloat](repeating: 0, count: count)
    for index in stride(from: count - 1, through: 0, by: -1) {
        var value: CGPDFReal = 0
        guard CGPDFScannerPopNumber(scanner, &value) else { return nil }
        values[index] = value
    }
    return values
}

private enum Operators {
    static func install(_ table: CGPDFOperatorTableRef) {
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            let s = pdfState(info); s.stack.append(s.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            let s = pdfState(info); if let top = s.stack.popLast() { s.ctm = top }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let v = pdfNumbers(scanner, 6) else { return }
            let s = pdfState(info)
            s.ctm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(s.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "m") { scanner, info in
            guard let v = pdfNumbers(scanner, 2) else { return }
            let s = pdfState(info); s.current.move(to: s.point(v[0], v[1]))
        }
        CGPDFOperatorTableSetCallback(table, "l") { scanner, info in
            guard let v = pdfNumbers(scanner, 2) else { return }
            let s = pdfState(info); s.current.addLine(to: s.point(v[0], v[1]))
        }
        CGPDFOperatorTableSetCallback(table, "c") { scanner, info in
            guard let v = pdfNumbers(scanner, 6) else { return }
            let s = pdfState(info)
            s.current.addCurve(to: s.point(v[4], v[5]), control1: s.point(v[0], v[1]), control2: s.point(v[2], v[3]))
        }
        CGPDFOperatorTableSetCallback(table, "v") { scanner, info in
            guard let v = pdfNumbers(scanner, 4) else { return }
            let s = pdfState(info)
            s.current.addCurve(to: s.point(v[2], v[3]), control1: s.current.currentPoint, control2: s.point(v[0], v[1]))
        }
        CGPDFOperatorTableSetCallback(table, "y") { scanner, info in
            guard let v = pdfNumbers(scanner, 4) else { return }
            let s = pdfState(info)
            let end = s.point(v[2], v[3])
            s.current.addCurve(to: end, control1: s.point(v[0], v[1]), control2: end)
        }
        CGPDFOperatorTableSetCallback(table, "h") { _, info in
            let s = pdfState(info); if !s.current.isEmpty { s.current.closeSubpath() }
        }
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let v = pdfNumbers(scanner, 4) else { return }
            let s = pdfState(info)
            s.current.move(to: s.point(v[0], v[1]))
            s.current.addLine(to: s.point(v[0] + v[2], v[1]))
            s.current.addLine(to: s.point(v[0] + v[2], v[1] + v[3]))
            s.current.addLine(to: s.point(v[0], v[1] + v[3]))
            s.current.closeSubpath()
        }
        for op in ["f", "F", "B", "b"] {
            CGPDFOperatorTableSetCallback(table, op) { _, info in pdfState(info).fill(evenOdd: false) }
        }
        for op in ["f*", "B*", "b*"] {
            CGPDFOperatorTableSetCallback(table, op) { _, info in pdfState(info).fill(evenOdd: true) }
        }
        // Stroke-only and no-op painting end the path without a fill.
        for op in ["S", "s", "n"] {
            CGPDFOperatorTableSetCallback(table, op) { _, info in pdfState(info).current = CGMutablePath() }
        }
    }
}
