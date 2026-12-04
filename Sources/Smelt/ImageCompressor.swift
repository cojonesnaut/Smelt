import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// Image settings derived from the compression slider (5–100, default 30): the JPEG quality and
/// the PNG palette's quality target, colour limit and effort.
struct ImageCompressionLevel: Sendable {
    let factor: Int

    /// jpegoptim `--max`.
    var jpegQuality: Int {
        let knots: [(Double, Double)] = [(0, 95), (5, 95), (10, 93), (20, 93), (25, 89), (30, 85), (35, 81),
                                         (40, 77), (45, 73), (50, 69), (55, 65), (60, 61), (65, 58), (70, 54),
                                         (75, 48), (76, 47), (80, 42), (85, 36), (90, 30), (95, 24), (99, 19), (100, 18)]
        let f = Double(min(100, max(0, factor)))
        for k in 1..<knots.count where f <= knots[k].0 {
            let (x0, y0) = knots[k - 1], (x1, y1) = knots[k]
            return Int((y0 + (y1 - y0) * (f - x0) / (x1 - x0)).rounded())
        }
        return 18
    }

    /// pngquant `--quality 0-N`.
    var pngQuality: Int { factor <= 30 ? 100 : Int((100 - Double(factor - 30) * 75 / 70).rounded()) }
    /// pngquant's colour limit.
    var pngColors: Int { factor > 76 ? max(2, 256 - (factor - 76) * 8) : 256 }
    /// pngquant `--speed`: more effort as the palette gets smaller.
    var pngSpeed: Int { factor <= 40 ? 4 : factor < 60 ? 3 : factor < 80 ? 2 : 1 }
}

/// Compresses JPEG and PNG images with this app's own encoders:
/// - JPEG: jpegoptim with jpegli — re-encoded at the level's maximum quality, progressive or
///   baseline, whichever is smaller; if that isn't smaller than the original, optimised losslessly.
/// - PNG: pngquant then oxipng — palette quantisation with dithering, then optimal deflate.
/// - HEIC, HEIF, WebP, AVIF and BMP become JPEG (PNG if they have transparency); TIFF becomes PNG.
/// - Metadata is stripped except colour profile, resolution and orientation, unless kept.
struct ImageCompressionJob: Sendable {
    enum Format: Sendable { case jpeg, png }

    struct Item: Sendable {
        let source: URL
        let destination: URL
        let format: Format
    }

    enum Outcome: Sendable {
        case compressed(before: Int64, after: Int64)
        /// The result wasn't smaller, so nothing was written.
        case alreadyCompact
        case failed
    }

    let items: [Item]
    let level: ImageCompressionLevel
    let metadata: MetadataMode

    nonisolated static let acceptedTypes: [UTType] = [.jpeg, .png, .heic, .heif, .webP, .bmp, .tiff]
        + [UTType("public.avif")].compactMap { $0 }

    /// The format a source is written as, or nil when it can't be compressed (GIF, animated PNG…).
    static func outputFormat(for url: URL) -> Format? {
        guard let type = UTType(filenameExtension: url.pathExtension),
              acceptedTypes.contains(where: { type.conforms(to: $0) }),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if type.conforms(to: .jpeg) { return .jpeg }
        if type.conforms(to: .png) { return CGImageSourceGetCount(source) == 1 ? .png : nil }
        if type.conforms(to: .tiff) { return .png }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        return (props?[kCGImagePropertyHasAlpha] as? Bool) == true ? .png : .jpeg
    }

    /// `<name> (compressed).<ext>`, numbered when taken, next to the original or in `folder`.
    static func plan(_ sources: [(URL, Format)], into folder: URL?) -> [Item] {
        var taken = Set<String>()
        return sources.map { source, format in
            let dir = folder ?? source.deletingLastPathComponent()
            let base = source.deletingPathExtension().lastPathComponent + " (compressed)"
            let original = source.pathExtension.lowercased()
            let ext: String
            switch format {
            case .jpeg: ext = original == "jpeg" || original == "jpg" ? source.pathExtension : "jpg"
            case .png: ext = original == "png" ? source.pathExtension : "png"
            }
            var candidate = dir.appendingPathComponent(base).appendingPathExtension(ext)
            var n = 2
            while taken.contains(candidate.path.lowercased()) || FileManager.default.fileExists(atPath: candidate.path) {
                candidate = dir.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
                n += 1
            }
            taken.insert(candidate.path.lowercased())
            return Item(source: source, destination: candidate, format: format)
        }
    }

    func run(progress: @escaping @Sendable (Double) -> Void) async -> [Outcome] {
        await Task.detached(priority: .userInitiated) {
            // A few images at a time: each encoder already uses several cores, and large photos need memory.
            let workers = min(items.count, max(1, min(3, ProcessInfo.processInfo.activeProcessorCount / 2)))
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
                    let outcome = autoreleasepool { compress(items[i]) }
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

    private func compress(_ item: Item) -> Outcome {
        guard let data = try? Data(contentsOf: item.source) else { return .failed }
        let isJPEG = UTType(filenameExtension: item.source.pathExtension)?.conforms(to: .jpeg) == true
        let isPNG = UTType(filenameExtension: item.source.pathExtension)?.conforms(to: .png) == true
        let output: Data?
        switch item.format {
        case .jpeg: output = isJPEG ? compressJPEG(data) : convertToJPEG(data)
        case .png: output = compressToPNG(data, sourceIsPNG: isPNG)
        }
        guard let output, !output.isEmpty else { return .failed }
        let before = Int64(data.count), after = Int64(output.count)
        guard after < before else { return .alreadyCompact }
        let temp = item.destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).\(item.destination.pathExtension)")
        do {
            try output.write(to: temp)
            try FileManager.default.moveItem(at: temp, to: item.destination)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return .failed
        }
        return .compressed(before: before, after: after)
    }

    // MARK: JPEG

    /// jpegoptim `--max Q --auto-mode`: lossy re-encode in both modes, lossless if that isn't smaller.
    private func compressJPEG(_ data: Data) -> Data? {
        guard let source = JPEGCoefficientReader.read(data) else {
            // Arithmetic-coded, lossless or 12-bit JPEGs: decode with ImageIO and encode afresh.
            return convertToJPEG(data)
        }
        let original = source.markers
        var best: Data?
        if let pixels = JPEGPixelDecoder.decode(source) {
            var encoded = pixels.data.withUnsafeBufferPointer {
                JpegliEncoder.encode(pixels: $0.baseAddress!, width: pixels.width, height: pixels.height,
                                     channels: pixels.channels, bytesPerRow: pixels.width * pixels.channels,
                                     quality: level.jpegQuality)
            }
            encoded.markers = markers(from: original, data: data, reencoded: true)
            best = smallerOfBothModes(encoded, sourceProgressive: source.isProgressive)
        }
        if best == nil || best!.count >= data.count {
            var lossless = source
            lossless.markers = markers(from: original, data: data, reencoded: false)
            let optimised = smallerOfBothModes(lossless, sourceProgressive: source.isProgressive)
            if best == nil || optimised.count < best!.count { best = optimised }
        }
        return best
    }

    /// The source's mode first, then the other; the second wins a tie (as jpegoptim's auto mode).
    private func smallerOfBothModes(_ jpeg: JPEGCoefficients, sourceProgressive: Bool) -> Data {
        let first = JPEGCoefficientWriter.write(jpeg, progressive: sourceProgressive)
        let second = JPEGCoefficientWriter.write(jpeg, progressive: !sourceProgressive)
        return second.count <= first.count ? second : first
    }

    private func markers(from original: [(marker: UInt8, payload: Data)], data: Data,
                         reencoded: Bool) -> [(marker: UInt8, payload: Data)] {
        Self.keptMarkers(from: original, data: data, reencoded: reencoded, metadata: metadata)
    }

    /// Segments to keep. By default only the colour profile and a minimal
    /// EXIF with orientation and resolution (plus JFIF, and Adobe's colour-transform flag when the
    /// coefficients are kept). Keeping metadata keeps everything except the multi-picture index, whose
    /// offsets would point at nothing, with the location taken out when asked.
    static func keptMarkers(from original: [(marker: UInt8, payload: Data)], data: Data,
                            reencoded: Bool, metadata: MetadataMode) -> [(marker: UInt8, payload: Data)] {
        func starts(_ payload: Data, _ prefix: String) -> Bool { payload.starts(with: Data(prefix.utf8)) }
        if metadata.keeps {
            let kept = original.filter { m in
                if m.marker == 0xE2 && starts(m.payload, "MPF\0") { return false }
                if reencoded && m.marker == 0xEE && starts(m.payload, "Adobe") { return false }
                return true
            }
            return metadata.removesLocation ? LocationStripper.markers(kept) : kept
        }
        var kept: [(marker: UInt8, payload: Data)] = []
        for m in original where m.marker == 0xE0 && starts(m.payload, "JFIF\0") { kept.append(m) }
        if let exif = Self.minimalEXIF(from: data) { kept.append((0xE1, exif)) }
        for m in original where m.marker == 0xE2 && starts(m.payload, "ICC_PROFILE\0") { kept.append(m) }
        if !reencoded {
            for m in original where m.marker == 0xEE && starts(m.payload, "Adobe") { kept.append(m) }
        }
        return kept
    }

    /// HEIC, WebP, AVIF, BMP (and JPEGs this app can't read at coefficient level) → JPEG at the
    /// level's quality, keeping the colour profile and orientation.
    private func convertToJPEG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil),
              let (pixels, space) = Self.render(image, alpha: false) else { return nil }
        var encoded = pixels.withUnsafeBufferPointer {
            JpegliEncoder.encode(pixels: $0.baseAddress!, width: image.width, height: image.height,
                                 channels: 4, bytesPerRow: image.width * 4, quality: level.jpegQuality)
        }
        var markers: [(marker: UInt8, payload: Data)] = []
        if let exif = Self.minimalEXIF(from: data) { markers.append((0xE1, exif)) }
        if let icc = space.copyICCData() as Data? { markers += Self.iccSegments(icc) }
        encoded.markers = markers
        return smallerOfBothModes(encoded, sourceProgressive: true)
    }

    static func iccSegments(_ icc: Data) -> [(marker: UInt8, payload: Data)] {
        let chunk = 65519
        let count = (icc.count + chunk - 1) / chunk
        return (0..<count).map { i in
            var payload = Data("ICC_PROFILE\0".utf8)
            payload.append(contentsOf: [UInt8(i + 1), UInt8(count)])
            payload.append(icc.subdata(in: (icc.startIndex + i * chunk)..<(icc.startIndex + min(icc.count, (i + 1) * chunk))))
            return (0xE2, payload)
        }
    }

    // MARK: PNG

    private func compressToPNG(_ data: Data, sourceIsPNG: Bool) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil),
              let (pixels, space) = Self.render(image, alpha: true) else { return nil }
        let result = PaletteQuantizer.quantize(pixels, width: image.width, height: image.height,
                                               maxQuality: level.pngQuality, maxColors: level.pngColors,
                                               speed: level.pngSpeed)
        var colorChunks: [(String, Data)] = []
        var otherChunks: [(String, Data)] = []
        let sourceIsGray = image.colorSpace?.model == .monochrome
        if sourceIsPNG {
            for (type, body) in Self.pngChunks(data) {
                if ["sRGB", "gAMA", "cHRM", "cICP"].contains(type) || (type == "iCCP" && !sourceIsGray) {
                    colorChunks.append((type, body))
                } else if type == "pHYs" || (metadata.keeps && ["tEXt", "zTXt", "iTXt", "eXIf", "tIME"].contains(type)) {
                    guard metadata.removesLocation, let stripped = Self.withoutLocation(type, body) else {
                        otherChunks.append((type, body))
                        continue
                    }
                    if !stripped.isEmpty { otherChunks.append((type, stripped)) }
                }
            }
            let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            if !metadata.keeps, let orientation = props?[kCGImagePropertyOrientation] as? Int, orientation != 1,
               let tiff = Self.minimalEXIF(from: data)?.dropFirst(6) {
                otherChunks.append(("eXIf", Data(tiff)))
            }
            if sourceIsGray && !colorChunks.contains(where: { $0.0 == "sRGB" || $0.0 == "gAMA" }) {
                colorChunks.append(("sRGB", Data([0])))
            }
        } else {
            colorChunks = Self.colorChunks(for: space)
            if let tiff = Self.minimalEXIF(from: data)?.dropFirst(6) { otherChunks.append(("eXIf", Data(tiff))) }
            if let dpi = (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyDPIWidth] as? Double, dpi > 0 {
                var phys = Data()
                let perMetre = UInt32((dpi / 0.0254).rounded())
                phys.appendBE32(perMetre); phys.appendBE32(perMetre); phys.append(1)
                otherChunks.append(("pHYs", phys))
            }
        }
        return PNGWriter.indexed(width: image.width, height: image.height, palette: result.palette,
                                 indices: result.indices, colorChunks: colorChunks, otherChunks: otherChunks)
    }

    /// A PNG metadata chunk with the location taken out: the eXIf chunk's GPS block, and location tags
    /// in an uncompressed XMP iTXt chunk (a compressed one is dropped; empty data means drop the chunk).
    /// Nil when the chunk can't hold a location.
    private static func withoutLocation(_ type: String, _ body: Data) -> Data? {
        if type == "eXIf" { return LocationStripper.tiff(body) }
        let keyword = Data("XML:com.adobe.xmp\0".utf8)
        guard type == "iTXt", body.starts(with: keyword) else { return nil }
        // keyword, compression flag and method, then a language tag and a translated keyword, each null-ended.
        let b = [UInt8](body)
        var p = keyword.count
        guard p + 2 <= b.count, b[p] == 0 else { return Data() }
        p += 2
        for _ in 0..<2 {
            guard let end = b[p...].firstIndex(of: 0) else { return Data() }
            p = end + 1
        }
        guard let xmp = LocationStripper.xmp(Data(b[p...])) else { return Data() }
        return Data(b[..<p]) + xmp
    }

    private static func colorChunks(for space: CGColorSpace) -> [(String, Data)] {
        if space.name == CGColorSpace.sRGB { return [("sRGB", Data([0]))] }
        guard let icc = space.copyICCData() as Data? else { return [("sRGB", Data([0]))] }
        var body = Data("ICC Profile".utf8)
        body.append(contentsOf: [0, 0])
        body.append(Deflater.zlib([UInt8](icc)))
        return [("iCCP", body)]
    }

    /// Chunk types and bodies of a PNG file.
    static func pngChunks(_ data: Data) -> [(String, Data)] {
        let b = [UInt8](data)
        guard b.count > 8 else { return [] }
        var chunks: [(String, Data)] = []
        var p = 8
        while p + 12 <= b.count {
            let length = Int(b[p]) << 24 | Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])
            guard length >= 0, p + 12 + length <= b.count else { break }
            let type = String(decoding: b[(p + 4)..<(p + 8)], as: UTF8.self)
            chunks.append((type, Data(b[(p + 8)..<(p + 8 + length)])))
            p += 12 + length
            if type == "IEND" { break }
        }
        return chunks
    }

    // MARK: Pixels

    /// 8-bit RGBA (non-premultiplied when `alpha`, otherwise opaque) in the image's own colour space
    /// when it's an RGB space we can draw into, so pixel values stay as they are; sRGB otherwise.
    /// HDR (PQ/HLG) images are mapped into Display P3.
    static func render(_ image: CGImage, alpha: Bool) -> ([UInt8], CGColorSpace)? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        var space = CGColorSpace(name: CGColorSpace.sRGB)!
        if let own = image.colorSpace, own.model == .rgb, own.supportsOutput, !CGColorSpaceUsesITUR_2100TF(own) {
            space = own
        } else if let own = image.colorSpace, CGColorSpaceUsesITUR_2100TF(own) {
            space = CGColorSpace(name: CGColorSpace.displayP3)!
        }

        // Fast path: already 8-bit RGBA/RGB, non-premultiplied, in that space.
        if space == image.colorSpace,
           image.bitsPerComponent == 8, image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue == 0,
           let raw = image.dataProvider?.data as Data? {
            let bpp = image.bitsPerPixel / 8, stride = image.bytesPerRow
            let info = image.alphaInfo
            let layoutOK = (bpp == 4 && [.last, .noneSkipLast].contains(info)) || (bpp == 3 && info == .none)
            if layoutOK && raw.count >= stride * (h - 1) + w * bpp {
                var out = [UInt8](repeating: 255, count: w * h * 4)
                raw.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    for y in 0..<h {
                        for x in 0..<w {
                            let s = y * stride + x * bpp, d = (y * w + x) * 4
                            out[d] = src[s]; out[d + 1] = src[s + 1]; out[d + 2] = src[s + 2]
                            if bpp == 4 && info == .last && alpha { out[d + 3] = src[s + 3] }
                        }
                    }
                }
                return (out, space)
            }
        }

        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let info = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        let drawn: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: space, bitmapInfo: info) else { return false }
            if !alpha {
                // Transparent areas become white, as when a photo app flattens an image.
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        for i in stride(from: 0, to: buffer.count, by: 4) {
            if !alpha { buffer[i + 3] = 255; continue }
            let a = Int(buffer[i + 3])
            if a > 0 && a < 255 {
                for k in 0..<3 { buffer[i + k] = UInt8(min(255, (Int(buffer[i + k]) * 255 + a / 2) / a)) }
            }
        }
        return (buffer, space)
    }

    // MARK: EXIF

    /// An APP1 payload ("Exif\0\0" + TIFF) with only orientation and resolution, from what the
    /// original image's EXIF/TIFF tags say. nil when there's nothing to keep.
    static func minimalEXIF(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let orientation = (tiff[kCGImagePropertyTIFFOrientation] as? Int) ?? (props[kCGImagePropertyOrientation] as? Int)
        let xRes = tiff[kCGImagePropertyTIFFXResolution] as? Double
        let yRes = tiff[kCGImagePropertyTIFFYResolution] as? Double
        let unit = tiff[kCGImagePropertyTIFFResolutionUnit] as? Int

        enum Value { case short(Int), rational(Double) }
        var entries: [(tag: UInt16, value: Value)] = []
        if let orientation, orientation != 1, (1...8).contains(orientation) { entries.append((0x0112, .short(orientation))) }
        if let xRes, xRes > 0 { entries.append((0x011A, .rational(xRes))) }
        if let yRes, yRes > 0 { entries.append((0x011B, .rational(yRes))) }
        if let unit, (1...3).contains(unit), xRes != nil { entries.append((0x0128, .short(unit))) }
        guard !entries.isEmpty else { return nil }

        var tiffData = Data("MM".utf8)
        tiffData.append(contentsOf: [0, 42, 0, 0, 0, 8])
        func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        tiffData.append(contentsOf: be16(entries.count))
        var extra = Data()
        let extraStart = 8 + 2 + entries.count * 12 + 4
        for e in entries {
            tiffData.append(contentsOf: be16(Int(e.tag)))
            switch e.value {
            case .short(let v):
                tiffData.append(contentsOf: be16(3)); tiffData.appendBE32(1)
                tiffData.append(contentsOf: be16(v) + [0, 0])
            case .rational(let v):
                tiffData.append(contentsOf: be16(5)); tiffData.appendBE32(1)
                tiffData.appendBE32(UInt32(extraStart + extra.count))
                let denominator: UInt32 = v == v.rounded() ? 1 : 10000
                extra.appendBE32(UInt32(min(Double(UInt32.max), (v * Double(denominator)).rounded())))
                extra.appendBE32(denominator)
            }
        }
        tiffData.appendBE32(0)
        tiffData.append(extra)
        return Data("Exif\0\0".utf8) + tiffData
    }
}
