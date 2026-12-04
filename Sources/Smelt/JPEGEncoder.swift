import Foundation
import CoreGraphics

/// Baseline JPEG encoder tuned for size: 4:2:0 chroma, Huffman tables optimised for each image, no restart
/// markers. Apple's encoder uses generic Huffman tables and only exposes a quality number, which makes its
/// files noticeably larger at the same visual quality.
enum JPEGEncoder {
    /// Encodes an image as JPEG. `quality` is 1–100 on the usual libjpeg scale.
    static func encode(_ image: CGImage, quality: Int, grayscale: Bool = false) -> Data? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, width < 65_536, height < 65_536 else { return nil }
        guard let rgb = pixels(of: image, grayscale: grayscale) else { return nil }
        let components = grayscale ? 1 : 3

        // Colour planes, with chroma subsampled 2×2.
        var planes: [Plane] = []
        if grayscale {
            planes.append(Plane(width: width, height: height, samples: rgb.map { Float($0) - 128 }))
        } else {
            var y = [Float](repeating: 0, count: width * height)
            var cb = y, cr = y
            for i in 0..<(width * height) {
                let r = Float(rgb[i * 3]), g = Float(rgb[i * 3 + 1]), b = Float(rgb[i * 3 + 2])
                y[i] = 0.299 * r + 0.587 * g + 0.114 * b - 128
                cb[i] = -0.168_736 * r - 0.331_264 * g + 0.5 * b
                cr[i] = 0.5 * r - 0.418_688 * g - 0.081_312 * b
            }
            planes.append(Plane(width: width, height: height, samples: y))
            planes.append(Plane(width: width, height: height, samples: cb).halved())
            planes.append(Plane(width: width, height: height, samples: cr).halved())
        }

        let luma = scaledTable(baseLuma, quality: quality)
        let chroma = scaledTable(baseChroma, quality: quality)

        // Quantised blocks in scan order (MCU by MCU), so both Huffman passes see the same sequence.
        let mcuSize = grayscale ? 8 : 16
        let mcusX = (width + mcuSize - 1) / mcuSize, mcusY = (height + mcuSize - 1) / mcuSize
        var blocks: [(component: Int, coefficients: [Int32])] = []
        blocks.reserveCapacity(mcusX * mcusY * (grayscale ? 1 : 6))
        for my in 0..<mcusY {
            for mx in 0..<mcusX {
                if grayscale {
                    blocks.append((0, quantise(planes[0].block(x: mx * 8, y: my * 8), luma)))
                } else {
                    for by in 0..<2 {
                        for bx in 0..<2 {
                            blocks.append((0, quantise(planes[0].block(x: mx * 16 + bx * 8, y: my * 16 + by * 8), luma)))
                        }
                    }
                    blocks.append((1, quantise(planes[1].block(x: mx * 8, y: my * 8), chroma)))
                    blocks.append((2, quantise(planes[2].block(x: mx * 8, y: my * 8), chroma)))
                }
            }
        }

        // Pass 1: symbol frequencies → optimal Huffman tables (luma tables 0, chroma tables 1).
        var dcFreq = [[Int]](repeating: [Int](repeating: 0, count: 257), count: 2)
        var acFreq = dcFreq
        var previousDC = [Int32](repeating: 0, count: components)
        for (component, coefficients) in blocks {
            let table = component == 0 ? 0 : 1
            let diff = coefficients[0] - previousDC[component]
            previousDC[component] = coefficients[0]
            dcFreq[table][Int(magnitudeCategory(diff))] += 1
            forEachACSymbol(coefficients) { symbol, _, _ in acFreq[table][Int(symbol)] += 1 }
        }
        let tableCount = grayscale ? 1 : 2
        var dcTables: [HuffmanTable] = [], acTables: [HuffmanTable] = []
        for t in 0..<tableCount {
            dcTables.append(HuffmanTable(frequencies: dcFreq[t]))
            acTables.append(HuffmanTable(frequencies: acFreq[t]))
        }

        // Headers.
        var out = Data()
        out.append(contentsOf: [0xFF, 0xD8])                              // SOI
        out.append(contentsOf: [0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00,
                                0x00, 0x01, 0x00, 0x01, 0x00, 0x00])        // APP0 JFIF
        for (id, table) in [luma, chroma].prefix(tableCount).enumerated() {   // DQT, zig-zag order
            out.append(contentsOf: [0xFF, 0xDB, 0x00, 0x43, UInt8(id)])
            out.append(contentsOf: zigzag.map { UInt8(table[$0]) })
        }
        let sofLength = 8 + 3 * components                                  // SOF0
        out.append(contentsOf: [0xFF, 0xC0, UInt8(sofLength >> 8), UInt8(sofLength & 0xFF), 8,
                                UInt8(height >> 8), UInt8(height & 0xFF), UInt8(width >> 8), UInt8(width & 0xFF),
                                UInt8(components)])
        if grayscale {
            out.append(contentsOf: [1, 0x11, 0])
        } else {
            out.append(contentsOf: [1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1])
        }
        for t in 0..<tableCount {                                           // DHT
            dcTables[t].appendSegment(to: &out, tableClass: 0, id: t)
            acTables[t].appendSegment(to: &out, tableClass: 1, id: t)
        }
        let sosLength = 6 + 2 * components                                  // SOS
        out.append(contentsOf: [0xFF, 0xDA, UInt8(sosLength >> 8), UInt8(sosLength & 0xFF), UInt8(components)])
        if grayscale {
            out.append(contentsOf: [1, 0x00])
        } else {
            out.append(contentsOf: [1, 0x00, 2, 0x11, 3, 0x11])
        }
        out.append(contentsOf: [0, 63, 0])

        // Pass 2: entropy-coded data.
        var writer = BitWriter()
        previousDC = [Int32](repeating: 0, count: components)
        for (component, coefficients) in blocks {
            let table = component == 0 ? 0 : 1
            let diff = coefficients[0] - previousDC[component]
            previousDC[component] = coefficients[0]
            let category = magnitudeCategory(diff)
            dcTables[table].write(Int(category), to: &writer)
            writer.write(bits: extraBits(diff, category), count: Int(category))
            forEachACSymbol(coefficients) { symbol, value, size in
                acTables[table].write(Int(symbol), to: &writer)
                if size > 0 { writer.write(bits: extraBits(value, size), count: Int(size)) }
            }
        }
        writer.flush()
        out.append(writer.data)
        out.append(contentsOf: [0xFF, 0xD9])                              // EOI
        return out
    }

    // MARK: Pixels and planes

    private static func pixels(of image: CGImage, grayscale: Bool) -> [UInt8]? {
        let width = image.width, height = image.height
        let channels = grayscale ? 1 : 4
        var buffer = [UInt8](repeating: 0, count: width * height * channels)
        let space = grayscale ? CGColorSpaceCreateDeviceGray() : (image.colorSpace?.model == .rgb ? image.colorSpace! : CGColorSpaceCreateDeviceRGB())
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * channels, space: space,
                                      bitmapInfo: grayscale ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        if grayscale { return buffer }
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            rgb[i * 3] = buffer[i * 4]; rgb[i * 3 + 1] = buffer[i * 4 + 1]; rgb[i * 3 + 2] = buffer[i * 4 + 2]
        }
        return rgb
    }

    private struct Plane {
        let width: Int
        let height: Int
        let samples: [Float]

        /// 2×2 average, for 4:2:0 chroma.
        func halved() -> Plane {
            let w = (width + 1) / 2, h = (height + 1) / 2
            var out = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    var sum: Float = 0
                    for dy in 0..<2 {
                        for dx in 0..<2 {
                            sum += samples[min(height - 1, y * 2 + dy) * width + min(width - 1, x * 2 + dx)]
                        }
                    }
                    out[y * w + x] = sum / 4
                }
            }
            return Plane(width: w, height: h, samples: out)
        }

        /// 8×8 block at (x, y), repeating edge pixels past the image's border.
        func block(x: Int, y: Int) -> [Float] {
            var out = [Float](repeating: 0, count: 64)
            for row in 0..<8 {
                let sy = min(height - 1, y + row) * width
                for col in 0..<8 { out[row * 8 + col] = samples[sy + min(width - 1, x + col)] }
            }
            return out
        }
    }

    // MARK: DCT and quantisation

    private static let cosines: [Float] = (0..<64).map { i in
        let x = i / 8, u = i % 8
        return Float(cos(Double(2 * x + 1) * Double(u) * .pi / 16))
    }

    /// Separable float DCT, then quantisation; returns natural-order coefficients.
    private static func quantise(_ block: [Float], _ table: [Int]) -> [Int32] {
        var rows = [Float](repeating: 0, count: 64)
        for y in 0..<8 {
            for u in 0..<8 {
                var s: Float = 0
                for x in 0..<8 { s += block[y * 8 + x] * cosines[x * 8 + u] }
                rows[y * 8 + u] = s * (u == 0 ? 0.353_553_4 : 0.5)
            }
        }
        var out = [Int32](repeating: 0, count: 64)
        for u in 0..<8 {
            for v in 0..<8 {
                var s: Float = 0
                for y in 0..<8 { s += rows[y * 8 + u] * cosines[y * 8 + v] }
                let coefficient = s * (v == 0 ? 0.353_553_4 : 0.5)
                out[v * 8 + u] = Int32((coefficient / Float(table[v * 8 + u])).rounded())
            }
        }
        return out
    }

    /// Example tables from the JPEG standard (ITU-T T.81 Annex K), natural order.
    private static let baseLuma = [16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55,
                                   14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
                                   18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92,
                                   49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99]
    private static let baseChroma = [17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
                                     24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
                                     99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
                                     99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99]

    /// Average of the brightness quantisation table at `quality`, to compare with an existing JPEG's.
    static func lumaTableAverage(quality: Int) -> Double {
        Double(scaledTable(baseLuma, quality: quality).reduce(0, +)) / 64
    }

    /// Average of a JPEG's first quantisation table (its brightness table); nil if it has none.
    static func lumaTableAverage(of jpeg: Data) -> Double? {
        let bytes = [UInt8](jpeg)
        var i = 2
        while i + 4 < bytes.count, bytes[i] == 0xFF {
            let marker = bytes[i + 1], length = Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            if marker == 0xDB, i + 5 + 64 <= bytes.count {
                let precision16 = bytes[i + 4] >> 4 == 1
                guard !precision16 else { return nil }
                return Double(bytes[(i + 5)..<(i + 69)].reduce(0) { $0 + Int($1) }) / 64
            }
            if marker == 0xDA { break }
            i += 2 + length
        }
        return nil
    }

    /// libjpeg's quality scaling.
    private static func scaledTable(_ base: [Int], quality: Int) -> [Int] {
        let q = max(1, min(100, quality))
        let scale = q < 50 ? 5000 / q : 200 - q * 2
        return base.map { max(1, min(255, ($0 * scale + 50) / 100)) }
    }

    private static let zigzag = [0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
                                 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
                                 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
                                 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63]

    // MARK: Entropy coding helpers

    private static func magnitudeCategory(_ value: Int32) -> UInt8 {
        var v = value < 0 ? -value : value
        var bits: UInt8 = 0
        while v > 0 { bits += 1; v >>= 1 }
        return bits
    }

    private static func extraBits(_ value: Int32, _ size: UInt8) -> UInt32 {
        guard size > 0 else { return 0 }
        return value >= 0 ? UInt32(value) : UInt32(bitPattern: value + (Int32(1) << Int32(size)) - 1)
    }

    /// Run-length symbols of the AC coefficients in zig-zag order: (symbol, value, value size).
    private static func forEachACSymbol(_ coefficients: [Int32], _ body: (UInt8, Int32, UInt8) -> Void) {
        var run = 0
        for k in 1..<64 {
            let value = coefficients[zigzag[k]]
            if value == 0 { run += 1; continue }
            while run > 15 { body(0xF0, 0, 0); run -= 16 }
            let size = magnitudeCategory(value)
            body(UInt8(run << 4) | size, value, size)
            run = 0
        }
        if run > 0 { body(0x00, 0, 0) }
    }

    /// Huffman table built from symbol counts, code lengths limited to 16 bits (ITU-T T.81 Annex K.2).
    private struct HuffmanTable {
        var codes = [UInt32](repeating: 0, count: 256)
        var lengths = [UInt8](repeating: 0, count: 256)
        var bits = [UInt8](repeating: 0, count: 17)
        var values: [UInt8] = []

        init(frequencies input: [Int]) {
            var freq = input
            freq[256] = 1 // reserved symbol so no real code is all ones
            var codeSize = [Int](repeating: 0, count: 257)
            var others = [Int](repeating: -1, count: 257)
            while true {
                var c1 = -1, c2 = -1
                var v = Int.max
                for i in 0...256 where freq[i] > 0 && freq[i] <= v { v = freq[i]; c1 = i }
                v = Int.max
                for i in 0...256 where freq[i] > 0 && freq[i] <= v && i != c1 { v = freq[i]; c2 = i }
                if c2 < 0 { break }
                freq[c1] += freq[c2]; freq[c2] = 0
                codeSize[c1] += 1
                var node = c1
                while others[node] >= 0 { node = others[node]; codeSize[node] += 1 }
                others[node] = c2
                codeSize[c2] += 1
                node = c2
                while others[node] >= 0 { node = others[node]; codeSize[node] += 1 }
            }
            var counts = [Int](repeating: 0, count: 33)
            for i in 0...256 where codeSize[i] > 0 { counts[min(32, codeSize[i])] += 1 }
            var i = 32
            while i > 16 {
                while counts[i] > 0 {
                    var j = i - 2
                    while counts[j] == 0 { j -= 1 }
                    counts[i] -= 2; counts[i - 1] += 1; counts[j + 1] += 2; counts[j] -= 1
                }
                i -= 1
            }
            while counts[i] == 0 { i -= 1 }
            counts[i] -= 1 // drop the reserved symbol
            for len in 1...16 { bits[len] = UInt8(counts[len]) }
            // Symbols sorted by code size, then value.
            for size in 1...32 {
                for symbol in 0..<256 where codeSize[symbol] == size { values.append(UInt8(symbol)) }
            }
            values = Array(values.prefix(Int(bits[1...16].reduce(0) { $0 + Int($1) })))
            var code: UInt32 = 0, k = 0
            for len in 1...16 {
                for _ in 0..<Int(bits[len]) {
                    let symbol = Int(values[k])
                    codes[symbol] = code; lengths[symbol] = UInt8(len)
                    code += 1; k += 1
                }
                code <<= 1
            }
        }

        func write(_ symbol: Int, to writer: inout BitWriter) {
            writer.write(bits: codes[symbol], count: Int(lengths[symbol]))
        }

        func appendSegment(to out: inout Data, tableClass: Int, id: Int) {
            let length = 2 + 1 + 16 + values.count
            out.append(contentsOf: [0xFF, 0xC4, UInt8(length >> 8), UInt8(length & 0xFF), UInt8(tableClass << 4 | id)])
            out.append(contentsOf: bits[1...16])
            out.append(contentsOf: values)
        }
    }

    private struct BitWriter {
        var data = Data()
        private var buffer: UInt32 = 0
        private var count = 0

        mutating func write(bits value: UInt32, count n: Int) {
            guard n > 0 else { return }
            buffer = (buffer << UInt32(n)) | (value & ((1 << UInt32(n)) - 1))
            count += n
            while count >= 8 {
                let byte = UInt8((buffer >> UInt32(count - 8)) & 0xFF)
                data.append(byte)
                if byte == 0xFF { data.append(0x00) } // byte stuffing
                count -= 8
            }
            buffer &= (1 << UInt32(count)) - 1
        }

        mutating func flush() {
            if count > 0 { write(bits: (1 << UInt32(8 - count)) - 1, count: 8 - count) } // pad with ones
        }
    }
}
