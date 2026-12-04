import Foundation
import PDFKit
import ImageIO
import UniformTypeIdentifiers

enum PDFImageFormat: String, CaseIterable, Sendable {
    case png, jpeg

    var title: String { self == .png ? "PNG" : "JPEG" }
    var fileExtension: String { self == .png ? "png" : "jpg" }
}

/// Renders PDF pages to PNG or JPEG images, in a new folder per PDF or next to it. Runs off the main thread, a few pages
/// at a time, each worker with its own copy of the PDF (PDFKit documents aren't meant to be drawn from
/// several threads at once).
/// - Pages are drawn as a PDF viewer shows them: crop box, page rotation and annotations applied,
///   with antialiased text and high-quality image interpolation.
/// - Images are sRGB with the profile embedded, and record their DPI.
/// - JPEGs are encoded with the app's jpegli encoder, progressive or baseline, whichever is smaller.
struct PDFImageJob: @unchecked Sendable {
    struct Item {
        let source: URL
        let password: String?
        /// Zero-based pages to render, and where each one's image goes.
        let pages: [Int]
        let destinations: [URL]
        /// The new folder the images go in, created by `run`; nil when they go into an existing folder.
        let folder: URL?
    }

    let items: [Item]
    let format: PDFImageFormat
    let dpi: Double
    /// jpegli quality, 0–100.
    let jpegQuality: Int
    /// PNG only: leave what the page doesn't paint transparent instead of white.
    let transparent: Bool
    /// The largest page to render, in pixels, which bounds how many pages are rendered at once.
    let largestPixels: Int

    /// Pages larger than this many pixels at the chosen DPI aren't rendered.
    static let maxPixels = 200_000_000

    /// `<name> (images)` for each PDF, numbered when taken, next to the original or in `folder`.
    static func folders(for sources: [URL], into folder: URL?) -> [URL] {
        var taken = Set<String>()
        return sources.map { source in
            let dir = folder ?? source.deletingLastPathComponent()
            let base = source.deletingPathExtension().lastPathComponent + " (images)"
            var candidate = dir.appendingPathComponent(base, isDirectory: true)
            var n = 2
            while taken.contains(candidate.path.lowercased()) || FileManager.default.fileExists(atPath: candidate.path) {
                candidate = dir.appendingPathComponent("\(base) \(n)", isDirectory: true)
                n += 1
            }
            taken.insert(candidate.path.lowercased())
            return candidate
        }
    }

    /// Where each PDF's images go. With `folderPerPDF`, in a new `<name> (images)` folder (numbered when
    /// taken) as `<name> p01.png`…; otherwise straight into the PDF's folder or `folder`, each image
    /// numbered when its name is taken (`<name> p01 2.png`).
    static func plan(_ sources: [(url: URL, pages: [Int], pageCount: Int)], into folder: URL?,
                     folderPerPDF: Bool, format: PDFImageFormat) -> [(folder: URL?, destinations: [URL])] {
        if folderPerPDF {
            return zip(sources, folders(for: sources.map(\.url), into: folder)).map { source, dir in
                let base = source.url.deletingPathExtension().lastPathComponent
                return (dir, source.pages.map {
                    dir.appendingPathComponent(fileName(base: base, page: $0, pageCount: source.pageCount, format: format))
                })
            }
        }
        var taken = Set<String>()
        return sources.map { source in
            let dir = folder ?? source.url.deletingLastPathComponent()
            let base = source.url.deletingPathExtension().lastPathComponent
            return (nil, source.pages.map { page in
                let name = fileName(base: base, page: page, pageCount: source.pageCount, format: format)
                let stem = (name as NSString).deletingPathExtension
                var candidate = dir.appendingPathComponent(name)
                var n = 2
                while taken.contains(candidate.path.lowercased()) || FileManager.default.fileExists(atPath: candidate.path) {
                    candidate = dir.appendingPathComponent("\(stem) \(n)").appendingPathExtension(format.fileExtension)
                    n += 1
                }
                taken.insert(candidate.path.lowercased())
                return candidate
            })
        }
    }

    /// "Report p07.png": the page number padded to the width of the page count.
    static func fileName(base: String, page: Int, pageCount: Int, format: PDFImageFormat) -> String {
        let digits = String(pageCount).count
        let number = String(page + 1)
        return "\(base) p\(String(repeating: "0", count: max(0, digits - number.count)))\(number).\(format.fileExtension)"
    }

    /// The page's size as shown (crop box, rotation applied), in points.
    static func displaySize(of page: PDFPage) -> CGSize {
        let box = page.bounds(for: .cropBox)
        return (page.rotation % 180 == 0) ? box.size : CGSize(width: box.height, height: box.width)
    }

    /// The rendered size of `page` at `dpi`, in whole pixels.
    static func pixelSize(of page: PDFPage, dpi: Double) -> (width: Int, height: Int) {
        let size = displaySize(of: page)
        return (max(1, Int((size.width / 72 * dpi).rounded())), max(1, Int((size.height / 72 * dpi).rounded())))
    }

    func run(progress: @escaping @Sendable (Double) -> Void) async -> [PDFOutputOutcome] {
        await Task.detached(priority: .userInitiated) {
            var ready = [Bool](repeating: false, count: items.count)
            for (i, item) in items.enumerated() {
                guard let folder = item.folder else { ready[i] = true; continue }
                ready[i] = (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)) != nil
            }
            let tasks = items.indices.filter { ready[$0] }.flatMap { i in items[i].pages.indices.map { (item: i, index: $0) } }
            // Each page in flight holds its bitmap and an encoded copy; keep that under about 1.5 GB.
            let perPage = max(1, largestPixels * 4 * 2)
            let cores = ProcessInfo.processInfo.activeProcessorCount
            let workers = max(1, min(tasks.count, max(1, cores / 2), 1_500_000_000 / perPage))
            let lock = NSLock()
            var written = [Int](repeating: 0, count: items.count)
            var next = 0, done = 0
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                var documents: [Int: PDFDocument] = [:]
                while true {
                    lock.lock()
                    let t = next
                    next += 1
                    lock.unlock()
                    guard t < tasks.count else { return }
                    let (i, k) = tasks[t]
                    if documents[i] == nil {
                        documents = [:]
                        documents[i] = open(items[i])
                    }
                    let ok = documents[i].map { doc in autoreleasepool { render(items[i].pages[k], of: doc, to: items[i].destinations[k]) } } ?? false
                    lock.lock()
                    if ok { written[i] += 1 }
                    done += 1
                    let fraction = Double(done) / Double(tasks.count)
                    lock.unlock()
                    progress(fraction)
                }
            }
            return items.indices.map { i in
                written[i] == items[i].pages.count ? .written(written[i]) : .failed(written: written[i])
            }
        }.value
    }

    private func open(_ item: Item) -> PDFDocument? {
        guard let doc = PDFDocument(url: item.source) else { return nil }
        if doc.isLocked, !doc.unlock(withPassword: item.password ?? "") { return nil }
        return doc
    }

    // MARK: One page

    private func render(_ index: Int, of doc: PDFDocument, to destination: URL) -> Bool {
        guard let page = doc.page(at: index) else { return false }
        let (w, h) = Self.pixelSize(of: page, dpi: dpi)
        guard w * h <= Self.maxPixels else { return false }
        let alpha = format == .png && transparent
        let bytesPerRow = w * 4
        let pixels = UnsafeMutableRawPointer.allocate(byteCount: bytesPerRow * h, alignment: 16)
        defer { pixels.deallocate() }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: space,
                                  bitmapInfo: alpha ? CGImageAlphaInfo.premultipliedLast.rawValue
                                                    : CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        if alpha {
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        } else {
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        // Grayscale antialiasing: subpixel (LCD) smoothing would leave colour fringes in an image.
        ctx.setShouldSmoothFonts(false)
        ctx.setShouldSubpixelPositionFonts(true)
        let size = Self.displaySize(of: page)
        ctx.scaleBy(x: CGFloat(w) / size.width, y: CGFloat(h) / size.height)
        // PDFPage.draw applies the crop box origin and the page's rotation itself.
        page.draw(with: .cropBox, to: ctx)

        let data: Data?
        switch format {
        case .png:
            data = ctx.makeImage().flatMap(encodePNG)
        case .jpeg:
            data = encodeJPEG(UnsafePointer(pixels.assumingMemoryBound(to: UInt8.self)), width: w, height: h,
                              bytesPerRow: bytesPerRow, space: space)
        }
        guard let data else { return false }

        let temp = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(format.fileExtension)")
        do {
            try data.write(to: temp)
            try FileManager.default.moveItem(at: temp, to: destination)
            return true
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
    }

    private func encodePNG(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        let options: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    private func encodeJPEG(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int,
                            space: CGColorSpace) -> Data? {
        var encoded = JpegliEncoder.encode(pixels: pixels, width: width, height: height, channels: 4,
                                           bytesPerRow: bytesPerRow, quality: jpegQuality)
        // JFIF with the resolution in dots per inch, then the colour profile.
        let density = UInt16(min(65535, max(1, dpi.rounded())))
        var jfif = Data("JFIF\0".utf8)
        jfif.append(contentsOf: [1, 2, 1, UInt8(density >> 8), UInt8(density & 0xFF),
                                 UInt8(density >> 8), UInt8(density & 0xFF), 0, 0])
        var markers: [(marker: UInt8, payload: Data)] = [(0xE0, jfif)]
        if let icc = space.copyICCData() as Data? { markers += ImageCompressionJob.iccSegments(icc) }
        encoded.markers = markers
        let progressive = JPEGCoefficientWriter.write(encoded, progressive: true)
        let baseline = JPEGCoefficientWriter.write(encoded, progressive: false)
        return baseline.count <= progressive.count ? baseline : progressive
    }
}
