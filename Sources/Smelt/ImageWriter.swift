import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// What the image editing tools (Crop, Resize) share: naming and safely writing the results, running
/// a batch in parallel, and encoding each format with the source's metadata carried over and made to
/// describe the new image.
enum ImageWriter {
    struct Item: Sendable {
        let source: URL
        let destination: URL
        let type: UTType
    }

    /// The type a source is written as when kept in its own format, or nil when it can't be edited
    /// (GIFs, animated PNGs…). Formats macOS can only read (WebP…) become JPEG, or PNG when transparent.
    static func outputType(for url: URL) -> UTType? {
        guard let type = UTType(filenameExtension: url.pathExtension),
              ImageCompressionJob.acceptedTypes.contains(where: { type.conforms(to: $0) }),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if type.conforms(to: .jpeg) { return .jpeg }
        if type.conforms(to: .png) { return CGImageSourceGetCount(source) == 1 ? .png : nil }
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        if writable.contains(type.identifier) { return type }
        let props = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any]
        return (props?[kCGImagePropertyHasAlpha] as? Bool) == true ? .png : .jpeg
    }

    /// `<name> (<suffix>).<ext>`, numbered when taken, next to the original or in `folder`.
    static func plan(_ sources: [(URL, UTType)], into folder: URL?, suffix: String) -> [Item] {
        var taken = Set<String>()
        return sources.map { source, type in
            let dir = folder ?? source.deletingLastPathComponent()
            let base = source.deletingPathExtension().lastPathComponent + " (\(suffix))"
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

    /// Writes `data` to a hidden temporary file beside `url`, then moves it into place, so a failed
    /// write never leaves a partial file under the real name.
    static func save(_ data: Data, to url: URL) -> Bool {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(url.pathExtension)")
        do {
            try data.write(to: temp)
            try FileManager.default.moveItem(at: temp, to: url)
            return true
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
    }

    /// Runs `body` for indices 0..<count on half the cores, reporting the fraction done.
    static func runAll<Outcome: Sendable>(_ count: Int, failed: Outcome, progress: @escaping @Sendable (Double) -> Void,
                                         body: @escaping @Sendable (Int) -> Outcome) async -> [Outcome] {
        await Task.detached(priority: .userInitiated) {
            let workers = min(count, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
            let lock = NSLock()
            var outcomes = [Outcome](repeating: failed, count: count)
            var next = 0, done = 0
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                while true {
                    lock.lock()
                    let i = next
                    next += 1
                    lock.unlock()
                    guard i < count else { return }
                    let outcome = autoreleasepool { body(i) }
                    lock.lock()
                    outcomes[i] = outcome
                    done += 1
                    let fraction = Double(done) / Double(count)
                    lock.unlock()
                    progress(fraction)
                }
            }
            return outcomes
        }.value
    }

    /// An edited image in `type`: JPEG with jpegli at `quality`, anything else with ImageIO.
    /// `data` and `props` are the source file and its properties, for the metadata.
    static func encode(_ image: CGImage, as type: UTType, data: Data, props: [CFString: Any], sourceIsJPEG: Bool,
                       metadata: MetadataMode, upright: Bool, quality: Int) -> Data? {
        type == .jpeg
            ? encodeJPEG(image, data: data, sourceIsJPEG: sourceIsJPEG, metadata: metadata, upright: upright, quality: quality)
            : encodeImageIO(image, as: type, props: props, metadata: metadata, upright: upright, quality: quality)
    }

    /// Encodes an edited image as JPEG with jpegli, carrying over the source's metadata (a JPEG's
    /// own segments; otherwise orientation and resolution) and the colour profile of the pixels.
    /// `upright`: the pixels have been turned to how they're shown, so the EXIF orientation is reset.
    static func encodeJPEG(_ piece: CGImage, data: Data, sourceIsJPEG: Bool, metadata: MetadataMode, upright: Bool, quality: Int) -> Data? {
        guard let (pixels, space) = ImageCompressionJob.render(piece, alpha: false) else { return nil }
        var encoded = pixels.withUnsafeBufferPointer {
            JpegliEncoder.encode(pixels: $0.baseAddress!, width: piece.width, height: piece.height,
                                 channels: 4, bytesPerRow: piece.width * 4, quality: quality)
        }
        var markers: [(marker: UInt8, payload: Data)]
        if sourceIsJPEG {
            markers = Self.jpegMarkers(Self.readMarkers(data), data: data, reencoded: true, metadata: metadata,
                                       width: piece.width, height: piece.height, upright: upright)
        } else {
            markers = ImageCompressionJob.minimalEXIF(from: data).map {
                [(UInt8(0xE1), upright ? Self.editedEXIF($0, width: piece.width, height: piece.height, upright: true) : $0)]
            } ?? []
        }
        // The pixels are in `space` now, whatever profile the source carried.
        markers.removeAll { $0.marker == 0xE2 && $0.payload.starts(with: Data("ICC_PROFILE\0".utf8)) }
        if let icc = space.copyICCData() as Data? { markers += ImageCompressionJob.iccSegments(icc) }
        encoded.markers = markers
        return Self.smallerOfBothModes(encoded)
    }

    /// Writes an edited image with ImageIO in `type`, with the source's metadata or, by default, only
    /// its orientation and resolution. The colour profile travels with the image.
    static func encodeImageIO(_ piece: CGImage, as type: UTType, props: [CFString: Any], metadata: MetadataMode, upright: Bool, quality: Int) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        var options: [CFString: Any] = [:]
        if metadata.keeps {
            options = metadata.removesLocation ? LocationStripper.properties(props) : props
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
        if upright {
            options[kCGImagePropertyOrientation] = 1
            if var tiff = options[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                options[kCGImagePropertyTIFFDictionary] = tiff
            }
        }
        if !type.conforms(to: .png) && !type.conforms(to: .tiff) && !type.conforms(to: .bmp) {
            options[kCGImageDestinationLossyCompressionQuality] = Double(quality) / 100
        }
        CGImageDestinationAddImage(destination, piece, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    // MARK: JPEG helpers

    static func smallerOfBothModes(_ jpeg: JPEGCoefficients) -> Data {
        let first = JPEGCoefficientWriter.write(jpeg, progressive: jpeg.isProgressive)
        let second = JPEGCoefficientWriter.write(jpeg, progressive: !jpeg.isProgressive)
        return second.count <= first.count ? second : first
    }

    /// The segments to write, as Compress Images keeps them, with any EXIF made to describe the new image.
    static func jpegMarkers(_ original: [(marker: UInt8, payload: Data)], data: Data, reencoded: Bool,
                                    metadata: MetadataMode, width: Int, height: Int, upright: Bool) -> [(marker: UInt8, payload: Data)] {
        ImageCompressionJob.keptMarkers(from: original, data: data, reencoded: reencoded, metadata: metadata)
            .map { m in
                guard m.marker == 0xE1, m.payload.starts(with: Data("Exif\0\0".utf8)) else { return m }
                return (m.marker, editedEXIF(m.payload, width: width, height: height, upright: upright))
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

    /// An EXIF APP1 payload made to describe an edited image, as jpegtran does: the pixel dimensions
    /// are set to the new size, and the embedded thumbnail (IFD1), which would still show the whole
    /// image in Finder and Quick Look, is unlinked. `upright` also sets the orientation to normal, for
    /// pixels that have been turned to how they're shown.
    static func editedEXIF(_ payload: Data, width: Int, height: Int, upright: Bool = false) -> Data {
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
        for i in 0..<count {
            let e = ifd0 + 2 + i * 12
            switch read(e, 2) {
            case 0x8769: exifIFD = read(e + 8, 4).map { t + $0 }
            case 0x0112 where upright && read(e + 2, 2) == 3: write(e + 8, 2, 1)
            default: break
            }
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
