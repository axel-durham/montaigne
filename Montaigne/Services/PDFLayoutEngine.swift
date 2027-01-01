import CoreGraphics
import Foundation
import PDFKit
import UIKit
import Vision

// MARK: - Inline Figure Marker Codec

/// Encodes/decodes inline cropped magazine figures inside `Article.cachedPlainText`
/// without requiring SwiftData schema migrations.
enum PDFInlineFigureMarker {
    private static let prefix = "[[FIGURE|"
    private static let suffix = "]]"

    nonisolated static func encode(url: String, caption: String) -> String {
        let cleanURL = url.replacingOccurrences(of: "|", with: "%7C")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCaption = caption
            .replacingOccurrences(of: "|", with: "—")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "]]", with: "")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(prefix)\(cleanURL)|\(cleanCaption)\(suffix)"
    }

    nonisolated static func parse(_ paragraph: String) -> (url: String, caption: String)? {
        let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix), trimmed.hasSuffix(suffix) else { return nil }
        let inner = String(trimmed.dropFirst(prefix.count).dropLast(suffix.count))
        guard let sep = inner.firstIndex(of: "|") else {
            let u = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            return u.isEmpty ? nil : (u, "")
        }
        let url = String(inner[..<sep]).trimmingCharacters(in: .whitespacesAndNewlines)
        let caption = String(inner[inner.index(after: sep)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return nil }
        return (url, caption)
    }

    nonisolated static func isFigureBlock(_ paragraph: String) -> Bool {
        let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(prefix) && trimmed.hasSuffix(suffix)
    }

    nonisolated static func stripMarkers(from text: String) -> String {
        text.components(separatedBy: "\n\n")
            .filter { !isFigureBlock($0) }
            .joined(separator: "\n\n")
    }
}

// MARK: - Low-Level CGPDF Image & Box Geometry Scanner

/// Scans a `CGPDFPage`'s content stream (and nested Form XObjects) to find exact visible
/// bounding rectangles for all rendered `Image` XObjects (tracking both `re` and polygonal `m`/`l`
/// clip paths) and stroked/filled rectangular boxes.
final class CGPDFPageLayoutScanner {
    struct ImageBox {
        var rect: CGRect
        var name: String
    }

    struct RectBox {
        var rect: CGRect
        var isFilled: Bool
        var isStroked: Bool
    }

    private final class ScanState {
        var ctmStack: [CGAffineTransform] = [.identity]
        var clipStack: [CGRect]
        var resourcesStack: [CGPDFDictionaryRef]
        var pageBounds: CGRect
        var images: [ImageBox] = []
        var boxes: [RectBox] = []
        var pendingPathRects: [CGRect] = []
        var pendingPathPoints: [CGPoint] = []
        var depth: Int = 0
        var operatorTable: CGPDFOperatorTableRef?

        var currentCTM: CGAffineTransform {
            get { ctmStack.last ?? .identity }
            set {
                if ctmStack.isEmpty { ctmStack.append(newValue) }
                else { ctmStack[ctmStack.count - 1] = newValue }
            }
        }

        var currentClip: CGRect {
            get { clipStack.last ?? pageBounds }
            set {
                if clipStack.isEmpty { clipStack.append(newValue) }
                else { clipStack[clipStack.count - 1] = newValue }
            }
        }

        init(page: CGPDFPage) {
            let media = page.getBoxRect(.mediaBox)
            let crop = page.getBoxRect(.cropBox)
            self.pageBounds = (!crop.isEmpty && !crop.isNull) ? crop.intersection(media) : media
            self.clipStack = [self.pageBounds]
            var resList: [CGPDFDictionaryRef] = []
            if let pageDict = page.dictionary {
                var resDict: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(pageDict, "Resources", &resDict), let resDict {
                    resList.append(resDict)
                }
            }
            self.resourcesStack = resList
        }

        func transformRect(_ r: CGRect) -> CGRect {
            r.applying(currentCTM).standardized
        }

        func transformPoint(_ p: CGPoint) -> CGPoint {
            p.applying(currentCTM)
        }

        static func flushPath(_ info: UnsafeMutableRawPointer?, fill: Bool, stroke: Bool) {
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            for r in st.pendingPathRects {
                let clipped = r.intersection(st.currentClip).intersection(st.pageBounds)
                if !clipped.isNull,
                   clipped.width >= 60, clipped.height >= 40,
                   clipped.width < st.pageBounds.width * 0.96,
                   clipped.height < st.pageBounds.height * 0.96 {
                    st.boxes.append(RectBox(rect: clipped, isFilled: fill, isStroked: stroke))
                }
            }
            st.pendingPathRects.removeAll()
            st.pendingPathPoints.removeAll()
        }

        static func applyClip(_ info: UnsafeMutableRawPointer?) {
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            var unionRect = CGRect.null
            for r in st.pendingPathRects {
                unionRect = unionRect.isNull ? r : unionRect.union(r)
            }
            // Also compute bounding box from polygonal m/l/c clip paths (very common in InDesign PDFs!)
            if st.pendingPathPoints.count >= 3 {
                var minX = CGFloat.greatestFiniteMagnitude
                var minY = CGFloat.greatestFiniteMagnitude
                var maxX = -CGFloat.greatestFiniteMagnitude
                var maxY = -CGFloat.greatestFiniteMagnitude
                for pt in st.pendingPathPoints {
                    if pt.x < minX { minX = pt.x }
                    if pt.y < minY { minY = pt.y }
                    if pt.x > maxX { maxX = pt.x }
                    if pt.y > maxY { maxY = pt.y }
                }
                let polyRect = CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
                if polyRect.width >= 4 && polyRect.height >= 4 {
                    unionRect = unionRect.isNull ? polyRect : unionRect.union(polyRect)
                }
            }
            if !unionRect.isNull && !unionRect.isEmpty {
                let next = st.currentClip.intersection(unionRect)
                if !next.isNull && !next.isEmpty {
                    st.currentClip = next
                }
            }
        }
    }

    static func scan(page: CGPDFPage) -> (images: [ImageBox], boxes: [RectBox]) {
        let state = ScanState(page: page)
        guard let table = CGPDFOperatorTableCreate() else { return ([], []) }
        state.operatorTable = table

        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            st.ctmStack.append(st.currentCTM)
            st.clipStack.append(st.currentClip)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            if st.ctmStack.count > 1 { st.ctmStack.removeLast() }
            if st.clipStack.count > 1 { st.clipStack.removeLast() }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            var f: CGPDFReal = 0, e: CGPDFReal = 0, d: CGPDFReal = 0
            var c: CGPDFReal = 0, b: CGPDFReal = 0, a: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &f),
               CGPDFScannerPopNumber(scanner, &e),
               CGPDFScannerPopNumber(scanner, &d),
               CGPDFScannerPopNumber(scanner, &c),
               CGPDFScannerPopNumber(scanner, &b),
               CGPDFScannerPopNumber(scanner, &a) {
                let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
                st.currentCTM = m.concatenating(st.currentCTM)
            }
        }
        CGPDFOperatorTableSetCallback(table, "m") { scanner, info in
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            var y: CGPDFReal = 0, x: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) {
                st.pendingPathPoints.append(st.transformPoint(CGPoint(x: x, y: y)))
            }
        }
        CGPDFOperatorTableSetCallback(table, "l") { scanner, info in
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            var y: CGPDFReal = 0, x: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) {
                st.pendingPathPoints.append(st.transformPoint(CGPoint(x: x, y: y)))
            }
        }
        CGPDFOperatorTableSetCallback(table, "c") { scanner, info in
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            var y3: CGPDFReal = 0, x3: CGPDFReal = 0
            var y2: CGPDFReal = 0, x2: CGPDFReal = 0
            var y1: CGPDFReal = 0, x1: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &y3), CGPDFScannerPopNumber(scanner, &x3),
               CGPDFScannerPopNumber(scanner, &y2), CGPDFScannerPopNumber(scanner, &x2),
               CGPDFScannerPopNumber(scanner, &y1), CGPDFScannerPopNumber(scanner, &x1) {
                st.pendingPathPoints.append(st.transformPoint(CGPoint(x: x3, y: y3)))
            }
        }
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            var h: CGPDFReal = 0, w: CGPDFReal = 0, y: CGPDFReal = 0, x: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &h),
               CGPDFScannerPopNumber(scanner, &w),
               CGPDFScannerPopNumber(scanner, &y),
               CGPDFScannerPopNumber(scanner, &x) {
                let r = st.transformRect(CGRect(x: x, y: y, width: w, height: h))
                st.pendingPathRects.append(r)
            }
        }
        CGPDFOperatorTableSetCallback(table, "W") { _, info in ScanState.applyClip(info) }
        CGPDFOperatorTableSetCallback(table, "W*") { _, info in ScanState.applyClip(info) }
        CGPDFOperatorTableSetCallback(table, "S") { _, info in ScanState.flushPath(info, fill: false, stroke: true) }
        CGPDFOperatorTableSetCallback(table, "s") { _, info in ScanState.flushPath(info, fill: false, stroke: true) }
        CGPDFOperatorTableSetCallback(table, "f") { _, info in ScanState.flushPath(info, fill: true, stroke: false) }
        CGPDFOperatorTableSetCallback(table, "F") { _, info in ScanState.flushPath(info, fill: true, stroke: false) }
        CGPDFOperatorTableSetCallback(table, "f*") { _, info in ScanState.flushPath(info, fill: true, stroke: false) }
        CGPDFOperatorTableSetCallback(table, "B") { _, info in ScanState.flushPath(info, fill: true, stroke: true) }
        CGPDFOperatorTableSetCallback(table, "B*") { _, info in ScanState.flushPath(info, fill: true, stroke: true) }
        CGPDFOperatorTableSetCallback(table, "b") { _, info in ScanState.flushPath(info, fill: true, stroke: true) }
        CGPDFOperatorTableSetCallback(table, "n") { _, info in
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            st.pendingPathRects.removeAll()
            st.pendingPathPoints.removeAll()
        }

        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let info else { return }
            let st = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            var namePtr: UnsafePointer<Int8>?
            guard CGPDFScannerPopName(scanner, &namePtr), let namePtr else { return }
            let name = String(cString: namePtr)

            guard let resDict = st.resourcesStack.last else { return }
            var xobjDict: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(resDict, "XObject", &xobjDict), let xobjDict else { return }
            var stream: CGPDFStreamRef?
            guard CGPDFDictionaryGetStream(xobjDict, namePtr, &stream), let stream,
                  let sDict = CGPDFStreamGetDictionary(stream) else { return }
            var subtypePtr: UnsafePointer<Int8>?
            guard CGPDFDictionaryGetName(sDict, "Subtype", &subtypePtr), let subtypePtr else { return }
            let subtype = String(cString: subtypePtr)

            if subtype == "Image" {
                let rawRect = st.transformRect(CGRect(x: 0, y: 0, width: 1, height: 1))
                let visible = rawRect.intersection(st.currentClip).intersection(st.pageBounds)
                if !visible.isNull && visible.width >= 55 && visible.height >= 45 {
                    st.images.append(ImageBox(rect: visible, name: name))
                }
            } else if subtype == "Form", st.depth < 3, let opTable = st.operatorTable {
                st.depth += 1
                st.ctmStack.append(st.currentCTM)
                st.clipStack.append(st.currentClip)

                var matArr: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(sDict, "Matrix", &matArr), let matArr, CGPDFArrayGetCount(matArr) == 6 {
                    var vals: [CGPDFReal] = [1, 0, 0, 1, 0, 0]
                    var ok = true
                    for i in 0..<6 {
                        if !CGPDFArrayGetNumber(matArr, i, &vals[i]) { ok = false }
                    }
                    if ok {
                        let fm = CGAffineTransform(a: vals[0], b: vals[1], c: vals[2], d: vals[3], tx: vals[4], ty: vals[5])
                        st.currentCTM = fm.concatenating(st.currentCTM)
                    }
                }

                var bboxArr: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(sDict, "BBox", &bboxArr), let bboxArr, CGPDFArrayGetCount(bboxArr) == 4 {
                    var vals: [CGPDFReal] = [0, 0, 0, 0]
                    var ok = true
                    for i in 0..<4 {
                        if !CGPDFArrayGetNumber(bboxArr, i, &vals[i]) { ok = false }
                    }
                    if ok {
                        let local = CGRect(x: vals[0], y: vals[1], width: vals[2] - vals[0], height: vals[3] - vals[1])
                        let world = st.transformRect(local)
                        let nextClip = st.currentClip.intersection(world)
                        if !nextClip.isNull && !nextClip.isEmpty {
                            st.currentClip = nextClip
                        }
                    }
                }

                var formRes: CGPDFDictionaryRef?
                var pushedRes = false
                if CGPDFDictionaryGetDictionary(sDict, "Resources", &formRes), let formRes {
                    st.resourcesStack.append(formRes)
                    pushedRes = true
                }

                let parentCS = CGPDFScannerGetContentStream(scanner)
                let formCS = CGPDFContentStreamCreateWithStream(stream, formRes ?? resDict, parentCS)
                let subScanner = CGPDFScannerCreate(formCS, opTable, info)
                CGPDFScannerScan(subScanner)
                CGPDFScannerRelease(subScanner)
                CGPDFContentStreamRelease(formCS)

                if pushedRes { st.resourcesStack.removeLast() }
                if st.ctmStack.count > 1 { st.ctmStack.removeLast() }
                if st.clipStack.count > 1 { st.clipStack.removeLast() }
                st.depth -= 1
            }
        }

        let contentStream = CGPDFContentStreamCreateWithPage(page)
        let info = Unmanaged.passUnretained(state).toOpaque()
        let scanner = CGPDFScannerCreate(contentStream, table, info)
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFContentStreamRelease(contentStream)
        CGPDFOperatorTableRelease(table)

        let mergedImages = mergeOverlappingImages(state.images, pageBounds: state.pageBounds)
        return (mergedImages, state.boxes)
    }

    private static func mergeOverlappingImages(_ raw: [ImageBox], pageBounds: CGRect) -> [ImageBox] {
        let pageArea = max(1, pageBounds.width * pageBounds.height)
        let filtered = raw.filter { box in
            let r = box.rect
            let areaRatio = (r.width * r.height) / pageArea
            return r.width >= 70 && r.height >= 60 && areaRatio >= 0.018 && areaRatio <= 0.995
        }
        guard !filtered.isEmpty else { return [] }

        var merged: [ImageBox] = []
        for item in filtered {
            var current = item
            var didMerge = true
            while didMerge {
                didMerge = false
                for idx in merged.indices {
                    let expanded = merged[idx].rect.insetBy(dx: -6, dy: -6)
                    if expanded.intersects(current.rect) {
                        let candidate = merged[idx].rect.union(current.rect)
                        if (candidate.width * candidate.height) / pageArea <= 0.995 {
                            current.rect = candidate
                            merged.remove(at: idx)
                            didMerge = true
                            break
                        }
                    }
                }
            }
            merged.append(current)
        }

        return merged.sorted { a, b in
            if abs(a.rect.maxY - b.rect.maxY) > 24 { return a.rect.maxY > b.rect.maxY }
            return a.rect.minX < b.rect.minX
        }
    }
}

// MARK: - Editorial Figure Cropper, Spread Stitcher, Caption Matcher & Vector Drop-Cap OCR

enum PDFLayoutEngine {
    struct LineDescriptor {
        var index: Int
        var text: String
        var bounds: CGRect
        var fontSize: CGFloat
        var fontName: String
        var isBold: Bool
        var isItalic: Bool
    }

    struct FigureCandidate {
        var pageIndex: Int
        var page: PDFPage
        var pageBounds: CGRect
        var rect: CGRect
        var caption: String
        var anchorY: CGFloat
    }

    struct PageScanResult {
        var candidates: [FigureCandidate]
        var consumedLineIndices: Set<Int>
    }

    struct ExtractedFigure {
        var pageIndex: Int
        var rect: CGRect
        var imageURLString: String
        var caption: String
        var anchorY: CGFloat
    }

    // MARK: - Offline Vision OCR for Vector/Graphic Drop Caps ("F" in "Father’s Day")

    /// Renders the small box immediately to the left of a decapitated opening line (where magazines
    /// draw decorative vector drop caps that lack a PDF text glyph) and identifies the exact capital letter
    /// using Vision OCR with a fast 32x32 normalized glyph-template fallback over dictionary-valid candidates.
    static func recognizeVectorDropCap(
        on page: PDFPage,
        leftOf lineBounds: CGRect,
        pageBounds: CGRect,
        stopAboveY: CGFloat? = nil,
        candidateLetters: [Character] = []
    ) -> Character? {
        let boxMinX = max(pageBounds.minX, lineBounds.minX - 150)
        let boxMaxX = lineBounds.minX - 1
        let boxWidth = boxMaxX - boxMinX
        guard boxWidth >= 14 else { return nil }

        // Magazine drop caps can span 3 to 14 lines (up to ~160pt tall, like The Atlantic's giant green 'F').
        // Stop cleanly above the first full-width line below the drop cap so body text never enters the crop!
        let defaultMinY = max(pageBounds.minY, lineBounds.minY - 165)
        let boxMinY = max(defaultMinY, (stopAboveY ?? defaultMinY) + 2.0)
        let boxMaxY = min(pageBounds.maxY, lineBounds.maxY + 20)
        guard boxMaxY > boxMinY + 14 else { return nil }
        let cropRect = CGRect(x: boxMinX, y: boxMinY, width: boxWidth, height: boxMaxY - boxMinY)

        let scale: CGFloat = 2.0
        let pxSize = CGSize(width: (cropRect.width * scale).rounded(), height: (cropRect.height * scale).rounded())
        guard pxSize.width >= 20, pxSize.height >= 20 else { return nil }

        // PDFPage.draw(with: .mediaBox) already shifts by -mediaBox.origin internally!
        let mediaOrigin = page.bounds(for: .mediaBox).origin
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let img = UIGraphicsImageRenderer(size: pxSize, format: format).image { ctx in
            let cg = ctx.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: pxSize))
            cg.translateBy(x: 0, y: pxSize.height)
            cg.scaleBy(x: scale, y: -scale)
            cg.translateBy(x: -(cropRect.origin.x - mediaOrigin.x), y: -(cropRect.origin.y - mediaOrigin.y))
            page.draw(with: .mediaBox, to: cg)
        }
        guard !isUniformOrBlankImage(img), let cgImg = img.cgImage else { return nil }

        // 1. Try Vision OCR first
        var detectedLetter: Character?
        let request = VNRecognizeTextRequest { req, _ in
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            for obs in observations {
                if let top = obs.topCandidates(1).first?.string {
                    let letters = top.trimmingCharacters(in: .whitespacesAndNewlines).filter(\.isLetter)
                    if letters.count == 1, let ch = letters.first {
                        let upper = Character(String(ch).uppercased())
                        if candidateLetters.isEmpty || candidateLetters.contains(upper) {
                            detectedLetter = upper
                            return
                        }
                    }
                }
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
        try? handler.perform([request])
        if let detectedLetter { return detectedLetter }

        // 2. Deterministic offline 32x32 tight-bbox glyph template match (handles isolated giant serif/italic
        //    vector drop caps that Vision's line-text detector ignores, e.g. The Atlantic's 140pt italic 'F')!
        let pool: [Character] = candidateLetters.isEmpty
            ? Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
            : candidateLetters
        guard let targetVec = extractNormalizedGlyphVector(from: cgImg) else { return nil }

        let fontStyles: [UIFont] = [
            UIFont(name: "Georgia-Italic", size: 64) ?? UIFont.italicSystemFont(ofSize: 64),
            UIFont(name: "Georgia", size: 64) ?? UIFont.systemFont(ofSize: 64),
            UIFont(name: "Georgia-Bold", size: 64) ?? UIFont.boldSystemFont(ofSize: 64),
            UIFont(name: "TimesNewRomanPS-ItalicMT", size: 64) ?? UIFont.italicSystemFont(ofSize: 64),
            UIFont.systemFont(ofSize: 64, weight: .bold)
        ]

        var bestChar: Character?
        var bestScore: Float = 0.42
        for ch in pool {
            var charBest: Float = -1
            for font in fontStyles {
                if let tmplVec = renderTemplateGlyphVector(letter: ch, font: font) {
                    let sim = cosineSimilarity(targetVec, tmplVec)
                    if sim > charBest { charBest = sim }
                }
            }
            if charBest > bestScore {
                bestScore = charBest
                bestChar = ch
            }
        }
        return bestChar
    }

    private static func extractNormalizedGlyphVector(from cgImage: CGImage) -> [Float]? {
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 8, h >= 8 else { return nil }
        var gray = [UInt8](repeating: 255, count: w * h)
        guard let ctx = CGContext(
            data: &gray,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Find tight bounding box of dark ink pixels (< 210)
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                if gray[row + x] < 210 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        let bw = maxX - minX + 1
        let bh = maxY - minY + 1
        guard bw >= 6, bh >= 10 else { return nil }

        // Resample tight ink bbox to 32x32 float darkness vector
        let dim = 32
        var vec = [Float](repeating: 0, count: dim * dim)
        for ty in 0..<dim {
            let sy = min(h - 1, minY + Int((Float(ty) + 0.5) * Float(bh) / Float(dim)))
            let sRow = sy * w
            for tx in 0..<dim {
                let sx = min(w - 1, minX + Int((Float(tx) + 0.5) * Float(bw) / Float(dim)))
                let darkness = Float(255 - Int(gray[sRow + sx])) / 255.0
                vec[ty * dim + tx] = darkness > 0.15 ? darkness : 0
            }
        }
        return vec
    }

    private static func renderTemplateGlyphVector(letter: Character, font: UIFont) -> [Float]? {
        let size = CGSize(width: 96, height: 96)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.black
            ]
            (String(letter) as NSString).draw(at: CGPoint(x: 16, y: 10), withAttributes: attrs)
        }
        guard let cg = img.cgImage else { return nil }
        return extractNormalizedGlyphVector(from: cg)
    }

    private static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }
        let denom = sqrt(normA) * sqrt(normB)
        return denom > 0.0001 ? (dot / denom) : 0
    }

    // MARK: - Step 1: Scan Page Candidates + Trimmed Rects + Multi-Line Captions

    /// Scans a single PDF page for editorial figures, trims any edge overlap with adjacent body text columns,
    /// matches full multi-line captions (growing downward past the initial band), and returns candidates
    /// ready for cross-page spread stitching & cropping.
    static func scanPageFigureCandidates(
        from page: PDFPage,
        pageIndex: Int,
        lines: [LineDescriptor],
        bodyFontSize: CGFloat,
        dominantBodyFontFamily: String,
        pageBounds: CGRect
    ) -> PageScanResult {
        guard let cgPage = page.pageRef else {
            return PageScanResult(candidates: [], consumedLineIndices: [])
        }

        let (imageBoxes, _) = CGPDFPageLayoutScanner.scan(page: cgPage)
        guard !imageBoxes.isEmpty else {
            return PageScanResult(candidates: [], consumedLineIndices: [])
        }

        let bodyLines = lines.filter { abs($0.fontSize - bodyFontSize) <= 1.2 && $0.text.count >= 14 }
        var consumed: Set<Int> = []
        var candidates: [FigureCandidate] = []

        for box in imageBoxes {
            // Trim any edge slice where the raw unclipped PDF image bled into an adjacent body text column!
            let r = trimTextColumnOverlap(from: box.rect, bodyLines: bodyLines)
            guard r.width >= 68 && r.height >= 58 else { continue }
            let imgArea = max(1, r.width * r.height)

            // Skip background photos that sit underneath dense multi-column body prose
            var overlappingBodyArea: CGFloat = 0
            var overlappingBodyLineCount = 0
            for bl in bodyLines {
                let inter = r.intersection(bl.bounds)
                if !inter.isNull && !inter.isEmpty {
                    overlappingBodyArea += inter.width * inter.height
                    overlappingBodyLineCount += 1
                }
            }
            if overlappingBodyLineCount >= 6 || (overlappingBodyArea / imgArea) > 0.14 {
                continue
            }

            // Skip images sitting inside ad clusters
            let nearbyLines = lines.filter { r.insetBy(dx: -36, dy: -64).intersects($0.bounds) }
            let nearbyJoined = nearbyLines.map(\.text).joined(separator: " ")
            if looksLikeAdCluster(nearbyJoined) && overlappingBodyLineCount == 0 {
                continue
            }

            // Match multi-line caption cluster directly beneath, above, or beside this image
            let captionLines = matchCaptionLines(
                for: r,
                in: lines,
                excluding: consumed,
                bodyFontSize: bodyFontSize,
                dominantBodyFontFamily: dominantBodyFontFamily
            )
            for cl in captionLines {
                consumed.insert(cl.index)
            }

            let captionText = joinCaptionLines(captionLines.map(\.text))
            candidates.append(
                FigureCandidate(
                    pageIndex: pageIndex,
                    page: page,
                    pageBounds: pageBounds,
                    rect: r,
                    caption: captionText,
                    anchorY: r.midY
                )
            )
        }

        return PageScanResult(candidates: candidates, consumedLineIndices: consumed)
    }

    /// Trims any narrow edge overlap where an image XObject's raw bounds bleed into an adjacent column of body text
    /// (prevents cropped figures from showing a sliced vertical strip of adjacent body text!).
    private static func trimTextColumnOverlap(from rawRect: CGRect, bodyLines: [LineDescriptor]) -> CGRect {
        var r = rawRect
        let rightZoneMinX = r.minX + r.width * 0.58
        let leftZoneMaxX = r.minX + r.width * 0.42

        var trimMaxX = r.maxX
        var trimMinX = r.minX

        for bl in bodyLines {
            let inter = r.intersection(bl.bounds)
            guard !inter.isNull && !inter.isEmpty else { continue }
            // Body line starts in the right side of the image rect and extends out to the right
            if bl.bounds.minX >= rightZoneMinX && bl.bounds.maxX >= r.maxX - 18 {
                trimMaxX = min(trimMaxX, bl.bounds.minX - 4.0)
            }
            // Body line ends in the left side of the image rect and extends out to the left
            if bl.bounds.maxX <= leftZoneMaxX && bl.bounds.minX <= r.minX + 18 {
                trimMinX = max(trimMinX, bl.bounds.maxX + 4.0)
            }
        }

        if trimMaxX > trimMinX + 60 {
            r = CGRect(x: trimMinX, y: r.minY, width: trimMaxX - trimMinX, height: r.height)
        }
        return r
    }

    // MARK: - Step 2: Stitch Facing Two-Page Spread Images & Save Cropped JPEGs

    /// Renders all figure candidates across an article's pages, automatically detecting and stitching
    /// panoramic images that span across two facing pages (`p` right-edge + `p + 1` left-edge at matching Y)
    /// into a single seamless wide JPEG!
    static func materializeFiguresWithSpreadStitching(
        from candidates: [FigureCandidate],
        magazineSlug: String
    ) -> [ExtractedFigure] {
        guard !candidates.isEmpty else { return [] }

        var consumedIndices: Set<Int> = []
        var extracted: [ExtractedFigure] = []
        var figCounterByPage: [Int: Int] = [:]

        for i in candidates.indices {
            if consumedIndices.contains(i) { continue }
            let left = candidates[i]

            // Check if `left` touches the right spine edge of page `p` and a candidate `right` on page `p + 1`
            // touches the left spine edge with matching vertical span (`minY` and `maxY` within 22pt).
            let touchesRightSpine = left.rect.maxX >= left.pageBounds.maxX - 20.0
            if touchesRightSpine,
               let matchIdx = candidates.indices.first(where: { j in
                   guard j != i, !consumedIndices.contains(j) else { return false }
                   let right = candidates[j]
                   guard right.pageIndex == left.pageIndex + 1 else { return false }
                   let touchesLeftSpine = right.rect.minX <= right.pageBounds.minX + 20.0
                   let yAligned = abs(left.rect.minY - right.rect.minY) <= 22.0
                       && abs(left.rect.maxY - right.rect.maxY) <= 22.0
                   return touchesLeftSpine && yAligned
               }) {
                let right = candidates[matchIdx]
                consumedIndices.insert(i)
                consumedIndices.insert(matchIdx)

                let figIdx = figCounterByPage[left.pageIndex, default: 0]
                figCounterByPage[left.pageIndex] = figIdx + 1

                if let stitchedURL = stitchAndSaveSpreadFigure(
                    leftPage: left.page,
                    leftRect: left.rect,
                    rightPage: right.page,
                    rightRect: right.rect,
                    magazineSlug: magazineSlug,
                    pageIndex: left.pageIndex,
                    figureIndex: figIdx
                ) {
                    let combinedCaption = [left.caption, right.caption]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    extracted.append(
                        ExtractedFigure(
                            pageIndex: left.pageIndex,
                            rect: left.rect,
                            imageURLString: stitchedURL.absoluteString,
                            caption: combinedCaption,
                            anchorY: left.anchorY
                        )
                    )
                }
                continue
            }

            // Standard single-page cropped figure
            consumedIndices.insert(i)
            let figIdx = figCounterByPage[left.pageIndex, default: 0]
            figCounterByPage[left.pageIndex] = figIdx + 1
            if let fileURL = cropAndSaveFigure(
                from: left.page,
                cropRect: left.rect,
                magazineSlug: magazineSlug,
                pageIndex: left.pageIndex,
                figureIndex: figIdx
            ) {
                extracted.append(
                    ExtractedFigure(
                        pageIndex: left.pageIndex,
                        rect: left.rect,
                        imageURLString: fileURL.absoluteString,
                        caption: left.caption,
                        anchorY: left.anchorY
                    )
                )
            }
        }

        return extracted
    }

    /// Detects standalone caption/credit lines even when the artwork is vector-drawn or on the opposite page.
    static func looksLikeStandaloneCaptionOrCredit(_ text: String, fontSize: CGFloat, bodyFontSize: CGFloat, isItalic: Bool, fontFamily: String, bodyFontFamily: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 320 else { return false }
        let lower = trimmed.lowercased()

        let explicitPrefixes = [
            "opposite page:", "above:", "below:", "left:", "right:", "top:", "bottom:",
            "from top:", "from left:", "clockwise", "counterclockwise",
            "photograph by ", "photographs by ", "photo by ", "photo illustration by ",
            "illustration by ", "illustrations by ", "artwork by ", "painting by ",
            "portrait of ", "courtesy of ", "getty images", "associated press"
        ]
        if explicitPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return true
        }

        if fontSize < bodyFontSize * 0.96 || isItalic || (!fontFamily.isEmpty && fontFamily != bodyFontFamily) {
            if trimmed.range(of: #"(?:,\s*(?:circa|ca?\.?)\s*\d{4}|,\s*\d{4}(?:[–-]\d{2,4})?|\(detail\)|\bgetty images\b|\balamy\b|\bshutterstock\b|\bphotograph by\b|\billustration by\b)"#, options: [.regularExpression, .caseInsensitive]) != nil,
               trimmed.count <= 220 {
                return true
            }
        }

        let hasLetters = trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
        if hasLetters && fontSize < bodyFontSize * 0.82 && trimmed.count <= 180 {
            if trimmed == trimmed.uppercased() && (
                lower.contains("photo") || lower.contains("getty") || lower.contains("portrait")
                || lower.contains("courtesy") || lower.contains("alamy") || lower.contains("chromolithograph")
                || lower.contains("clockwise") || lower.contains("illustration") || lower.contains("archive")
            ) {
                return true
            }
        }

        return false
    }

    private static func matchCaptionLines(
        for imageRect: CGRect,
        in lines: [LineDescriptor],
        excluding consumed: Set<Int>,
        bodyFontSize: CGFloat,
        dominantBodyFontFamily: String
    ) -> [LineDescriptor] {
        // Generous initial seed band (up to 96pt below image to handle wide magazine margins like The Atlantic)
        let belowSeedBand = CGRect(
            x: imageRect.minX - 24,
            y: imageRect.minY - 96,
            width: imageRect.width + 48,
            height: 102
        )
        let aboveSeedBand = CGRect(
            x: imageRect.minX - 20,
            y: imageRect.maxY - 6,
            width: imageRect.width + 40,
            height: 48
        )
        let sideBandLeft = CGRect(
            x: imageRect.minX - 150,
            y: imageRect.minY - 12,
            width: 152,
            height: min(140, imageRect.height)
        )
        let sideBandRight = CGRect(
            x: imageRect.maxX - 2,
            y: imageRect.minY - 12,
            width: 152,
            height: min(140, imageRect.height)
        )

        func isCaptionStyle(_ l: LineDescriptor) -> Bool {
            if l.fontSize >= bodyFontSize * 1.18 { return false }
            let trimmed = l.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let upper = trimmed.uppercased()
            if upper.hasPrefix("BY ") && trimmed.count <= 48 { return false }
            // Skip print-production placeholder tokens ("TK 2024")
            if upper.range(of: #"^TK\s*\d{4}$"#, options: .regularExpression) != nil { return false }
            let sectionKickers: Set<String> = [
                "BOOK REVIEW", "BOOKS", "ESSAY", "DISPATCHES", "ARTICLES", "FICTION",
                "POLITICS", "PROFILE", "COMMENT", "LETTERS", "CRITICS", "CULTURE",
                "BOOKS, ARTS & MANNERS", "THE CRITICS", "OPENING ARGUMENT", "IDEAS"
            ]
            if sectionKickers.contains(upper) { return false }

            let fam = normalizedFontFamily(l.fontName)
            let diffFamily = !fam.isEmpty && !dominantBodyFontFamily.isEmpty && fam != dominantBodyFontFamily
            let smallerFont = l.fontSize <= bodyFontSize - 0.55
            let isAllCapsShort = trimmed == upper && trimmed.count >= 4 && trimmed.count <= 140
            let hasExplicitCue = looksLikeStandaloneCaptionOrCredit(
                trimmed,
                fontSize: l.fontSize,
                bodyFontSize: bodyFontSize,
                isItalic: l.isItalic,
                fontFamily: fam,
                bodyFontFamily: dominantBodyFontFamily
            )
            return smallerFont || l.isItalic || diffFamily || isAllCapsShort || hasExplicitCue
        }

        // All caption-styled lines on the page (sorted top-to-bottom) so once we find a seed line in a band,
        // we can grow the multi-line caption cluster downward past the seed band's bottom edge!
        let allStyled = lines.filter { l in
            !consumed.contains(l.index)
                && isCaptionStyle(l)
                && !l.text.trimmingCharacters(in: .whitespacesAndNewlines).allSatisfy(\.isNumber)
        }.sorted { a, b in
            if abs(a.bounds.maxY - b.bounds.maxY) > 3.0 { return a.bounds.maxY > b.bounds.maxY }
            return a.bounds.minX < b.bounds.minX
        }

        for band in [belowSeedBand, aboveSeedBand, sideBandLeft, sideBandRight] {
            let seeds = allStyled.filter { band.intersects($0.bounds) }
            guard let seed = seeds.first else { continue }

            let seedFamily = normalizedFontFamily(seed.fontName)
            var cluster: [LineDescriptor] = [seed]
            var prev = seed

            // Grow downward through ALL matching same-column, same-style caption lines (no cutoff at band.minY!)
            for cand in allStyled where cand.index != seed.index && cand.bounds.maxY < prev.bounds.maxY + 2.0 {
                let vGap = prev.bounds.minY - cand.bounds.maxY
                guard vGap >= -2.0 && vGap <= max(11.0, prev.bounds.height * 1.15) else { continue }
                let sameStyle = abs(cand.fontSize - seed.fontSize) <= 1.0
                    && normalizedFontFamily(cand.fontName) == seedFamily
                let sameXCol = abs(cand.bounds.minX - seed.bounds.minX) <= 20.0
                    && cand.bounds.maxX <= max(imageRect.maxX + 24.0, seed.bounds.maxX + 40.0)
                if sameStyle && sameXCol {
                    cluster.append(cand)
                    prev = cand
                    if cluster.count >= 10 { break }
                }
            }

            let joined = cluster.map(\.text).joined(separator: " ")
            if !cluster.isEmpty && joined.count <= 520 {
                return cluster
            }
        }
        return []
    }

    private static func joinCaptionLines(_ parts: [String]) -> String {
        parts.reduce("") { acc, raw in
            let r = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !r.isEmpty else { return acc }
            if acc.isEmpty { return r }
            if acc.hasSuffix("-") || acc.hasSuffix("\u{2011}") {
                return String(acc.dropLast()) + r
            }
            return acc + " " + r
        }
    }

    static func normalizedFontFamily(_ fontName: String) -> String {
        let base = fontName.split(separator: "-").first.map(String.init) ?? fontName
        return base.lowercased()
            .replacingOccurrences(of: "regular", with: "")
            .replacingOccurrences(of: "italic", with: "")
            .replacingOccurrences(of: "bold", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func looksLikeAdCluster(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.range(of: #"\b97[89][-\d]{10,14}\b"#, options: .regularExpression) != nil { return true }
        if lower.contains("classifieds") || lower.contains("to place an ad") { return true }
        if lower.range(of: #"\b\d{3}[-.]\d{3}[-.]\d{4}\b"#, options: .regularExpression) != nil
            && (lower.contains(".com") || lower.contains(".org") || lower.contains(".edu")) {
            return true
        }
        return false
    }

    private static func cropAndSaveFigure(
        from page: PDFPage,
        cropRect: CGRect,
        magazineSlug: String,
        pageIndex: Int,
        figureIndex: Int
    ) -> URL? {
        guard cropRect.width >= 68, cropRect.height >= 58 else { return nil }
        let targetScale: CGFloat = min(2.0, 1100.0 / max(1.0, cropRect.width))
        let pixelSize = CGSize(
            width: max(60, (cropRect.width * targetScale).rounded()),
            height: max(50, (cropRect.height * targetScale).rounded())
        )

        let mediaOrigin = page.bounds(for: .mediaBox).origin
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: pixelSize, format: format)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: pixelSize))

            cg.translateBy(x: 0, y: pixelSize.height)
            cg.scaleBy(x: targetScale, y: -targetScale)
            cg.translateBy(x: -(cropRect.origin.x - mediaOrigin.x), y: -(cropRect.origin.y - mediaOrigin.y))
            page.draw(with: .mediaBox, to: cg)
        }

        if isUniformOrBlankImage(image) { return nil }
        return saveFigureJPEG(image, magazineSlug: magazineSlug, pageIndex: pageIndex, figureIndex: figureIndex, suffix: "")
    }

    /// Stitches two facing-page spread halves (`leftRect` on `leftPage` + `rightRect` on `rightPage`)
    /// side-by-side into one seamless panoramic JPEG!
    private static func stitchAndSaveSpreadFigure(
        leftPage: PDFPage,
        leftRect: CGRect,
        rightPage: PDFPage,
        rightRect: CGRect,
        magazineSlug: String,
        pageIndex: Int,
        figureIndex: Int
    ) -> URL? {
        let totalW = leftRect.width + rightRect.width
        let sharedH = max(leftRect.height, rightRect.height)
        guard totalW >= 120, sharedH >= 60 else { return nil }

        let targetScale: CGFloat = min(2.0, 1300.0 / max(1.0, totalW))
        let leftPxW = (leftRect.width * targetScale).rounded()
        let rightPxW = (rightRect.width * targetScale).rounded()
        let pxH = (sharedH * targetScale).rounded()
        let canvasSize = CGSize(width: leftPxW + rightPxW, height: pxH)

        let leftMediaOrigin = leftPage.bounds(for: .mediaBox).origin
        let rightMediaOrigin = rightPage.bounds(for: .mediaBox).origin

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        let stitched = UIGraphicsImageRenderer(size: canvasSize, format: format).image { ctx in
            let cg = ctx.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: canvasSize))

            // Draw left page half (accounting for non-zero PDF mediaBox.origin!)
            cg.saveGState()
            cg.clip(to: CGRect(x: 0, y: 0, width: leftPxW, height: pxH))
            cg.translateBy(x: 0, y: pxH)
            cg.scaleBy(x: targetScale, y: -targetScale)
            cg.translateBy(x: -(leftRect.origin.x - leftMediaOrigin.x), y: -(leftRect.origin.y - leftMediaOrigin.y))
            leftPage.draw(with: .mediaBox, to: cg)
            cg.restoreGState()

            // Draw right page half seamlessly adjacent to left half
            cg.saveGState()
            cg.clip(to: CGRect(x: leftPxW, y: 0, width: rightPxW, height: pxH))
            cg.translateBy(x: leftPxW, y: pxH)
            cg.scaleBy(x: targetScale, y: -targetScale)
            cg.translateBy(x: -(rightRect.origin.x - rightMediaOrigin.x), y: -(rightRect.origin.y - rightMediaOrigin.y))
            rightPage.draw(with: .mediaBox, to: cg)
            cg.restoreGState()
        }

        if isUniformOrBlankImage(stitched) { return nil }
        return saveFigureJPEG(stitched, magazineSlug: magazineSlug, pageIndex: pageIndex, figureIndex: figureIndex, suffix: "-spread")
    }

    private static func saveFigureJPEG(
        _ image: UIImage,
        magazineSlug: String,
        pageIndex: Int,
        figureIndex: Int,
        suffix: String
    ) -> URL? {
        guard let jpegData = image.jpegData(compressionQuality: 0.84),
              jpegData.count >= 4000,
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let figuresDir = docs.appendingPathComponent("FlipsterFigures", isDirectory: true)
        try? FileManager.default.createDirectory(at: figuresDir, withIntermediateDirectories: true)

        let safeSlug = magazineSlug.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
        let fileURL = figuresDir.appendingPathComponent("\(safeSlug)-p\(pageIndex)-\(figureIndex)\(suffix).jpg")
        do {
            try jpegData.write(to: fileURL)
            return fileURL
        } catch {
            return nil
        }
    }

    private static func isUniformOrBlankImage(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let sampleW = 16
        let sampleH = 16
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var minLum = 255
        var maxLum = 0
        var nearWhiteCount = 0
        let total = sampleW * sampleH
        for i in 0..<total {
            let r = Int(pixels[i * 4])
            let g = Int(pixels[i * 4 + 1])
            let b = Int(pixels[i * 4 + 2])
            let lum = (r * 299 + g * 587 + b * 114) / 1000
            if lum < minLum { minLum = lum }
            if lum > maxLum { maxLum = lum }
            if lum > 246 { nearWhiteCount += 1 }
        }
        if nearWhiteCount >= Int(Double(total) * 0.94) { return true }
        if (maxLum - minLum) < 16 { return true }
        return false
    }
}
