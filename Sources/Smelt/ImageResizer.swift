import Foundation
import ImageIO
import CoreGraphics
import Accelerate
import UniformTypeIdentifiers

/// The size a batch of images is resized to. Sizes are in displayed pixels (orientation applied).
struct ResizeSpec: Sendable, Equatable {
    enum Mode: String, Sendable, CaseIterable {
        case longEdge, width, height, percent, fit

        var title: String {
            switch self {
            case .longEdge: "Long Edge"
            case .width: "Width"
            case .height: "Height"
            case .percent: "Percent"
            case .fit: "Fit"
            }
        }
    }

    var mode: Mode = .longEdge
    /// Pixels, for the long edge, width or height modes.
    var length = 2048
    var percent = 50
    /// The box images are fitted within.
    var boxWidth = 1920
    var boxHeight = 1080
    /// Let images smaller than the target grow. Off: they keep their own size.
    var enlarge = false

    /// The size an image `size` big comes out at, keeping its shape.
    func size(for size: CGSize) -> CGSize {
        let w = Double(size.width), h = Double(size.height)
        guard w > 0, h > 0 else { return size }
        var scale: Double
        switch mode {
        case .longEdge: scale = Double(max(1, length)) / max(w, h)
        case .width: scale = Double(max(1, length)) / w
        case .height: scale = Double(max(1, length)) / h
        case .percent: scale = Double(max(1, percent)) / 100
        case .fit: scale = min(Double(max(1, boxWidth)) / w, Double(max(1, boxHeight)) / h)
        }
        if !enlarge { scale = min(scale, 1) }
        return CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
    }
}

/// What resized images are saved as.
enum ResizeFormat: String, CaseIterable, Sendable {
    case original, jpeg, png, heic

    var title: String {
        switch self {
        case .original: "Original"
        case .jpeg: "JPEG"
        case .png: "PNG"
        case .heic: "HEIC"
        }
    }

    /// The type `url` is written as, or nil when it can't be resized (GIFs, animated PNGs…).
    func outputType(for url: URL) -> UTType? {
        guard let own = ImageWriter.outputType(for: url) else { return nil }
        switch self {
        case .original: return own
        case .jpeg: return .jpeg
        case .png: return .png
        case .heic: return .heic
        }
    }

    /// Whether the quality setting applies to images saved as `type`.
    static func isLossy(_ type: UTType) -> Bool {
        !type.conforms(to: .png) && !type.conforms(to: .tiff) && !type.conforms(to: .bmp)
    }
}

/// Resizes a batch of images. Runs off the main thread.
/// - Resampling is Lanczos (Accelerate's high-quality filter) in linear light, so fine detail and
///   edges keep their brightness instead of darkening as they do when resampling gamma-encoded values.
/// - JPEG is encoded with jpegli at the chosen quality; HEIC with ImageIO at that quality; PNG, TIFF
///   and BMP losslessly. The EXIF orientation is kept, and the EXIF size updated.
/// - An image that keeps its own size in its own format isn't re-encoded: a JPEG is rewritten
///   losslessly (metadata kept or removed as asked), anything else copied as it is.
/// - HDR gain maps are dropped, so HDR photos are saved as standard (SDR) images.
struct ImageResizeJob: Sendable {
    typealias Item = ImageWriter.Item

    enum Outcome: Sendable {
        /// `size` is the new size as displayed.
        case resized(size: CGSize, bytes: Int64)
        /// Already the size asked for, so saved without re-encoding.
        case unchanged(bytes: Int64)
        case failed
    }

    let items: [Item]
    let spec: ResizeSpec
    /// 1–100, for JPEG and HEIC.
    let quality: Int
    let keepMetadata: Bool

    func run(progress: @escaping @Sendable (Double) -> Void) async -> [Outcome] {
        await ImageWriter.runAll(items.count, failed: Outcome.failed, progress: progress) { resize(items[$0]) }
    }

    func resize(_ item: Item) -> Outcome {
        guard let data = try? Data(contentsOf: item.source),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return .failed }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        guard let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return .failed }
        let orientation = (props[kCGImagePropertyOrientation] as? Int).flatMap { (1...8).contains($0) ? $0 : nil } ?? 1
        let turned = ImageTransform(exifOrientation: orientation)
        let stored = CGSize(width: width, height: height)
        // The stored pixels are resized and keep their orientation tag.
        let target = turned.inverse.size(spec.size(for: turned.size(stored)))
        let sourceType = UTType(filenameExtension: item.source.pathExtension)
        let sourceIsJPEG = sourceType?.conforms(to: .jpeg) == true

        if target == stored, sourceType?.conforms(to: item.type) == true {
            var output = data
            if sourceIsJPEG, var jpeg = JPEGCoefficientReader.read(data) {
                jpeg.markers = ImageWriter.jpegMarkers(jpeg.markers, data: data, reencoded: false, keepMetadata: keepMetadata,
                                                       width: width, height: height, upright: false)
                output = ImageWriter.smallerOfBothModes(jpeg)
            }
            guard ImageWriter.save(output, to: item.destination) else { return .failed }
            return .unchanged(bytes: Int64(output.count))
        }

        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil),
              let scaled = Self.scaled(image, width: Int(target.width), height: Int(target.height),
                                       deep: !ResizeFormat.isLossy(item.type) && image.bitsPerComponent > 8),
              let output = ImageWriter.encode(scaled, as: item.type, data: data, props: props, sourceIsJPEG: sourceIsJPEG,
                                              keepMetadata: keepMetadata, upright: false, quality: quality),
              !output.isEmpty, ImageWriter.save(output, to: item.destination) else { return .failed }
        return .resized(size: turned.size(target), bytes: Int64(output.count))
    }

    /// `image` at `width` × `height`, resampled with Lanczos in linear light (16 bits per channel),
    /// then returned in the image's own colour space: 8 bits per channel, or 16 with `deep`.
    static func scaled(_ image: CGImage, width: Int, height: Int, deep: Bool) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        var space = CGColorSpace(name: CGColorSpace.sRGB)!
        if let own = image.colorSpace, own.model == .rgb, own.supportsOutput, !CGColorSpaceUsesITUR_2100TF(own) {
            space = own
        } else if let own = image.colorSpace, CGColorSpaceUsesITUR_2100TF(own) {
            space = CGColorSpace(name: CGColorSpace.displayP3)!
        }
        let linear = CGColorSpaceCreateLinearized(space) ?? CGColorSpace(name: CGColorSpace.linearSRGB)!
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let alpha = (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        let wide = alpha | CGBitmapInfo.byteOrder16Little.rawValue

        guard let from = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 16,
                                   bytesPerRow: 0, space: linear, bitmapInfo: wide),
              let to = CGContext(data: nil, width: width, height: height, bitsPerComponent: 16,
                                 bytesPerRow: 0, space: linear, bitmapInfo: wide),
              let fromData = from.data, let toData = to.data else { return nil }
        from.interpolationQuality = .none
        from.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var src = vImage_Buffer(data: fromData, height: vImagePixelCount(image.height), width: vImagePixelCount(image.width),
                                rowBytes: from.bytesPerRow)
        var dst = vImage_Buffer(data: toData, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                rowBytes: to.bytesPerRow)
        // Every channel is filtered alike, so the channel order vImage assumes doesn't matter.
        guard vImageScale_ARGB16U(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError,
              let resampled = to.makeImage() else { return nil }

        let bits = deep ? 16 : 8
        guard let out = CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0,
                                  space: space, bitmapInfo: deep ? wide : alpha) else { return nil }
        out.interpolationQuality = .none
        out.draw(resampled, in: CGRect(x: 0, y: 0, width: width, height: height))
        return out.makeImage()
    }
}
