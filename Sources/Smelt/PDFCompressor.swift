import Foundation
import PDFKit
import Quartz
import Accelerate
import ImageIO
import UniformTypeIdentifiers

/// DPI stops offered by the Compression slider.
enum CompressionDPI {
    static let stops: [Double] = [72, 96, 120, 150, 200, 250, 300]

    /// Adaptive: roughly half the PDF's image density, kept between 120 and 200 DPI.
    static func adaptive(forImageDPI dpi: Double) -> Double {
        switch dpi {
        case 400...: 200
        case 270..<400: 150
        default: 120
        }
    }
}

// MARK: - Image analysis

/// An image drawn on a page, with the size it's shown at.
struct PlacedImage {
    let pixels: CGSize
    /// Shown size in points (1/72 inch).
    let shown: CGSize
    /// The image object, so placements of the same image can be matched up.
    var stream: CGPDFStreamRef? = nil

    /// Pixels per inch at the size it's shown.
    var dpi: Double {
        guard shown.width > 0, shown.height > 0 else { return 0 }
        return max(pixels.width / (shown.width / 72), pixels.height / (shown.height / 72))
    }
}

/// Finds the images a page draws, by following its content stream's transforms into nested forms.
enum PDFImageScanner {
    private final class State {
        var stack: [CGAffineTransform] = [.identity]
        var xObjects: [CGPDFDictionaryRef?]
        var resources: [CGPDFDictionaryRef]
        var contents: [CGPDFContentStreamRef] = []
        var images: [PlacedImage] = []
        var depth = 0
        var table: CGPDFOperatorTableRef?
        init(xObjects: CGPDFDictionaryRef?, resources: CGPDFDictionaryRef) {
            self.xObjects = [xObjects]
            self.resources = [resources]
        }
    }

    private static func xObjects(in resources: CGPDFDictionaryRef?) -> CGPDFDictionaryRef? {
        guard let resources else { return nil }
        var xObjects: CGPDFDictionaryRef?
        CGPDFDictionaryGetDictionary(resources, "XObject", &xObjects)
        return xObjects
    }

    static func images(on page: CGPDFPage) -> [PlacedImage] {
        guard let pageDict = page.dictionary else { return [] }
        var resources: CGPDFDictionaryRef?
        CGPDFDictionaryGetDictionary(pageDict, "Resources", &resources)
        guard let resources, let pageXObjects = xObjects(in: resources) else { return [] }

        let state = State(xObjects: pageXObjects, resources: resources)
        let table = CGPDFOperatorTableCreate()!
        state.table = table
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            s.stack.append(s.stack.last!)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            if s.stack.count > 1 { s.stack.removeLast() }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            var v = [CGPDFReal](repeating: 0, count: 6)
            for i in (0..<6).reversed() { guard CGPDFScannerPopNumber(scanner, &v[i]) else { return } }
            let m = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
            s.stack[s.stack.count - 1] = m.concatenating(s.stack.last!)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            var name: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &name), let name, let xObjects = s.xObjects.last ?? nil else { return }
            var stream: CGPDFStreamRef?
            guard CGPDFDictionaryGetStream(xObjects, name, &stream), let stream,
                  let dict = CGPDFStreamGetDictionary(stream) else { return }
            var subtype: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype else { return }
            switch String(cString: subtype) {
            case "Image":
                var w: CGPDFInteger = 0, h: CGPDFInteger = 0
                CGPDFDictionaryGetInteger(dict, "Width", &w)
                CGPDFDictionaryGetInteger(dict, "Height", &h)
                // An image fills the unit square; the current transform gives its size on the page.
                let t = s.stack.last!
                let shown = CGSize(width: hypot(t.a, t.b), height: hypot(t.c, t.d))
                s.images.append(PlacedImage(pixels: CGSize(width: Double(w), height: Double(h)), shown: shown, stream: stream))
            case "Form":
                guard s.depth < 8, let table = s.table, let parent = s.contents.last else { return }
                var matrix = CGAffineTransform.identity
                var array: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(dict, "Matrix", &array), let array, CGPDFArrayGetCount(array) == 6 {
                    var v = [CGPDFReal](repeating: 0, count: 6)
                    for i in 0..<6 { CGPDFArrayGetNumber(array, i, &v[i]) }
                    matrix = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
                }
                var formResources: CGPDFDictionaryRef?
                CGPDFDictionaryGetDictionary(dict, "Resources", &formResources)
                let scope = formResources ?? s.resources.last!
                s.stack.append(matrix.concatenating(s.stack.last!))
                s.xObjects.append(formResources.map { PDFImageScanner.xObjects(in: $0) } ?? s.xObjects.last ?? nil)
                s.resources.append(scope)
                s.depth += 1
                let content = CGPDFContentStreamCreateWithStream(stream, scope, parent)
                s.contents.append(content)
                let scanner = CGPDFScannerCreate(content, table, info)
                CGPDFScannerScan(scanner)
                CGPDFScannerRelease(scanner)
                s.contents.removeLast()
                CGPDFContentStreamRelease(content)
                s.depth -= 1
                s.resources.removeLast()
                s.xObjects.removeLast()
                s.stack.removeLast()
            default:
                break
            }
        }

        let content = CGPDFContentStreamCreateWithPage(page)
        state.contents.append(content)
        let info = Unmanaged.passUnretained(state).toOpaque()
        let scanner = CGPDFScannerCreate(content, table, info)
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFContentStreamRelease(content)
        CGPDFOperatorTableRelease(table)
        return state.images
    }

    /// The lowest density each image is shown at across the document (the size that needs the most pixels).
    static func lowestDPIByImage(in document: CGPDFDocument) -> [UInt: Double] {
        var result: [UInt: Double] = [:]
        for n in 1...max(1, document.numberOfPages) {
            guard let page = document.page(at: n) else { continue }
            for image in images(on: page) where image.dpi > 0 {
                guard let stream = image.stream else { continue }
                let key = PDFIdentity.of(stream)
                result[key] = min(result[key] ?? .infinity, image.dpi)
            }
        }
        return result
    }

    /// Typical image density of a document, weighted by how much of the page each image covers.
    static func typicalDPI(of document: CGPDFDocument) -> Double? {
        var samples: [(dpi: Double, weight: Double)] = []
        for n in 1...max(1, document.numberOfPages) {
            guard let page = document.page(at: n) else { continue }
            for image in images(on: page) where image.dpi > 0 {
                samples.append((image.dpi, image.shown.width * image.shown.height))
            }
        }
        guard !samples.isEmpty else { return nil }
        // Weighted median.
        let sorted = samples.sorted { $0.dpi < $1.dpi }
        let half = sorted.reduce(0) { $0 + $1.weight } / 2
        var running = 0.0
        for sample in sorted {
            running += sample.weight
            if running >= half { return sample.dpi }
        }
        return sorted.last?.dpi
    }

    /// A scanned page: one image covering most of it. Returns that image's density.
    static func scanDPI(of page: CGPDFPage) -> Double? {
        let box = page.getBoxRect(.cropBox)
        let area = box.width * box.height
        guard area > 0 else { return nil }
        return images(on: page)
            .filter { $0.shown.width * $0.shown.height >= area * 0.85 }
            .map(\.dpi)
            .max()
    }
}

// MARK: - Mixed Raster Content

/// Rebuilds a scanned page as a sharp 1-bit text layer over a low-resolution background.
enum MRCPage {
    /// Returns a one-page PDF, or nil if the page can't be processed.
    static func make(from page: PDFPage, scanDPI: Double, targetDPI: Double) -> Data? {
        let bounds = page.bounds(for: .cropBox)
        let rotated = page.rotation % 180 == 0 ? bounds.size : CGSize(width: bounds.height, height: bounds.width)
        // The text layer keeps the scan's sharpness (up to 300 DPI); the background drops to half the target.
        let maskDPI = min(max(scanDPI, targetDPI), 300)
        let backgroundDPI = max(60, targetDPI / 2)

        guard let color = render(page, size: rotated, dpi: maskDPI), looksLikeDocument(color) else { return nil }
        let w = color.width, h = color.height

        // Grey copy and its local average: text is ink clearly darker than its surroundings.
        var gray = [UInt8](repeating: 0, count: w * h)
        var local = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let p = i * 4
            gray[i] = UInt8((Int(color.pixels[p]) * 54 + Int(color.pixels[p + 1]) * 183 + Int(color.pixels[p + 2]) * 19) >> 8)
        }
        let kernel = UInt32(max(15, Int(maskDPI / 6)) | 1)
        gray.withUnsafeMutableBytes { g in
            local.withUnsafeMutableBytes { l in
                var src = vImage_Buffer(data: g.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                var dst = vImage_Buffer(data: l.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                vImageBoxConvolve_Planar8(&src, &dst, nil, 0, 0, kernel, kernel, 0, vImage_Flags(kvImageEdgeExtend))
            }
        }
        var isText = [Bool](repeating: false, count: w * h)
        var textCount = 0
        // Ink colour comes from the solid cores of the letters, not their lighter anti-aliased edges.
        var ink: (r: Int, g: Int, b: Int, n: Int) = (0, 0, 0, 0)
        for i in 0..<(w * h) where Int(gray[i]) < 170 && Int(gray[i]) + 40 < Int(local[i]) {
            isText[i] = true
            textCount += 1
            if gray[i] < 100 {
                let p = i * 4
                ink.r += Int(color.pixels[p]); ink.g += Int(color.pixels[p + 1]); ink.b += Int(color.pixels[p + 2]); ink.n += 1
            }
        }
        guard textCount > 0 else { return nil } // no text found: leave the page to normal compression
        if ink.n == 0 { ink = (40, 40, 40, 1) }

        // Background: text replaced by the paper around it, then scaled down. For dark ink on light paper,
        // the lightest colour nearby is the paper, so a local maximum (then smoothed) estimates it without
        // the letters themselves.
        var background = color.pixels
        var paper = color.pixels
        var smoothPaper = color.pixels
        let reachPaper = vImagePixelCount(max(9, Int(maskDPI / 12)) | 1)
        background.withUnsafeMutableBytes { s in
            paper.withUnsafeMutableBytes { d in
                var src = vImage_Buffer(data: s.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                var dst = vImage_Buffer(data: d.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                vImageMax_ARGB8888(&src, &dst, nil, 0, 0, reachPaper, reachPaper, vImage_Flags(kvImageEdgeExtend))
            }
        }
        paper.withUnsafeMutableBytes { s in
            smoothPaper.withUnsafeMutableBytes { d in
                var src = vImage_Buffer(data: s.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                var dst = vImage_Buffer(data: d.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                vImageBoxConvolve_ARGB8888(&src, &dst, nil, 0, 0, UInt32(reachPaper), UInt32(reachPaper), nil, vImage_Flags(kvImageEdgeExtend))
            }
        }
        // Clean a little more than the text itself: the letters' soft edges, grown by a couple of
        // pixels. Otherwise they stay in the background and show as a grey halo once it's scaled down.
        var edges = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) where isText[i] || Int(gray[i]) + 12 < Int(local[i]) { edges[i] = 255 }
        var grown = edges
        let reach = vImagePixelCount(max(3, Int(maskDPI / 100) * 2 + 1))
        edges.withUnsafeMutableBytes { e in
            grown.withUnsafeMutableBytes { g in
                var src = vImage_Buffer(data: e.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                var dst = vImage_Buffer(data: g.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                vImageMax_Planar8(&src, &dst, nil, 0, 0, reach, reach, vImage_Flags(kvImageEdgeExtend))
            }
        }
        for i in 0..<(w * h) where grown[i] != 0 {
            let p = i * 4
            background[p] = smoothPaper[p]; background[p + 1] = smoothPaper[p + 1]; background[p + 2] = smoothPaper[p + 2]
        }
        let scale = backgroundDPI / maskDPI
        guard let backgroundImage = rgbImage(background, width: w, height: h),
              let smallBackground = resized(backgroundImage, scale: scale),
              let jpegBackground = jpegBacked(smallBackground, quality: 60) else { return nil }

        // 1-bit stencil: 0 paints the ink colour, 1 leaves the background.
        let rowBytes = (w + 7) / 8
        var bits = [UInt8](repeating: 0xFF, count: rowBytes * h)
        for y in 0..<h {
            for x in 0..<w where isText[y * w + x] {
                bits[y * rowBytes + x / 8] &= ~(0x80 >> UInt8(x % 8))
            }
        }
        guard let provider = CGDataProvider(data: Data(bits) as CFData),
              let stencil = CGImage(maskWidth: w, height: h, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: rowBytes,
                                    provider: provider, decode: nil, shouldInterpolate: false) else { return nil }

        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: rotated)
        guard let consumer = CGDataConsumer(data: data),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        ctx.beginPDFPage(nil)
        ctx.interpolationQuality = .high
        ctx.draw(jpegBackground, in: box)
        ctx.setFillColor(CGColor(srgbRed: CGFloat(ink.r / ink.n) / 255, green: CGFloat(ink.g / ink.n) / 255,
                                 blue: CGFloat(ink.b / ink.n) / 255, alpha: 1))
        ctx.draw(stencil, in: box)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    /// MRC only suits document scans: mostly light paper and little strong colour. Screenshots, charts and
    /// photos are left to normal compression, which keeps them intact.
    private static func looksLikeDocument(_ image: Bitmap) -> Bool {
        let count = image.width * image.height
        guard count > 0 else { return false }
        var light = 0, colourful = 0
        // Sample every 4th pixel in each direction; plenty for a page-wide verdict.
        var sampled = 0
        for y in stride(from: 0, to: image.height, by: 4) {
            for x in stride(from: 0, to: image.width, by: 4) {
                let p = (y * image.width + x) * 4
                let r = Int(image.pixels[p]), g = Int(image.pixels[p + 1]), b = Int(image.pixels[p + 2])
                if (r * 54 + g * 183 + b * 19) >> 8 >= 170 { light += 1 }
                if max(r, g, b) - min(r, g, b) > 60 { colourful += 1 }
                sampled += 1
            }
        }
        return Double(light) / Double(sampled) >= 0.6 && Double(colourful) / Double(sampled) <= 0.1
    }

    private struct Bitmap {
        let width: Int
        let height: Int
        /// RGBX, 8 bits each.
        var pixels: [UInt8]
    }

    /// Draws the page upright (rotation applied) on white at `dpi`.
    private static func render(_ page: PDFPage, size: CGSize, dpi: Double) -> Bitmap? {
        let w = Int((size.width / 72 * dpi).rounded()), h = Int((size.height / 72 * dpi).rounded())
        guard w > 0, h > 0, w * h < 120_000_000 else { return nil }
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.scaleBy(x: CGFloat(w) / size.width, y: CGFloat(h) / size.height)
            page.draw(with: .cropBox, to: ctx)
            return true
        }
        return ok ? Bitmap(width: w, height: h, pixels: pixels) : nil
    }

    private static func rgbImage(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The image re-created from JPEG data, so the PDF context embeds those JPEG bytes as they are.
    private static func jpegBacked(_ image: CGImage, quality: Int) -> CGImage? {
        guard let data = JPEGEncoder.encode(image, quality: quality),
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func resized(_ image: CGImage, scale: Double) -> CGImage? {
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}

// MARK: - Job

/// Compresses PDFs: a lossless rewrite plus downscaling of images above the target DPI. Runs off the main thread.
struct PDFCompressionJob: Sendable {
    struct Item: Sendable {
        let source: URL
        let destination: URL
    }

    enum Outcome: Sendable {
        case compressed(before: Int64, after: Int64)
        /// The result wasn't smaller, so nothing was written.
        case alreadyCompact
        case failed
    }

    let items: [Item]
    /// Fixed target DPI; nil picks one per PDF (Adaptive).
    let dpi: Double?
    let mrc: Bool
    /// JPEG quality (1–100) for re-encoded images, with this app's own encoder.
    var quality = 70

    /// `<name> (compressed).pdf`, numbered when taken, next to the original or in `folder`.
    static func plan(_ sources: [URL], into folder: URL?) -> [Item] {
        var taken = Set<String>()
        return sources.map { source in
            let dir = folder ?? source.deletingLastPathComponent()
            let base = source.deletingPathExtension().lastPathComponent + " (compressed)"
            var candidate = dir.appendingPathComponent(base).appendingPathExtension("pdf")
            var n = 2
            while taken.contains(candidate.path.lowercased()) || FileManager.default.fileExists(atPath: candidate.path) {
                candidate = dir.appendingPathComponent("\(base) \(n)").appendingPathExtension("pdf")
                n += 1
            }
            taken.insert(candidate.path.lowercased())
            return Item(source: source, destination: candidate)
        }
    }

    func run(progress: @escaping @Sendable (Double) -> Void) async -> [Outcome] {
        await Task.detached(priority: .userInitiated) {
            var outcomes: [Outcome] = []
            for (i, item) in items.enumerated() {
                outcomes.append(compress(item))
                progress(Double(i + 1) / Double(items.count))
            }
            return outcomes
        }.value
    }

    /// The target DPI this job would use for `url`.
    func targetDPI(for document: CGPDFDocument) -> Double {
        if let dpi { return dpi }
        return PDFImageScanner.typicalDPI(of: document).map(CompressionDPI.adaptive) ?? CompressionDPI.stops[3]
    }

    private func compress(_ item: Item) -> Outcome {
        guard let cgDocument = CGPDFDocument(item.source as CFURL), cgDocument.isUnlocked else { return .failed }
        let temp = item.destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: temp) }

        // Encrypted PDFs go through PDFKit so they stay encrypted; everything else is rewritten object by object.
        let written = cgDocument.isEncrypted
            ? writeWithQuartzFilter(item.source, to: temp, target: targetDPI(for: cgDocument))
            : rewrite(cgDocument, source: item.source, to: temp)
        guard written else { return .failed }

        let before = Self.fileSize(item.source), after = Self.fileSize(temp)
        guard after > 0, after < before else { return .alreadyCompact }
        do {
            try FileManager.default.moveItem(at: temp, to: item.destination)
        } catch {
            return .failed
        }
        return .compressed(before: before, after: after)
    }

    /// Lossless rewrite with selective downscaling: only images shown above the target DPI are re-encoded,
    /// and only when that makes them clearly smaller. MRC swaps whole scanned pages.
    private func rewrite(_ cgDocument: CGPDFDocument, source: URL, to temp: URL) -> Bool {
        let target = targetDPI(for: cgDocument)
        var replacements: [UInt: CGPDFPage] = [:]
        var rebuiltDocuments: [CGPDFDocument] = [] // keep the rebuilt pages' documents alive while writing
        if mrc, let document = PDFDocument(url: source) {
            for n in 1...max(1, cgDocument.numberOfPages) {
                guard let cgPage = cgDocument.page(at: n), let pageDict = cgPage.dictionary,
                      let scanDPI = PDFImageScanner.scanDPI(of: cgPage),
                      let page = document.page(at: n - 1),
                      let data = MRCPage.make(from: page, scanDPI: scanDPI, targetDPI: target),
                      let provider = CGDataProvider(data: data as CFData),
                      let rebuilt = CGPDFDocument(provider), let rebuiltPage = rebuilt.page(at: 1) else { continue }
                rebuiltDocuments.append(rebuilt)
                replacements[PDFIdentity.of(pageDict)] = rebuiltPage
            }
        }
        let rewriter = PDFRewriter(document: cgDocument, targetDPI: target,
                                   imageDPI: PDFImageScanner.lowestDPIByImage(in: cgDocument),
                                   pageReplacements: replacements, jpegQuality: quality)
        defer { withExtendedLifetime(rebuiltDocuments) {} }
        return (try? rewriter.write(to: temp)) != nil
    }

    /// PDFKit with a Quartz filter, used for encrypted PDFs.
    private func writeWithQuartzFilter(_ source: URL, to temp: URL, target: Double) -> Bool {
        guard let document = PDFDocument(url: source), !document.isLocked else { return false }
        let filter = QuartzFilter(properties: [
            "Domains": ["Applications": true],
            "FilterType": 1,
            "Name": "Smelt Compression",
            "FilterData": ["ColorSettings": ["ImageSettings": [
                "Compression Quality": Double(quality) / 100,
                "ImageCompression": "ImageJPEGCompress",
                "ImageScaleSettings": ["ImageResolution": target, "ImageScaleInterpolate": true,
                                       "ImageSizeMax": 100_000, "ImageSizeMin": 0],
            ]]],
        ])
        var options: [PDFDocumentWriteOption: Any] = [:]
        if let filter { options[PDFDocumentWriteOption(rawValue: "QuartzFilter")] = filter }
        return document.write(to: temp, withOptions: options)
    }

    static func fileSize(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }
}
