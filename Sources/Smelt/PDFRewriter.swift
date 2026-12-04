import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Writes a new PDF from a parsed one, object by object.
///
/// Everything is carried over losslessly: JPEG and JPEG 2000 data byte for byte, every other stream
/// decoded and Flate-compressed again. Only images shown above the target DPI are re-encoded, and only
/// when that makes them clearly smaller. Small objects are packed into compressed object streams with a
/// cross-reference stream (PDF 1.5+), which is where much of the structural saving comes from.
final class PDFRewriter {
    private let document: CGPDFDocument
    /// Images shown above this density are downscaled to it.
    private let targetDPI: Double
    /// Lowest density each image is shown at, keyed by its stream.
    private let imageDPI: [UInt: Double]
    /// Pages to swap for a rebuilt page (MRC), keyed by the original page dictionary.
    private let pageReplacements: [UInt: CGPDFPage]
    /// JPEG quality (1–100) for re-encoded images.
    private let jpegQuality: Int

    private enum Pending {
        case dictionary(CGPDFDictionaryRef)
        case stream(CGPDFStreamRef)
        case replacedPage(original: CGPDFDictionaryRef, replacement: CGPDFPage)
    }

    private enum XRef {
        case offset(Int)
        case packed(stream: Int, index: Int)
    }

    private var numbers: [UInt: Int] = [:]
    private var pending: [(Int, Pending)] = []
    private var nextNumber = 1
    private var output = Data()
    private var xref: [Int: XRef] = [:]
    private var packable: [(number: Int, body: Data)] = []

    init(document: CGPDFDocument, targetDPI: Double, imageDPI: [UInt: Double],
         pageReplacements: [UInt: CGPDFPage] = [:], jpegQuality: Int = 70) {
        self.document = document
        self.targetDPI = targetDPI
        self.imageDPI = imageDPI
        self.pageReplacements = pageReplacements
        self.jpegQuality = jpegQuality
    }

    func write(to url: URL) throws {
        guard let catalog = document.catalog else { throw CocoaError(.fileReadCorruptFile) }
        output.append(contentsOf: Array("%PDF-1.7\n%".utf8) + [0xE2, 0xE3, 0xCF, 0xD3, 0x0A])
        let root = reference(dictionary: catalog)
        let info = document.info.map { reference(dictionary: $0) }

        var index = 0
        while index < pending.count {
            let (number, item) = pending[index]
            index += 1
            switch item {
            case .dictionary(let dict):
                var body = Data()
                writeDictionary(dict, into: &body)
                packable.append((number, body))
            case .replacedPage(let original, let replacement):
                var body = Data()
                writeReplacedPage(original, with: replacement, into: &body)
                packable.append((number, body))
            case .stream(let stream):
                writeStreamObject(number, stream)
            }
        }
        writeObjectStreams()
        writeCrossReference(root: root, info: info)
        try output.write(to: url)
    }

    // MARK: Object numbering

    private func reference(dictionary: CGPDFDictionaryRef) -> Int {
        let key = PDFIdentity.of(dictionary)
        if let number = numbers[key] { return number }
        let number = allocate()
        numbers[key] = number
        if let replacement = pageReplacements[key] {
            pending.append((number, .replacedPage(original: dictionary, replacement: replacement)))
        } else {
            pending.append((number, .dictionary(dictionary)))
        }
        return number
    }

    private func reference(stream: CGPDFStreamRef) -> Int {
        let key = PDFIdentity.of(stream)
        if let number = numbers[key] { return number }
        let number = allocate()
        numbers[key] = number
        pending.append((number, .stream(stream)))
        return number
    }

    private func allocate() -> Int {
        defer { nextNumber += 1 }
        return nextNumber
    }

    // MARK: Values

    private func writeValue(_ object: CGPDFObjectRef, into out: inout Data) {
        switch CGPDFObjectGetType(object) {
        case .null:
            out.append(token: "null")
        case .boolean:
            var value: CGPDFBoolean = 0
            CGPDFObjectGetValue(object, .boolean, &value)
            out.append(token: value != 0 ? "true" : "false")
        case .integer:
            var value: CGPDFInteger = 0
            CGPDFObjectGetValue(object, .integer, &value)
            out.append(token: String(value))
        case .real:
            var value: CGPDFReal = 0
            CGPDFObjectGetValue(object, .real, &value)
            out.append(token: Self.format(value))
        case .name:
            var value: UnsafePointer<CChar>?
            CGPDFObjectGetValue(object, .name, &value)
            out.append(name: value.map { String(cString: $0) } ?? "")
        case .string:
            var value: CGPDFStringRef?
            CGPDFObjectGetValue(object, .string, &value)
            out.append(hexString: value)
        case .array:
            var value: CGPDFArrayRef?
            CGPDFObjectGetValue(object, .array, &value)
            if let value { writeArray(value, into: &out) } else { out.append(token: "[]") }
        case .dictionary:
            var value: CGPDFDictionaryRef?
            CGPDFObjectGetValue(object, .dictionary, &value)
            if let value { out.append(token: "\(reference(dictionary: value)) 0 R") } else { out.append(token: "null") }
        case .stream:
            var value: CGPDFStreamRef?
            CGPDFObjectGetValue(object, .stream, &value)
            if let value { out.append(token: "\(reference(stream: value)) 0 R") } else { out.append(token: "null") }
        @unknown default:
            out.append(token: "null")
        }
    }

    private func writeArray(_ array: CGPDFArrayRef, into out: inout Data) {
        out.append(token: "[")
        for i in 0..<CGPDFArrayGetCount(array) {
            var object: CGPDFObjectRef?
            if CGPDFArrayGetObject(array, i, &object), let object { writeValue(object, into: &out) } else { out.append(token: "null") }
        }
        out.append(token: "]")
    }

    private func entries(of dict: CGPDFDictionaryRef) -> [(String, CGPDFObjectRef)] {
        var result: [(String, CGPDFObjectRef)] = []
        CGPDFDictionaryApplyBlock(dict, { key, object, _ in
            result.append((String(cString: key), object))
            return true
        }, nil)
        return result
    }

    private func writeDictionary(_ dict: CGPDFDictionaryRef, skipping: Set<String> = [],
                                 extra: [(String, (inout Data) -> Void)] = [], into out: inout Data) {
        out.append(token: "<<")
        for (key, object) in entries(of: dict) where !skipping.contains(key) {
            out.append(name: key)
            writeValue(object, into: &out)
        }
        for (key, write) in extra {
            out.append(name: key)
            write(&out)
        }
        out.append(token: ">>")
    }

    /// The original page with its content, resources and boxes taken from the rebuilt page.
    private func writeReplacedPage(_ original: CGPDFDictionaryRef, with replacement: CGPDFPage, into out: inout Data) {
        let box = replacement.getBoxRect(.mediaBox)
        var extra: [(String, (inout Data) -> Void)] = [
            ("MediaBox", { $0.append(token: "[0 0 \(Self.format(box.width)) \(Self.format(box.height))]") }),
            ("Rotate", { $0.append(token: "0") }),
        ]
        if let pageDict = replacement.dictionary {
            for key in ["Contents", "Resources"] {
                var object: CGPDFObjectRef?
                if CGPDFDictionaryGetObject(pageDict, key, &object), let object {
                    extra.append((key, { [unowned self] out in writeValue(object, into: &out) }))
                }
            }
        }
        writeDictionary(original, skipping: ["Contents", "Resources", "MediaBox", "CropBox", "BleedBox", "TrimBox", "ArtBox", "Rotate"],
                        extra: extra, into: &out)
    }

    // MARK: Streams

    private static let streamKeysToDrop: Set<String> = ["Length", "Filter", "DecodeParms", "DL", "F", "FFilter", "FDecodeParms"]

    private func writeStreamObject(_ number: Int, _ stream: CGPDFStreamRef) {
        guard let dict = CGPDFStreamGetDictionary(stream) else { return }
        var format = CGPDFDataFormat.raw
        guard let decoded = CGPDFStreamCopyData(stream, &format) as Data? else { return }

        var payload: Data
        var filter: String?
        var skipping = Self.streamKeysToDrop
        var extra: [(String, (inout Data) -> Void)] = []

        if let smaller = smallerImage(stream: stream, dict: dict, data: decoded, format: format) {
            payload = smaller.data
            filter = smaller.filter
            skipping.formUnion(["Width", "Height", "BitsPerComponent"])
            extra.append(("Width", { $0.append(token: String(smaller.width)) }))
            extra.append(("Height", { $0.append(token: String(smaller.height)) }))
            extra.append(("BitsPerComponent", { $0.append(token: "8") }))
            if let colorSpace = smaller.colorSpace {
                skipping.insert("ColorSpace")
                extra.append(("ColorSpace", { $0.append(name: colorSpace) }))
            }
        } else {
            switch format {
            case .jpegEncoded:
                payload = decoded
                filter = "DCTDecode"
                // Keep a lone DCT filter's parameters (e.g. ColorTransform).
                if Self.filterNames(dict) == ["DCTDecode"] {
                    var parms: CGPDFObjectRef?
                    if CGPDFDictionaryGetObject(dict, "DecodeParms", &parms), let parms {
                        extra.append(("DecodeParms", { [unowned self] out in writeValue(parms, into: &out) }))
                    }
                }
            case .JPEG2000:
                payload = decoded
                filter = "JPXDecode"
            default:
                payload = decoded.count > 32 ? Deflate.zlib(decoded) : decoded
                filter = decoded.count > 32 ? "FlateDecode" : nil
                // Uncompressed images usually pack much tighter with PNG-style row prediction (still lossless).
                if let layout = Self.rawImageLayout(dict, dataCount: decoded.count) {
                    let predicted = Deflate.zlib(PNGPredictor.encode(decoded, rowBytes: layout.rowBytes, bytesPerPixel: layout.bytesPerPixel))
                    if predicted.count < payload.count {
                        payload = predicted
                        filter = "FlateDecode"
                        let parms = "<</Predictor 15/Colors \(layout.colors)/BitsPerComponent \(layout.bitsPerComponent)/Columns \(layout.columns)>>"
                        extra.append(("DecodeParms", { $0.append(token: parms) }))
                    }
                }
            }
        }

        if let filter { extra.append(("Filter", { $0.append(name: filter) })) }
        let length = payload.count
        extra.append(("Length", { $0.append(token: String(length)) }))

        xref[number] = .offset(output.count)
        output.append(token: "\(number) 0 obj")
        writeDictionary(dict, skipping: skipping, extra: extra, into: &output)
        output.append(contentsOf: Array("\nstream\n".utf8))
        output.append(payload)
        output.append(contentsOf: Array("\nendstream\nendobj\n".utf8))
    }

    /// Row layout of an uncompressed image stream, if it can be worked out exactly.
    private static func rawImageLayout(_ dict: CGPDFDictionaryRef, dataCount: Int)
        -> (colors: Int, bitsPerComponent: Int, columns: Int, rowBytes: Int, bytesPerPixel: Int)? {
        var subtype: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype, String(cString: subtype) == "Image" else { return nil }
        var width: CGPDFInteger = 0, height: CGPDFInteger = 0
        CGPDFDictionaryGetInteger(dict, "Width", &width)
        CGPDFDictionaryGetInteger(dict, "Height", &height)
        guard width > 0, height > 0 else { return nil }
        var colors = 0, bpc = 0
        var flag: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(dict, "ImageMask", &flag), flag != 0 {
            colors = 1; bpc = 1
        } else {
            var b: CGPDFInteger = 0
            guard CGPDFDictionaryGetInteger(dict, "BitsPerComponent", &b) else { return nil }
            bpc = Int(b)
            var name: UnsafePointer<CChar>?
            var array: CGPDFArrayRef?
            if CGPDFDictionaryGetName(dict, "ColorSpace", &name), let name {
                switch String(cString: name) {
                case "DeviceGray", "CalGray": colors = 1
                case "DeviceRGB", "CalRGB": colors = 3
                case "DeviceCMYK": colors = 4
                default: return nil
                }
            } else if CGPDFDictionaryGetArray(dict, "ColorSpace", &array), let array {
                var family: UnsafePointer<CChar>?
                guard CGPDFArrayGetName(array, 0, &family), let family else { return nil }
                switch String(cString: family) {
                case "Indexed", "Separation", "CalGray": colors = 1
                case "CalRGB", "Lab": colors = 3
                case "ICCBased":
                    var profile: CGPDFStreamRef?
                    var n: CGPDFInteger = 0
                    guard CGPDFArrayGetStream(array, 1, &profile), let profile, let pd = CGPDFStreamGetDictionary(profile),
                          CGPDFDictionaryGetInteger(pd, "N", &n) else { return nil }
                    colors = Int(n)
                case "DeviceN":
                    var names: CGPDFArrayRef?
                    guard CGPDFArrayGetArray(array, 1, &names), let names else { return nil }
                    colors = CGPDFArrayGetCount(names)
                default: return nil
                }
            } else {
                return nil
            }
        }
        guard [1, 2, 4, 8, 16].contains(bpc), colors > 0 else { return nil }
        let rowBytes = (Int(width) * colors * bpc + 7) / 8
        guard rowBytes * Int(height) == dataCount else { return nil }
        return (colors, bpc, Int(width), rowBytes, max(1, colors * bpc / 8))
    }

    private static func filterNames(_ dict: CGPDFDictionaryRef) -> [String] {
        var name: UnsafePointer<CChar>?
        if CGPDFDictionaryGetName(dict, "Filter", &name), let name { return [String(cString: name)] }
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, "Filter", &array), let array else { return [] }
        return (0..<CGPDFArrayGetCount(array)).compactMap { i in
            var n: UnsafePointer<CChar>?
            return CGPDFArrayGetName(array, i, &n) ? n.map { String(cString: $0) } : nil
        }
    }

    // MARK: Image re-encoding

    private struct ReencodedImage {
        let data: Data
        let filter: String
        let width: Int
        let height: Int
        /// Set when the original colour space has to change (e.g. JPEG 2000 without one).
        let colorSpace: String?
    }

    /// A smaller copy of an image, or nil to keep the original bytes. Images shown above the target DPI are
    /// downscaled; JPEGs stored at a much finer quality than needed are re-encoded at their size. Either way
    /// the result must be clearly smaller than the original.
    private func smallerImage(stream: CGPDFStreamRef, dict: CGPDFDictionaryRef, data: Data, format: CGPDFDataFormat) -> ReencodedImage? {
        let scale: Double
        if let dpi = imageDPI[PDFIdentity.of(stream)], dpi > targetDPI * 1.05 {
            scale = targetDPI / dpi
        } else if format == .jpegEncoded, let sourceTable = JPEGEncoder.lumaTableAverage(of: data),
                  sourceTable < JPEGEncoder.lumaTableAverage(quality: jpegQuality) * 0.8 {
            scale = 1
        } else {
            return nil
        }
        var subtype: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype, String(cString: subtype) == "Image" else { return nil }

        // Only plain 8-bit grey or RGB images; masks, CMYK, indexed colour and custom decoding stay untouched.
        var flag: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(dict, "ImageMask", &flag), flag != 0 { return nil }
        var object: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(dict, "Decode", &object) { return nil }
        var maskArray: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dict, "Mask", &maskArray) { return nil }
        var smaskInData: CGPDFInteger = 0
        if CGPDFDictionaryGetInteger(dict, "SMaskInData", &smaskInData), smaskInData != 0 { return nil }

        var width: CGPDFInteger = 0, height: CGPDFInteger = 0
        CGPDFDictionaryGetInteger(dict, "Width", &width)
        CGPDFDictionaryGetInteger(dict, "Height", &height)
        guard width > 0, height > 0 else { return nil }

        let components: Int
        var setColorSpace: String?
        switch Self.componentCount(dict) {
        case .some(let n) where n == 1 || n == 3:
            components = n
        case .some:
            return nil
        case .none:
            // JPEG 2000 may leave the colour space to the image itself.
            guard format == .JPEG2000 else { return nil }
            components = 0
        }

        let image: CGImage?
        switch format {
        case .jpegEncoded, .JPEG2000:
            image = CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        default:
            var bpc: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(dict, "BitsPerComponent", &bpc)
            guard bpc == 8, data.count >= Int(width * height) * components else { return nil }
            image = Self.rawImage(data, width: Int(width), height: Int(height), components: components)
        }
        guard let image else { return nil }
        let outComponents = components == 0 ? (image.colorSpace?.numberOfComponents == 1 ? 1 : 3) : components
        if components == 0 { setColorSpace = outComponents == 1 ? "DeviceGray" : "DeviceRGB" }

        let newWidth = max(1, Int((Double(image.width) * scale).rounded()))
        let newHeight = max(1, Int((Double(image.height) * scale).rounded()))
        guard let pixels = scale < 1 ? Self.resample(image, width: newWidth, height: newHeight, components: outComponents) : image
        else { return nil }

        // Lossy sources become JPEG; lossless ones keep whichever of JPEG and Flate is smaller.
        var candidates: [(Data, String)] = []
        if let jpeg = JPEGEncoder.encode(pixels, quality: jpegQuality, grayscale: outComponents == 1) {
            candidates.append((jpeg, "DCTDecode"))
        }
        if format == .raw {
            let packed = Self.pack(pixels, width: newWidth, height: newHeight, components: outComponents)
            candidates.append((Deflate.zlib(packed), "FlateDecode"))
        }
        guard let best = candidates.min(by: { $0.0.count < $1.0.count }) else { return nil }

        var originalLength: CGPDFInteger = 0
        CGPDFDictionaryGetInteger(dict, "Length", &originalLength)
        let original = format == .raw ? Int(originalLength) : data.count
        guard original > 0, best.0.count < original * 9 / 10 else { return nil }
        return ReencodedImage(data: best.0, filter: best.1, width: newWidth, height: newHeight, colorSpace: setColorSpace)
    }

    /// Colour components of the image's colour space: 1 grey, 3 RGB, 4 CMYK; nil if absent or unusual.
    private static func componentCount(_ dict: CGPDFDictionaryRef) -> Int? {
        var name: UnsafePointer<CChar>?
        if CGPDFDictionaryGetName(dict, "ColorSpace", &name), let name {
            switch String(cString: name) {
            case "DeviceGray", "CalGray": return 1
            case "DeviceRGB", "CalRGB": return 3
            case "DeviceCMYK": return 4
            default: return -1
            }
        }
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, "ColorSpace", &array), let array else { return nil }
        var family: UnsafePointer<CChar>?
        guard CGPDFArrayGetName(array, 0, &family), let family else { return -1 }
        switch String(cString: family) {
        case "ICCBased":
            var profile: CGPDFStreamRef?
            guard CGPDFArrayGetStream(array, 1, &profile), let profile, let pd = CGPDFStreamGetDictionary(profile) else { return -1 }
            var n: CGPDFInteger = 0
            return CGPDFDictionaryGetInteger(pd, "N", &n) ? Int(n) : -1
        case "CalGray": return 1
        case "CalRGB": return 3
        default: return -1 // Indexed, Separation, DeviceN, Lab…
        }
    }

    private static func rawImage(_ data: Data, width: Int, height: Int, components: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let space = components == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8 * components,
                       bytesPerRow: width * components, space: space, bitmapInfo: CGBitmapInfo(rawValue: 0),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Downscales without colour conversion (the context uses the image's own colour space family),
    /// so the PDF's original colour space still describes the pixels.
    private static func resample(_ image: CGImage, width: Int, height: Int, components: Int) -> CGImage? {
        let space: CGColorSpace
        if let own = image.colorSpace, own.numberOfComponents == components, own.model == (components == 1 ? .monochrome : .rgb) {
            space = own
        } else {
            space = components == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        }
        let info = components == 1 ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: info) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// Tightly packed grey or RGB bytes, as a raw PDF image expects.
    private static func pack(_ image: CGImage, width: Int, height: Int, components: Int) -> Data {
        guard let provider = image.dataProvider, let source = provider.data as Data? else { return Data() }
        let rowBytes = image.bytesPerRow, pixelBytes = image.bitsPerPixel / 8
        var out = Data(capacity: width * height * components)
        source.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let base = raw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                for x in 0..<width {
                    let p = y * rowBytes + x * pixelBytes
                    for c in 0..<components { out.append(base[p + c]) }
                }
            }
        }
        return out
    }

    // MARK: Object streams and cross-reference stream

    private func writeObjectStreams() {
        let chunkSize = 200
        var start = 0
        while start < packable.count {
            let chunk = packable[start..<min(start + chunkSize, packable.count)]
            start += chunkSize
            let streamNumber = allocate()
            var header = Data(), bodies = Data()
            for (i, item) in chunk.enumerated() {
                header.append(contentsOf: Array("\(item.number) \(bodies.count) ".utf8))
                bodies.append(item.body)
                bodies.append(0x0A)
                xref[item.number] = .packed(stream: streamNumber, index: i)
            }
            header.append(0x0A)
            let compressed = Deflate.zlib(header + bodies)
            xref[streamNumber] = .offset(output.count)
            output.append(contentsOf: Array("\(streamNumber) 0 obj\n<</Type/ObjStm/N \(chunk.count)/First \(header.count)/Filter/FlateDecode/Length \(compressed.count)>>\nstream\n".utf8))
            output.append(compressed)
            output.append(contentsOf: Array("\nendstream\nendobj\n".utf8))
        }
    }

    private func writeCrossReference(root: Int, info: Int?) {
        let number = allocate()
        let size = number + 1
        xref[number] = .offset(output.count)
        var rows = Data(capacity: size * 7)
        func row(_ type: UInt8, _ field2: Int, _ field3: Int) {
            rows.append(type)
            rows.append(contentsOf: [UInt8((field2 >> 24) & 0xFF), UInt8((field2 >> 16) & 0xFF), UInt8((field2 >> 8) & 0xFF), UInt8(field2 & 0xFF)])
            rows.append(contentsOf: [UInt8((field3 >> 8) & 0xFF), UInt8(field3 & 0xFF)])
        }
        for n in 0..<size {
            switch xref[n] {
            case .offset(let offset)?: row(1, offset, 0)
            case .packed(let stream, let index)?: row(2, stream, index)
            case nil: row(0, 0, n == 0 ? 0xFFFF : 0)
            }
        }
        let compressed = Deflate.zlib(rows)
        let id = (0..<16).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined()
        let start = output.count
        var dict = "<</Type/XRef/Size \(size)/W[1 4 2]/Root \(root) 0 R"
        if let info { dict += "/Info \(info) 0 R" }
        dict += "/ID[<\(id)><\(id)>]/Filter/FlateDecode/Length \(compressed.count)>>"
        output.append(contentsOf: Array("\(number) 0 obj\n\(dict)\nstream\n".utf8))
        output.append(compressed)
        output.append(contentsOf: Array("\nendstream\nendobj\nstartxref\n\(start)\n%%EOF\n".utf8))
    }

    // MARK: Formatting

    static func format(_ value: CGFloat) -> String {
        if abs(value) < 0.000_001 { return "0" }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        var text = String(format: "%.6f", Double(value))
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
}

private extension Data {
    /// Appends a token, separated from the previous one by a space when needed.
    mutating func append(token: String) {
        if let last, !Self.isDelimiter(last), let first = token.utf8.first, !Self.isDelimiter(first) {
            append(0x20)
        }
        append(contentsOf: Array(token.utf8))
    }

    mutating func append(name: String) {
        var text = "/"
        for byte in name.utf8 {
            let special: Set<UInt8> = Set("#()<>[]{}/%".utf8)
            if byte < 0x21 || byte > 0x7E || special.contains(byte) {
                text += String(format: "#%02X", byte)
            } else {
                text += String(UnicodeScalar(byte))
            }
        }
        append(contentsOf: Array(text.utf8))
    }

    mutating func append(hexString string: CGPDFStringRef?) {
        append(0x3C)
        if let string, let bytes = CGPDFStringGetBytePtr(string) {
            let hex = Array("0123456789ABCDEF".utf8)
            for i in 0..<CGPDFStringGetLength(string) {
                append(hex[Int(bytes[i] >> 4)])
                append(hex[Int(bytes[i] & 0x0F)])
            }
        }
        append(0x3E)
    }

    /// PDF delimiters and whitespace, after or before which no separating space is needed.
    static func isDelimiter(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x20, 0x0A, 0x0D, 0x09, 0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25: true
        default: false
        }
    }
}

/// Stable identity of a parsed PDF object: the same object always comes back as the same reference.
enum PDFIdentity {
    static func of(_ dictionary: CGPDFDictionaryRef) -> UInt { unsafeBitCast(dictionary, to: UInt.self) }
    static func of(_ stream: CGPDFStreamRef) -> UInt { unsafeBitCast(stream, to: UInt.self) }
}

/// PNG row filters (PDF Predictor 15): each row picks whichever of None, Sub, Up, Average and Paeth
/// leaves the smallest differences, which Deflate then compresses far better.
enum PNGPredictor {
    static func encode(_ data: Data, rowBytes: Int, bytesPerPixel bpp: Int) -> Data {
        let rows = data.count / rowBytes
        var out = Data(count: rows * (rowBytes + 1))
        data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                let s = src.bindMemory(to: UInt8.self), d = dst.bindMemory(to: UInt8.self)
                var candidate = [[UInt8]](repeating: [UInt8](repeating: 0, count: rowBytes), count: 5)
                for y in 0..<rows {
                    let row = y * rowBytes, prev = row - rowBytes
                    var best = 0, bestScore = Int.max
                    for type in 0..<5 {
                        var score = 0
                        for x in 0..<rowBytes {
                            let raw = Int(s[row + x])
                            let left = x >= bpp ? Int(s[row + x - bpp]) : 0
                            let up = y > 0 ? Int(s[prev + x]) : 0
                            let upLeft = (y > 0 && x >= bpp) ? Int(s[prev + x - bpp]) : 0
                            let predictor: Int
                            switch type {
                            case 1: predictor = left
                            case 2: predictor = up
                            case 3: predictor = (left + up) / 2
                            case 4:
                                let p = left + up - upLeft
                                let pa = abs(p - left), pb = abs(p - up), pc = abs(p - upLeft)
                                predictor = (pa <= pb && pa <= pc) ? left : (pb <= pc ? up : upLeft)
                            default: predictor = 0
                            }
                            let value = UInt8(truncatingIfNeeded: raw - predictor)
                            candidate[type][x] = value
                            score += value < 128 ? Int(value) : 256 - Int(value)
                        }
                        if score < bestScore { bestScore = score; best = type }
                    }
                    let o = y * (rowBytes + 1)
                    d[o] = UInt8(best)
                    for x in 0..<rowBytes { d[o + 1 + x] = candidate[best][x] }
                }
            }
        }
        return out
    }
}

/// zlib-wrapped DEFLATE, as PDF's FlateDecode expects.
enum Deflate {
    static func zlib(_ data: Data) -> Data {
        let deflated = (try? (data as NSData).compressed(using: .zlib) as Data) ?? Data()
        var out = Data([0x78, 0x9C])
        out.append(deflated)
        var a: UInt32 = 1, b: UInt32 = 0
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var index = 0
            let bytes = raw.bindMemory(to: UInt8.self)
            while index < bytes.count {
                let end = Swift.min(index + 5552, bytes.count)
                while index < end {
                    a += UInt32(bytes[index]); b += a
                    index += 1
                }
                a %= 65521; b %= 65521
            }
        }
        let adler = (b << 16) | a
        out.append(contentsOf: [UInt8(adler >> 24), UInt8((adler >> 16) & 0xFF), UInt8((adler >> 8) & 0xFF), UInt8(adler & 0xFF)])
        return out
    }
}
