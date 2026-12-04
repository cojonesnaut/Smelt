import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// Where the crop goes in each image of a batch. The rectangle is drawn on one image (the reference)
/// and carried over to the others according to `mode`.
struct CropSpec: Sendable, Equatable {
    enum Mode: Sendable { case pixels, proportional }

    /// In pixel mode, the part of each image the crop stays attached to when sizes differ.
    enum Anchor: Sendable, CaseIterable {
        case topLeft, top, topRight, left, center, right, bottomLeft, bottom, bottomRight

        /// 0 for the left edge, 0.5 for the centre, 1 for the right edge.
        var x: Double {
            switch self {
            case .topLeft, .left, .bottomLeft: 0
            case .top, .center, .bottom: 0.5
            case .topRight, .right, .bottomRight: 1
            }
        }

        /// 0 for the top edge, 0.5 for the centre, 1 for the bottom edge.
        var y: Double {
            switch self {
            case .topLeft, .top, .topRight: 0
            case .left, .center, .right: 0.5
            case .bottomLeft, .bottom, .bottomRight: 1
            }
        }
    }

    /// The crop in display pixels (orientation applied, origin top-left) of an image `referenceSize` big.
    var rect: CGRect
    var referenceSize: CGSize
    var mode: Mode = .pixels
    var anchor: Anchor = .topLeft

    /// The crop for an image `size` big (display pixels), in whole pixels and clipped to the image,
    /// and whether clipping cut anything off. Nil when none of it falls inside the image.
    /// - Pixels: the same width and height, keeping its distance from the anchored edges.
    /// - Proportional: the same fractions of the width and height.
    func rect(for size: CGSize) -> (rect: CGRect, clipped: Bool)? {
        guard rect.width > 0, rect.height > 0, referenceSize.width > 0, referenceSize.height > 0,
              size.width > 0, size.height > 0 else { return nil }
        let wanted: CGRect
        switch mode {
        case .pixels:
            let x = (rect.minX + anchor.x * (size.width - referenceSize.width)).rounded()
            let y = (rect.minY + anchor.y * (size.height - referenceSize.height)).rounded()
            wanted = CGRect(x: x, y: y, width: rect.width.rounded(), height: rect.height.rounded())
        case .proportional:
            let sx = size.width / referenceSize.width, sy = size.height / referenceSize.height
            let minX = (rect.minX * sx).rounded(), maxX = (rect.maxX * sx).rounded()
            let minY = (rect.minY * sy).rounded(), maxY = (rect.maxY * sy).rounded()
            wanted = CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
        }
        let inside = wanted.intersection(CGRect(origin: .zero, size: size))
        guard !inside.isNull, inside.width >= 1, inside.height >= 1 else { return nil }
        return (inside, inside != wanted)
    }
}

/// Maps rectangles between how an image is shown (EXIF orientation applied) and how its pixels are stored.
enum ImageOrientation {
    /// `rect` as shown → the same area in the stored pixels of an image stored `stored` big.
    static func storedRect(_ r: CGRect, orientation: Int, stored: CGSize) -> CGRect {
        let w = stored.width, h = stored.height
        switch orientation {
        case 2: return CGRect(x: w - r.maxX, y: r.minY, width: r.width, height: r.height)
        case 3: return CGRect(x: w - r.maxX, y: h - r.maxY, width: r.width, height: r.height)
        case 4: return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
        case 5: return CGRect(x: r.minY, y: r.minX, width: r.height, height: r.width)
        case 6: return CGRect(x: r.minY, y: h - r.maxX, width: r.height, height: r.width)
        case 7: return CGRect(x: w - r.maxY, y: h - r.maxX, width: r.height, height: r.width)
        case 8: return CGRect(x: w - r.maxY, y: r.minX, width: r.height, height: r.width)
        default: return r
        }
    }

    /// The inverse of `storedRect`: an area of the stored pixels → where it's shown.
    static func displayRect(_ r: CGRect, orientation: Int, stored: CGSize) -> CGRect {
        let w = stored.width, h = stored.height
        switch orientation {
        case 2: return CGRect(x: w - r.maxX, y: r.minY, width: r.width, height: r.height)
        case 3: return CGRect(x: w - r.maxX, y: h - r.maxY, width: r.width, height: r.height)
        case 4: return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
        case 5: return CGRect(x: r.minY, y: r.minX, width: r.height, height: r.width)
        case 6: return CGRect(x: h - r.maxY, y: r.minX, width: r.height, height: r.width)
        case 7: return CGRect(x: h - r.maxY, y: w - r.maxX, width: r.height, height: r.width)
        case 8: return CGRect(x: r.minY, y: w - r.maxX, width: r.height, height: r.width)
        default: return r
        }
    }
}

/// Crops the same area out of a batch of images. Runs off the main thread.
/// - JPEG: losslessly by default (the DCT blocks are copied, not re-encoded), which needs the
///   crop's stored left and top edges on the 8 or 16 px block grid, so they can move out by up to 15 px.
///   Otherwise, or when the JPEG can't be read at block level, re-encoded with jpegli at quality 92.
/// - PNG, TIFF, BMP (lossless) and HEIC: written by ImageIO in the same format.
/// - Formats macOS can only read (WebP…) become JPEG, or PNG when they have transparency.
/// - HDR gain maps are dropped, so HDR photos are saved as standard (SDR) images.
struct ImageCropJob: Sendable {
    struct Item: Sendable {
        let source: URL
        let destination: URL
        let type: UTType
    }

    enum Outcome: Sendable {
        /// `rect` is the area actually cut out, in display pixels. It's larger than the one asked for when a
        /// lossless JPEG crop had to move edges onto the block grid, and smaller when the image was too small
        /// for the whole crop (`clipped`).
        case cropped(rect: CGRect, lossless: Bool, clipped: Bool)
        /// None of the crop falls inside this image, so nothing was written.
        case outside
        case failed
    }

    let items: [Item]
    let spec: CropSpec
    /// Crop JPEGs without re-encoding them, moving the crop's edges onto the block grid when needed.
    let losslessJPEG: Bool
    let keepMetadata: Bool

    nonisolated static let acceptedTypes = ImageCompressionJob.acceptedTypes

    /// Re-encoding quality for JPEG (jpegli) and the other lossy formats (ImageIO).
    static let jpegQuality = 92

    /// The type a source is written as, or nil when it can't be cropped (GIFs, animated PNGs…).
    static func outputType(for url: URL) -> UTType? {
        guard let type = UTType(filenameExtension: url.pathExtension),
              acceptedTypes.contains(where: { type.conforms(to: $0) }),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if type.conforms(to: .jpeg) { return .jpeg }
        if type.conforms(to: .png) { return CGImageSourceGetCount(source) == 1 ? .png : nil }
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        if writable.contains(type.identifier) { return type }
        let props = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any]
        return (props?[kCGImagePropertyHasAlpha] as? Bool) == true ? .png : .jpeg
    }

    /// `<name> (cropped).<ext>`, numbered when taken, next to the original or in `folder`.
    static func plan(_ sources: [(URL, UTType)], into folder: URL?) -> [Item] {
        var taken = Set<String>()
        return sources.map { source, type in
            let dir = folder ?? source.deletingLastPathComponent()
            let base = source.deletingPathExtension().lastPathComponent + " (cropped)"
            let sameType = UTType(filenameExtension: source.pathExtension)?.conforms(to: type) == true
            let ext = sameType ? source.pathExtension : (type.preferredFilenameExtension ?? "png")
            var candidate = dir.appendingPathComponent(base).appendingPathExtension(ext)
            var n = 2
            while taken.contains(candidate.path.lowercased()) || FileManager.default.fileExists(atPath: candidate.path) {
                candidate = dir.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
                n += 1
            }
            taken.insert(candidate.path.lowercased())
            return Item(source: source, destination: candidate, type: type)
        }
    }

    func run(progress: @escaping @Sendable (Double) -> Void) async -> [Outcome] {
        await Task.detached(priority: .userInitiated) {
            let workers = min(items.count, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
            let lock = NSLock()
            var outcomes = [Outcome](repeating: .failed, count: items.count)
            var next = 0, done = 0
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                while true {
                    lock.lock()
                    let i = next
                    next += 1
                    lock.unlock()
                    guard i < items.count else { return }
                    let outcome = autoreleasepool { crop(items[i]) }
                    lock.lock()
                    outcomes[i] = outcome
                    done += 1
                    let fraction = Double(done) / Double(items.count)
                    lock.unlock()
                    progress(fraction)
                }
            }
            return outcomes
        }.value
    }

    // MARK: One image

    func crop(_ item: Item) -> Outcome {
        guard let data = try? Data(contentsOf: item.source),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return .failed }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        guard let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return .failed }
        let orientation = (props[kCGImagePropertyOrientation] as? Int).flatMap { (1...8).contains($0) ? $0 : nil } ?? 1
        let stored = CGSize(width: width, height: height)
        let display = orientation >= 5 ? CGSize(width: height, height: width) : stored
        guard let (wanted, clipped) = spec.rect(for: display) else { return .outside }
        var area = ImageOrientation.storedRect(wanted, orientation: orientation, stored: stored).integral

        let sourceIsJPEG = UTType(filenameExtension: item.source.pathExtension)?.conforms(to: .jpeg) == true
        let output: Data?
        var lossless = false
        if item.type == .jpeg && sourceIsJPEG && losslessJPEG,
           let jpeg = JPEGCoefficientReader.read(data) {
            // Move the left and top edges out to the block grid; the right and bottom edges stay.
            let mcu = jpeg.mcuPixelSize
            let x = Int(area.minX) / mcu.width * mcu.width, y = Int(area.minY) / mcu.height * mcu.height
            area = CGRect(x: x, y: y, width: Int(area.maxX) - x, height: Int(area.maxY) - y)
            guard var cropped = jpeg.cropped(x: x, y: y, width: Int(area.width), height: Int(area.height)) else { return .failed }
            cropped.markers = Self.jpegMarkers(jpeg.markers, data: data, reencoded: false, keepMetadata: keepMetadata,
                                               width: cropped.width, height: cropped.height)
            output = Self.smallerOfBothModes(cropped)
            lossless = true
        } else {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil),
                  image.width == width, image.height == height,
                  let piece = image.cropping(to: area) else { return .failed }
            if item.type == .jpeg {
                output = encodeJPEG(piece, data: data, sourceIsJPEG: sourceIsJPEG)
            } else {
                output = encode(piece, as: item.type, props: props)
            }
        }
        guard let output, !output.isEmpty else { return .failed }

        let temp = item.destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).\(item.destination.pathExtension)")
        do {
            try output.write(to: temp)
            try FileManager.default.moveItem(at: temp, to: item.destination)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return .failed
        }
        let shown = ImageOrientation.displayRect(area, orientation: orientation, stored: stored)
        return .cropped(rect: shown, lossless: lossless, clipped: clipped)
    }

    /// Re-encodes a cropped piece as JPEG with jpegli, carrying over the source's metadata (a JPEG's
    /// own segments; otherwise orientation and resolution) and the colour profile of the pixels.
    private func encodeJPEG(_ piece: CGImage, data: Data, sourceIsJPEG: Bool) -> Data? {
        guard let (pixels, space) = ImageCompressionJob.render(piece, alpha: false) else { return nil }
        var encoded = pixels.withUnsafeBufferPointer {
            JpegliEncoder.encode(pixels: $0.baseAddress!, width: piece.width, height: piece.height,
                                 channels: 4, bytesPerRow: piece.width * 4, quality: Self.jpegQuality)
        }
        var markers: [(marker: UInt8, payload: Data)]
        if sourceIsJPEG {
            markers = Self.jpegMarkers(Self.readMarkers(data), data: data, reencoded: true, keepMetadata: keepMetadata,
                                       width: piece.width, height: piece.height)
        } else {
            markers = ImageCompressionJob.minimalEXIF(from: data).map { [(UInt8(0xE1), $0)] } ?? []
        }
        // The pixels are in `space` now, whatever profile the source carried.
        markers.removeAll { $0.marker == 0xE2 && $0.payload.starts(with: Data("ICC_PROFILE\0".utf8)) }
        if let icc = space.copyICCData() as Data? { markers += ImageCompressionJob.iccSegments(icc) }
        encoded.markers = markers
        return Self.smallerOfBothModes(encoded)
    }

    /// Writes a cropped piece with ImageIO in `type`, with the source's metadata or, by default, only
    /// its orientation and resolution. The colour profile travels with the image.
    private func encode(_ piece: CGImage, as type: UTType, props: [CFString: Any]) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        var options: [CFString: Any] = [:]
        if keepMetadata {
            options = props
            for key in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth,
                        kCGImagePropertyHasAlpha, kCGImagePropertyColorModel, kCGImagePropertyProfileName] {
                options.removeValue(forKey: key)
            }
            if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                exif[kCGImagePropertyExifPixelXDimension] = piece.width
                exif[kCGImagePropertyExifPixelYDimension] = piece.height
                options[kCGImagePropertyExifDictionary] = exif
            }
        } else {
            for key in [kCGImagePropertyOrientation, kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
                if let value = props[key] { options[key] = value }
            }
        }
        if !type.conforms(to: .png) && !type.conforms(to: .tiff) && !type.conforms(to: .bmp) {
            options[kCGImageDestinationLossyCompressionQuality] = Double(Self.jpegQuality) / 100
        }
        CGImageDestinationAddImage(destination, piece, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    // MARK: JPEG helpers

    private static func smallerOfBothModes(_ jpeg: JPEGCoefficients) -> Data {
        let first = JPEGCoefficientWriter.write(jpeg, progressive: jpeg.isProgressive)
        let second = JPEGCoefficientWriter.write(jpeg, progressive: !jpeg.isProgressive)
        return second.count <= first.count ? second : first
    }

    /// The segments to write, as Compress Images keeps them, with any EXIF made to describe the cropped image.
    private static func jpegMarkers(_ original: [(marker: UInt8, payload: Data)], data: Data, reencoded: Bool,
                                    keepMetadata: Bool, width: Int, height: Int) -> [(marker: UInt8, payload: Data)] {
        ImageCompressionJob.keptMarkers(from: original, data: data, reencoded: reencoded, keepMetadata: keepMetadata)
            .map { m in
                guard m.marker == 0xE1, m.payload.starts(with: Data("Exif\0\0".utf8)) else { return m }
                return (m.marker, croppedEXIF(m.payload, width: width, height: height))
            }
    }

    /// APPn and COM segments of a JPEG, without decoding it.
    static func readMarkers(_ data: Data) -> [(marker: UInt8, payload: Data)] {
        let b = [UInt8](data)
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return [] }
        var markers: [(marker: UInt8, payload: Data)] = []
        var p = 2
        while p + 4 <= b.count, b[p] == 0xFF {
            let marker = b[p + 1]
            if marker == 0xFF { p += 1; continue }
            if marker == 0xDA || marker == 0xD9 { break }
            let length = Int(b[p + 2]) << 8 | Int(b[p + 3])
            guard length >= 2, p + 2 + length <= b.count else { break }
            if (0xE0...0xEF).contains(marker) || marker == 0xFE {
                markers.append((marker, Data(b[(p + 4)..<(p + 2 + length)])))
            }
            p += 2 + length
        }
        return markers
    }

    /// An EXIF APP1 payload made to describe the cropped image, as jpegtran does: the pixel dimensions
    /// are set to the new size, and the embedded thumbnail (IFD1), which would still show the whole
    /// image in Finder and Quick Look, is unlinked.
    static func croppedEXIF(_ payload: Data, width: Int, height: Int) -> Data {
        var b = [UInt8](payload)
        let t = 6   // after "Exif\0\0"
        guard b.count >= t + 8, b[t] == b[t + 1], b[t] == 0x49 || b[t] == 0x4D else { return payload }
        let little = b[t] == 0x49
        func read(_ o: Int, _ n: Int) -> Int? {
            guard o >= 0, o + n <= b.count else { return nil }
            var v = 0
            for k in 0..<n { v |= Int(b[o + (little ? k : n - 1 - k)]) << (8 * k) }
            return v
        }
        func write(_ o: Int, _ n: Int, _ value: Int) {
            guard o >= 0, o + n <= b.count else { return }
            for k in 0..<n { b[o + (little ? k : n - 1 - k)] = UInt8((value >> (8 * k)) & 0xFF) }
        }
        guard let ifd0 = read(t + 4, 4).map({ t + $0 }), let count = read(ifd0, 2) else { return payload }
        var exifIFD: Int?
        for i in 0..<count where read(ifd0 + 2 + i * 12, 2) == 0x8769 {
            exifIFD = read(ifd0 + 2 + i * 12 + 8, 4).map { t + $0 }
        }
        write(ifd0 + 2 + count * 12, 4, 0)
        if let exifIFD, let entries = read(exifIFD, 2) {
            for i in 0..<entries {
                let e = exifIFD + 2 + i * 12
                guard let tag = read(e, 2), tag == 0xA002 || tag == 0xA003, let type = read(e + 2, 2) else { continue }
                let value = tag == 0xA002 ? width : height
                if type == 3 { write(e + 8, 2, min(value, 0xFFFF)) } else if type == 4 { write(e + 8, 4, value) }
            }
        }
        return Data(b)
    }
}
