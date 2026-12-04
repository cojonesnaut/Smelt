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

/// A quarter turn and/or mirror of an image: the transpose (if any) first, then the flips, made in
/// the turned frame. Every combination of rotating by 90° steps and flipping is one of these eight,
/// and so is every EXIF orientation.
struct ImageTransform: Hashable, Sendable {
    var transpose = false
    var flipX = false
    var flipY = false

    static let identity = ImageTransform()
    static let rotateRight = ImageTransform(transpose: true, flipX: true)
    static let rotateLeft = ImageTransform(transpose: true, flipY: true)
    static let flipHorizontal = ImageTransform(flipX: true)
    static let flipVertical = ImageTransform(flipY: true)

    init(transpose: Bool = false, flipX: Bool = false, flipY: Bool = false) {
        self.transpose = transpose
        self.flipX = flipX
        self.flipY = flipY
    }

    /// What EXIF orientation `n` does to the stored pixels to show them.
    init(exifOrientation n: Int) {
        switch n {
        case 2: self.init(flipX: true)
        case 3: self.init(flipX: true, flipY: true)
        case 4: self.init(flipY: true)
        case 5: self.init(transpose: true)
        case 6: self.init(transpose: true, flipX: true)
        case 7: self.init(transpose: true, flipX: true, flipY: true)
        case 8: self.init(transpose: true, flipY: true)
        default: self.init()
        }
    }

    var isIdentity: Bool { self == .identity }

    /// Whether it turns the image (rather than only mirroring it).
    var rotates: Bool { transpose ? flipX != flipY : flipX && flipY }

    /// This, then `next`.
    func then(_ next: ImageTransform) -> ImageTransform {
        ImageTransform(transpose: transpose != next.transpose,
                       flipX: (next.transpose ? flipY : flipX) != next.flipX,
                       flipY: (next.transpose ? flipX : flipY) != next.flipY)
    }

    var inverse: ImageTransform {
        ImageTransform(transpose: transpose, flipX: transpose ? flipY : flipX, flipY: transpose ? flipX : flipY)
    }

    /// Whether the source's right edge (or bottom edge) ends up on the left or top.
    var rightEdgeLeads: Bool { transpose ? flipY : flipX }
    var bottomEdgeLeads: Bool { transpose ? flipX : flipY }

    func size(_ s: CGSize) -> CGSize { transpose ? CGSize(width: s.height, height: s.width) : s }

    /// Where `r`, in an image `s` big, ends up.
    func rect(_ r: CGRect, in s: CGSize) -> CGRect {
        var out = transpose ? CGRect(x: r.minY, y: r.minX, width: r.height, height: r.width) : r
        let turned = size(s)
        if flipX { out.origin.x = turned.width - out.maxX }
        if flipY { out.origin.y = turned.height - out.maxY }
        return out
    }

    /// Where a point given as fractions of the width and height ends up.
    func unitPoint(x: Double, y: Double) -> (x: Double, y: Double) {
        var p = transpose ? (x: y, y: x) : (x: x, y: y)
        if flipX { p.x = 1 - p.x }
        if flipY { p.y = 1 - p.y }
        return p
    }

    /// `image` with this applied to its pixels, which are moved, not resampled.
    func apply(to image: CGImage) -> CGImage? {
        if isIdentity { return image }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let turned = size(CGSize(width: w, height: h))
        var space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        if space.model == .indexed { space = CGColorSpace(name: CGColorSpace.sRGB)! }
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let deep = image.bitsPerComponent > 8
        var candidates: [(CGColorSpace, Int, UInt32)] = []
        if space.model == .monochrome && opaque {
            candidates.append((space, deep ? 16 : 8, CGImageAlphaInfo.none.rawValue | (deep ? CGBitmapInfo.byteOrder16Little.rawValue : 0)))
        }
        let alpha = (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        if space.model == .rgb {
            if deep { candidates.append((space, 16, alpha | CGBitmapInfo.byteOrder16Little.rawValue)) }
            candidates.append((space, 8, alpha))
        }
        candidates.append((CGColorSpace(name: CGColorSpace.sRGB)!, 8, alpha))
        // Draw the image as it is into one bitmap, then copy each pixel to its new place in another:
        // exact, and clear of CoreGraphics resampling quirks (drawing a flipped odd-width grey image
        // smears its last row).
        let W = Int(turned.width), H = Int(turned.height)
        guard let (source, target) = candidates.lazy.compactMap({ space, bits, info -> (CGContext, CGContext)? in
            guard let source = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: bits,
                                         bytesPerRow: 0, space: space, bitmapInfo: info),
                  let target = CGContext(data: nil, width: W, height: H, bitsPerComponent: bits,
                                         bytesPerRow: 0, space: space, bitmapInfo: info) else { return nil }
            return (source, target)
        }).first, let from = source.data, let to = target.data else { return nil }
        source.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = source.bitsPerPixel / 8, fromRow = source.bytesPerRow, toRow = target.bytesPerRow
        for Y in 0..<H {
            let v = flipY ? H - 1 - Y : Y
            let row = to + Y * toRow
            for X in 0..<W {
                let u = flipX ? W - 1 - X : X
                let (x, y) = transpose ? (v, u) : (u, v)
                (row + X * bytes).copyMemory(from: from + y * fromRow + x * bytes, byteCount: bytes)
            }
        }
        return target.makeImage()
    }
}

/// Crops the same area out of a batch of images. Runs off the main thread.
/// - JPEG: losslessly by default (the DCT blocks are copied, not re-encoded), which needs the
///   crop's stored left and top edges on the 8 or 16 px block grid, so they can move out by up to 15 px.
///   Otherwise, or when the JPEG can't be read at block level, re-encoded with jpegli at quality 92.
/// - PNG, TIFF, BMP (lossless) and HEIC: written by ImageIO in the same format.
/// - Formats macOS can only read (WebP…) become JPEG, or PNG when they have transparency.
/// - HDR gain maps are dropped, so HDR photos are saved as standard (SDR) images.
/// - With a rotation or flip, the pixels are turned (JPEG blocks losslessly) and saved upright, with
///   the EXIF orientation reset, so the result looks the same in apps that ignore orientation.
struct ImageCropJob: Sendable {
    typealias Item = ImageWriter.Item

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
    /// The area to keep, measured on images as `transform` shows them; nil keeps each whole image.
    let spec: CropSpec?
    /// Turned and/or mirrored as shown, applied to every image after its own EXIF orientation.
    var transform: ImageTransform = .identity
    /// Crop JPEGs without re-encoding them, moving the crop's edges onto the block grid when needed.
    let losslessJPEG: Bool
    let keepMetadata: Bool

    nonisolated static let acceptedTypes = ImageCompressionJob.acceptedTypes

    static func outputType(for url: URL) -> UTType? { ImageWriter.outputType(for: url) }

    static func plan(_ sources: [(URL, UTType)], into folder: URL?, suffix: String = "cropped") -> [Item] {
        ImageWriter.plan(sources, into: folder, suffix: suffix)
    }

    func run(progress: @escaping @Sendable (Double) -> Void) async -> [Outcome] {
        await ImageWriter.runAll(items.count, failed: Outcome.failed, progress: progress) { crop(items[$0]) }
    }

    /// Re-encoding quality for JPEG (jpegli) and the other lossy formats (ImageIO).
    static let jpegQuality = 92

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
        // How the stored pixels are shown: their own orientation, then the rotation or flip asked for.
        let total = ImageTransform(exifOrientation: orientation).then(transform)
        let turn = !transform.isIdentity
        let display = total.size(stored)
        let wanted: CGRect, clipped: Bool
        if let spec {
            guard let fit = spec.rect(for: display) else { return .outside }
            (wanted, clipped) = fit
        } else {
            (wanted, clipped) = (CGRect(origin: .zero, size: display), false)
        }
        var area = total.inverse.rect(wanted, in: display).integral

        let sourceIsJPEG = UTType(filenameExtension: item.source.pathExtension)?.conforms(to: .jpeg) == true
        var output: Data?
        var lossless = false
        if item.type == .jpeg && sourceIsJPEG && losslessJPEG,
           let jpeg = JPEGCoefficientReader.read(data) {
            // Move the left and top edges out to the block grid. The right and bottom edges stay, unless
            // turning the image brings them to the left or top: then they move out too, or, at the image's
            // own edge, in.
            let mcu = jpeg.mcuPixelSize
            let x = Int(area.minX) / mcu.width * mcu.width, y = Int(area.minY) / mcu.height * mcu.height
            var right = Int(area.maxX), bottom = Int(area.maxY)
            if turn && total.rightEdgeLeads {
                right = (right + mcu.width - 1) / mcu.width * mcu.width
                if right > width { right = width / mcu.width * mcu.width }
            }
            if turn && total.bottomEdgeLeads {
                bottom = (bottom + mcu.height - 1) / mcu.height * mcu.height
                if bottom > height { bottom = height / mcu.height * mcu.height }
            }
            if right > x, bottom > y,
               let cropped = jpeg.cropped(x: x, y: y, width: right - x, height: bottom - y),
               var result = turn ? cropped.transformed(total) : cropped {
                area = CGRect(x: x, y: y, width: right - x, height: bottom - y)
                result.markers = ImageWriter.jpegMarkers(jpeg.markers, data: data, reencoded: false, keepMetadata: keepMetadata,
                                                         width: result.width, height: result.height, upright: turn)
                output = ImageWriter.smallerOfBothModes(result)
                lossless = true
            }
        }
        if !lossless {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil),
                  image.width == width, image.height == height,
                  let cut = image.cropping(to: area),
                  let piece = turn ? total.apply(to: cut) : cut else { return .failed }
            output = ImageWriter.encode(piece, as: item.type, data: data, props: props, sourceIsJPEG: sourceIsJPEG,
                                        keepMetadata: keepMetadata, upright: turn, quality: Self.jpegQuality)
        }
        guard let output, !output.isEmpty else { return .failed }

        guard ImageWriter.save(output, to: item.destination) else { return .failed }
        let shown = total.rect(area, in: stored)
        return .cropped(rect: shown, lossless: lossless, clipped: clipped)
    }
}
