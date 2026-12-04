// Parts of this file are ported from jpegli (libjxl): Copyright (c) the JPEG XL Project Authors.
// All rights reserved. Use of that source code is governed by a BSD-style license:
// https://github.com/libjxl/libjxl/blob/main/LICENSE

import Foundation

/// A JPEG at the level of quantised DCT coefficients: what a decoder produces before the inverse DCT,
/// and what an encoder entropy-codes. Used to re-encode JPEGs losslessly (new Huffman tables,
/// progressive scans) and as the output of `JpegliEncoder`.
struct JPEGCoefficients {
    struct Component {
        var id: UInt8
        var h: Int
        var v: Int
        var quantTable: Int
        /// Blocks per row and column, padded to whole MCUs (what interleaved scans code).
        var blocksWide = 0
        var blocksHigh = 0
        /// Blocks that hold image data (what single-component scans code).
        var widthInBlocks = 0
        var heightInBlocks = 0
        /// 64 coefficients per block in natural (row-major) order, blocks row by row.
        var coefficients = CoefficientBuffer(count: 0)
    }

    var width: Int
    var height: Int
    var components: [Component]
    /// Natural order. Slots 0–3.
    var quantTables: [[UInt16]?] = [nil, nil, nil, nil]
    /// APPn and COM segments to write after SOI: marker byte and payload (without the length field).
    var markers: [(marker: UInt8, payload: Data)] = []
    var isProgressive = false

    var maxH: Int { components.map(\.h).max() ?? 1 }
    var maxV: Int { components.map(\.v).max() ?? 1 }
    var mcusWide: Int { (width + 8 * maxH - 1) / (8 * maxH) }
    var mcusHigh: Int { (height + 8 * maxV - 1) / (8 * maxV) }

    /// Fills in each component's block counts and allocates its coefficients.
    mutating func layOut() {
        let mh = maxH, mv = maxV, mw = mcusWide, mhh = mcusHigh
        for i in components.indices {
            var c = components[i]
            c.blocksWide = mw * c.h
            c.blocksHigh = mhh * c.v
            c.widthInBlocks = ((width * c.h + mh - 1) / mh + 7) / 8
            c.heightInBlocks = ((height * c.v + mv - 1) / mv + 7) / 8
            c.coefficients = CoefficientBuffer(count: c.blocksWide * c.blocksHigh * 64)
            components[i] = c
        }
    }

    /// Width and height of one MCU in pixels: the grid a lossless crop's left and top edges must sit on.
    var mcuPixelSize: (width: Int, height: Int) { (8 * maxH, 8 * maxV) }

    /// The area `x, y, width, height` (stored pixels) without decoding, as `jpegtran -crop` does: the
    /// blocks inside it are copied as they are, so not a single coefficient changes. `x` and `y` must be
    /// multiples of `mcuPixelSize`; the right and bottom edges can be anywhere, since decoders discard
    /// whatever of the last blocks lies past the image size. Nil when the area doesn't fit.
    func cropped(x: Int, y: Int, width: Int, height: Int) -> JPEGCoefficients? {
        let mcu = mcuPixelSize
        guard x >= 0, y >= 0, width > 0, height > 0, x % mcu.width == 0, y % mcu.height == 0,
              x + width <= self.width, y + height <= self.height else { return nil }
        var out = JPEGCoefficients(width: width, height: height,
                                   components: components.map { .init(id: $0.id, h: $0.h, v: $0.v, quantTable: $0.quantTable) })
        out.quantTables = quantTables
        out.markers = markers
        out.isProgressive = isProgressive
        out.layOut()
        for (src, dst) in zip(components, out.components) {
            let left = x / mcu.width * src.h, top = y / mcu.height * src.v
            let columns = min(dst.blocksWide, src.blocksWide - left)
            guard columns > 0 else { continue }
            for row in 0..<min(dst.blocksHigh, src.blocksHigh - top) {
                let from = src.coefficients.pointer + ((top + row) * src.blocksWide + left) * 64
                let to = dst.coefficients.pointer + row * dst.blocksWide * 64
                to.update(from: from, count: columns * 64)
            }
        }
        return out
    }

    /// The image turned and/or mirrored without decoding, as `jpegtran -rotate/-flip/-transpose` does:
    /// blocks move to their new places and, within each block, coefficients are transposed and odd
    /// frequencies negated, so the pixels come out exactly the same, only moved. An edge that ends up
    /// on the left or top must lie on the MCU grid, since decoders only discard partial blocks at the
    /// right and bottom. Nil when it doesn't.
    func transformed(_ t: ImageTransform) -> JPEGCoefficients? {
        let mcu = mcuPixelSize
        guard !t.rightEdgeLeads || width % mcu.width == 0, !t.bottomEdgeLeads || height % mcu.height == 0 else { return nil }
        let swap = t.transpose
        var out = JPEGCoefficients(width: swap ? height : width, height: swap ? width : height,
                                   components: components.map {
                                       .init(id: $0.id, h: swap ? $0.v : $0.h, v: swap ? $0.h : $0.v, quantTable: $0.quantTable)
                                   })
        // Transposed coefficients need transposed quantisation tables.
        out.quantTables = swap ? quantTables.map { $0.map { q in (0..<64).map { q[($0 % 8) * 8 + $0 / 8] } } } : quantTables
        out.markers = markers
        out.isProgressive = isProgressive
        out.layOut()

        // For each coefficient of an output block: where it comes from, and whether it changes sign.
        var from = [Int](repeating: 0, count: 64), negate = [Bool](repeating: false, count: 64)
        for row in 0..<8 {
            for col in 0..<8 {
                from[row * 8 + col] = swap ? col * 8 + row : row * 8 + col
                negate[row * 8 + col] = (t.flipX && col % 2 == 1) != (t.flipY && row % 2 == 1)
            }
        }
        for (src, dst) in zip(components, out.components) {
            for by in 0..<dst.blocksHigh {
                for bx in 0..<dst.blocksWide {
                    // Undo the flips (in the turned frame), then the transpose.
                    let fx = t.flipX ? dst.blocksWide - 1 - bx : bx
                    let fy = t.flipY ? dst.blocksHigh - 1 - by : by
                    let (sx, sy) = swap ? (fy, fx) : (fx, fy)
                    guard sx < src.blocksWide, sy < src.blocksHigh else { continue }
                    let s = src.coefficients.pointer + (sy * src.blocksWide + sx) * 64
                    let d = dst.coefficients.pointer + (by * dst.blocksWide + bx) * 64
                    for k in 0..<64 {
                        let v = s[from[k]]
                        d[k] = negate[k] ? 0 &- v : v
                    }
                }
            }
        }
        return out
    }
}

/// Zeroed storage for coefficients, shared by reference so codecs can work on raw pointers.
final class CoefficientBuffer {
    let pointer: UnsafeMutablePointer<Int16>
    let count: Int

    init(count: Int) {
        self.count = count
        pointer = .allocate(capacity: max(count, 1))
        pointer.initialize(repeating: 0, count: max(count, 1))
    }

    deinit { pointer.deallocate() }
}

let jpegZigzag: [Int] = [0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
                         12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
                         35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
                         58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63]

// MARK: - Decoding to coefficients

enum JPEGCoefficientReader {
    /// Reads a baseline or progressive Huffman-coded JPEG. Nil for anything else
    /// (arithmetic coding, lossless, 12-bit, damaged data).
    static func read(_ data: Data) -> JPEGCoefficients? {
        let bytes = [UInt8](data)
        return bytes.withUnsafeBufferPointer { read($0) }
    }

    private struct HuffmanDecoder {
        var lookup = [UInt16](repeating: 0, count: 512)   // 9-bit fast path: length << 8 | symbol
        var maxCode = [Int](repeating: -1, count: 18)
        var valOffset = [Int](repeating: 0, count: 17)
        var values: [UInt8] = []

        init?(counts: [Int], values: [UInt8]) {
            self.values = values
            var code = 0, k = 0
            for length in 1...16 {
                let n = counts[length]
                if n > 0 {
                    valOffset[length] = k - code
                    for _ in 0..<n {
                        if length <= 9 {
                            let shift = 9 - length
                            for fill in 0..<(1 << shift) {
                                lookup[(code << shift) | fill] = UInt16(length << 8) | UInt16(values[k])
                            }
                        }
                        code += 1
                        k += 1
                    }
                    maxCode[length] = code - 1
                }
                code <<= 1
                if code > (1 << (length + 1)) { return nil }
            }
            maxCode[17] = Int.max
        }
    }

    private struct BitReader {
        let bytes: UnsafeBufferPointer<UInt8>
        var pos: Int
        var acc: UInt64 = 0
        var count = 0
        var atMarker = false

        mutating func fill() {
            while count <= 56 {
                var b: UInt8 = 0
                if !atMarker && pos < bytes.count {
                    b = bytes[pos]
                    if b == 0xFF {
                        let next: UInt8 = pos + 1 < bytes.count ? bytes[pos + 1] : 0xD9
                        if next == 0 { pos += 2 } else { atMarker = true; b = 0 }
                    } else {
                        pos += 1
                    }
                }
                acc |= UInt64(b) << UInt64(56 - count)
                count += 8
            }
        }

        @inline(__always) mutating func bits(_ n: Int) -> Int {
            if n == 0 { return 0 }
            if count < n { fill() }
            let v = Int(acc >> UInt64(64 - n))
            acc <<= UInt64(n)
            count -= n
            return v
        }

        @inline(__always) mutating func extend(_ s: Int) -> Int {
            if s == 0 { return 0 }
            let v = bits(s)
            return v < (1 << (s - 1)) ? v - (1 << s) + 1 : v
        }

        @inline(__always) mutating func decode(_ t: HuffmanDecoder) -> Int? {
            if count < 16 { fill() }
            let entry = t.lookup[Int(acc >> 55)]
            if entry != 0 {
                let len = Int(entry >> 8)
                acc <<= UInt64(len)
                count -= len
                return Int(entry & 0xFF)
            }
            var code = 0
            for length in 1...16 {
                code = (code << 1) | Int(acc >> 63)
                acc <<= 1
                count -= 1
                if code <= t.maxCode[length] { return Int(t.values[code + t.valOffset[length]]) }
            }
            return nil
        }

        /// Skips to the byte after a restart marker.
        mutating func restart() {
            acc = 0
            count = 0
            atMarker = false
            while pos + 1 < bytes.count, !(bytes[pos] == 0xFF && (0xD0...0xD7).contains(bytes[pos + 1])) { pos += 1 }
            pos += 2
        }
    }

    private static func read(_ b: UnsafeBufferPointer<UInt8>) -> JPEGCoefficients? {
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
        var jpeg: JPEGCoefficients?
        var dc = [HuffmanDecoder?](repeating: nil, count: 4)
        var ac = [HuffmanDecoder?](repeating: nil, count: 4)
        var quant: [[UInt16]?] = [nil, nil, nil, nil]
        var markers: [(UInt8, Data)] = []
        var restartInterval = 0
        var pos = 2
        while pos + 4 <= b.count {
            guard b[pos] == 0xFF else { pos += 1; continue }
            let marker = b[pos + 1]
            if marker == 0xFF { pos += 1; continue }
            if marker == 0xD9 { break }
            if marker == 0xD8 || (0xD0...0xD7).contains(marker) || marker == 0x01 { pos += 2; continue }
            let length = Int(b[pos + 2]) << 8 | Int(b[pos + 3])
            let start = pos + 4, end = pos + 2 + length
            guard length >= 2, end <= b.count else { return nil }
            switch marker {
            case 0xE0...0xEF, 0xFE:
                markers.append((marker, Data(b[start..<end])))
            case 0xDB:
                var p = start
                while p < end {
                    let precision = Int(b[p] >> 4), id = Int(b[p] & 15)
                    p += 1
                    guard id < 4 else { return nil }
                    var table = [UInt16](repeating: 1, count: 64)
                    for k in 0..<64 {
                        guard p + precision < end + 1 else { return nil }
                        table[jpegZigzag[k]] = precision == 0 ? UInt16(b[p]) : UInt16(b[p]) << 8 | UInt16(b[p + 1])
                        p += precision == 0 ? 1 : 2
                    }
                    quant[id] = table
                }
            case 0xC4:
                var p = start
                while p + 17 <= end {
                    let tableClass = Int(b[p] >> 4), id = Int(b[p] & 15)
                    guard id < 4 else { return nil }
                    var counts = [0] + (1...16).map { Int(b[p + $0]) }
                    let total = counts.reduce(0, +)
                    guard p + 17 + total <= end else { return nil }
                    let values = Array(b[(p + 17)..<(p + 17 + total)])
                    counts[0] = 0
                    guard let decoder = HuffmanDecoder(counts: counts, values: values) else { return nil }
                    if tableClass == 0 { dc[id] = decoder } else { ac[id] = decoder }
                    p += 17 + total
                }
            case 0xDD:
                restartInterval = Int(b[start]) << 8 | Int(b[start + 1])
            case 0xC0, 0xC1, 0xC2:
                guard b[start] == 8 else { return nil }
                let height = Int(b[start + 1]) << 8 | Int(b[start + 2])
                let width = Int(b[start + 3]) << 8 | Int(b[start + 4])
                let n = Int(b[start + 5])
                guard width > 0, height > 0, (1...4).contains(n) else { return nil }
                var comps: [JPEGCoefficients.Component] = []
                for i in 0..<n {
                    let p = start + 6 + i * 3
                    let h = Int(b[p + 1] >> 4), v = Int(b[p + 1] & 15)
                    guard (1...4).contains(h), (1...4).contains(v), b[p + 2] < 4 else { return nil }
                    comps.append(.init(id: b[p], h: h, v: v, quantTable: Int(b[p + 2])))
                }
                var j = JPEGCoefficients(width: width, height: height, components: comps)
                j.isProgressive = marker == 0xC2
                j.layOut()
                jpeg = j
            case 0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF:
                return nil   // lossless, hierarchical or arithmetic
            case 0xDA:
                guard var j = jpeg else { return nil }
                let ns = Int(b[start])
                var scanComps: [(index: Int, dc: Int, ac: Int)] = []
                for i in 0..<ns {
                    let id = b[start + 1 + i * 2], tables = b[start + 2 + i * 2]
                    guard let index = j.components.firstIndex(where: { $0.id == id }) else { return nil }
                    scanComps.append((index, Int(tables >> 4), Int(tables & 15)))
                }
                let q = start + 1 + ns * 2
                let ss = Int(b[q]), se = Int(b[q + 1]), ah = Int(b[q + 2] >> 4), al = Int(b[q + 2] & 15)
                var reader = BitReader(bytes: b, pos: end)
                guard decodeScan(&j, scanComps, ss: ss, se: se, ah: ah, al: al, dc: dc, ac: ac,
                                 restartInterval: restartInterval, reader: &reader) else { return nil }
                jpeg = j
                // Find the next marker.
                var p = reader.pos
                while p + 1 < b.count, !(b[p] == 0xFF && b[p + 1] != 0 && !(0xD0...0xD7).contains(b[p + 1])) { p += 1 }
                pos = p
                continue
            default:
                break
            }
            pos = end
        }
        guard var result = jpeg else { return nil }
        for c in result.components where quant[c.quantTable] == nil { return nil }
        result.quantTables = quant
        result.markers = markers
        return result
    }

    private static func decodeScan(_ j: inout JPEGCoefficients, _ scan: [(index: Int, dc: Int, ac: Int)],
                                   ss: Int, se: Int, ah: Int, al: Int,
                                   dc: [HuffmanDecoder?], ac: [HuffmanDecoder?],
                                   restartInterval: Int, reader: inout BitReader) -> Bool {
        let progressive = j.isProgressive
        guard ss <= se, se < 64 else { return false }
        if progressive && ss > 0 && scan.count != 1 { return false }
        var predictions = [Int](repeating: 0, count: scan.count)
        var eobRun = 0
        var ok = true

        // Units: MCUs for interleaved scans, blocks for single-component scans.
        let interleaved = scan.count > 1
        let unitsWide = interleaved ? j.mcusWide : j.components[scan[0].index].widthInBlocks
        let unitsHigh = interleaved ? j.mcusHigh : j.components[scan[0].index].heightInBlocks
        var restartsLeft = restartInterval

        func block(_ ci: Int, _ comp: Int, _ bx: Int, _ by: Int, _ coef: UnsafeMutablePointer<Int16>) {
            let base = (by * j.components[comp].blocksWide + bx) * 64
            let blk = coef + base
            if !progressive {
                guard let dct = dc[scan[ci].dc], let act = ac[scan[ci].ac] else { ok = false; return }
                guard let s = reader.decode(dct) else { ok = false; return }
                predictions[ci] += reader.extend(s)
                blk[0] = Int16(truncatingIfNeeded: predictions[ci])
                var k = 1
                while k < 64 {
                    guard let rs = reader.decode(act) else { ok = false; return }
                    let r = rs >> 4, sz = rs & 15
                    if sz == 0 {
                        if r == 15 { k += 16; continue }
                        break
                    }
                    k += r
                    guard k < 64 else { ok = false; return }
                    blk[jpegZigzag[k]] = Int16(truncatingIfNeeded: reader.extend(sz))
                    k += 1
                }
                return
            }
            if ss == 0 {
                if ah == 0 {
                    guard let dct = dc[scan[ci].dc], let s = reader.decode(dct) else { ok = false; return }
                    predictions[ci] += reader.extend(s)
                    blk[0] = Int16(truncatingIfNeeded: predictions[ci] << al)
                } else if reader.bits(1) != 0 {
                    blk[0] |= Int16(truncatingIfNeeded: 1 << al)
                }
                return
            }
            guard let act = ac[scan[ci].ac] else { ok = false; return }
            if ah == 0 {
                if eobRun > 0 { eobRun -= 1; return }
                var k = ss
                while k <= se {
                    guard let rs = reader.decode(act) else { ok = false; return }
                    let r = rs >> 4, s = rs & 15
                    if s != 0 {
                        k += r
                        guard k <= se else { ok = false; return }
                        blk[jpegZigzag[k]] = Int16(truncatingIfNeeded: reader.extend(s) << al)
                    } else if r == 15 {
                        k += 15
                    } else {
                        eobRun = (1 << r) + reader.bits(r) - 1
                        break
                    }
                    k += 1
                }
                return
            }
            // AC refinement.
            let p1 = 1 << al, m1 = -1 << al
            var k = ss
            func refine(_ index: Int) {
                let v = Int(blk[index])
                if reader.bits(1) != 0, v & p1 == 0 {
                    blk[index] = Int16(truncatingIfNeeded: v >= 0 ? v + p1 : v + m1)
                }
            }
            if eobRun == 0 {
                while k <= se {
                    guard let rs = reader.decode(act) else { ok = false; return }
                    var r = rs >> 4
                    var s = rs & 15
                    if s != 0 {
                        s = reader.bits(1) != 0 ? p1 : m1
                    } else if r != 15 {
                        eobRun = (1 << r) + reader.bits(r)
                        break
                    }
                    repeat {
                        let index = jpegZigzag[k]
                        if blk[index] != 0 {
                            refine(index)
                        } else {
                            r -= 1
                            if r < 0 { break }
                        }
                        k += 1
                    } while k <= se
                    if s != 0 {
                        guard k <= se else { ok = false; return }
                        blk[jpegZigzag[k]] = Int16(truncatingIfNeeded: s)
                    }
                    k += 1
                }
            }
            if eobRun > 0 {
                while k <= se {
                    let index = jpegZigzag[k]
                    if blk[index] != 0 { refine(index) }
                    k += 1
                }
                eobRun -= 1
            }
        }

        let buffers = j.components.map { $0.coefficients.pointer }

        outer: for uy in 0..<unitsHigh {
            for ux in 0..<unitsWide {
                if restartInterval > 0 {
                    if restartsLeft == 0 {
                        reader.restart()
                        predictions = predictions.map { _ in 0 }
                        eobRun = 0
                        restartsLeft = restartInterval
                    }
                    restartsLeft -= 1
                }
                if interleaved {
                    for ci in scan.indices {
                        let comp = scan[ci].index, c = j.components[comp]
                        for v in 0..<c.v { for h in 0..<c.h {
                            block(ci, comp, ux * c.h + h, uy * c.v + v, buffers[comp])
                        } }
                    }
                } else {
                    block(0, scan[0].index, ux, uy, buffers[scan[0].index])
                }
                if !ok { break outer }
            }
        }
        return ok
    }
}

// MARK: - Encoding from coefficients

enum JPEGCoefficientWriter {
    /// Writes `jpeg` with Huffman tables optimised for it: one sequential scan, or jpegli's
    /// default progressive script (DC, AC 1–2, then AC 3–63 in three successive-approximation passes).
    static func write(_ jpeg: JPEGCoefficients, progressive: Bool) -> Data {
        var out = Data([0xFF, 0xD8])
        out.reserveCapacity(jpeg.components.reduce(0) { $0 + $1.coefficients.count / 4 })
        for m in jpeg.markers {
            // Segments longer than 65533 bytes can't be written as one; they never come from a decoder.
            guard m.payload.count <= 65533 else { continue }
            out.append(contentsOf: [0xFF, m.marker, UInt8((m.payload.count + 2) >> 8), UInt8((m.payload.count + 2) & 0xFF)])
            out.append(m.payload)
        }
        // Quantisation tables.
        var extended = false
        for id in 0..<4 {
            guard let table = jpeg.quantTables[id], jpeg.components.contains(where: { $0.quantTable == id }) else { continue }
            let wide = table.contains { $0 > 255 }
            if wide { extended = true }
            let length = 2 + 1 + 64 * (wide ? 2 : 1)
            out.append(contentsOf: [0xFF, 0xDB, UInt8(length >> 8), UInt8(length & 0xFF), UInt8((wide ? 0x10 : 0) | id)])
            for k in 0..<64 {
                let v = table[jpegZigzag[k]]
                if wide { out.append(UInt8(v >> 8)) }
                out.append(UInt8(v & 0xFF))
            }
        }
        // Frame header.
        let sof: UInt8 = progressive ? 0xC2 : (extended ? 0xC1 : 0xC0)
        let n = jpeg.components.count
        let sofLength = 8 + 3 * n
        out.append(contentsOf: [0xFF, sof, UInt8(sofLength >> 8), UInt8(sofLength & 0xFF), 8,
                                UInt8(jpeg.height >> 8), UInt8(jpeg.height & 0xFF),
                                UInt8(jpeg.width >> 8), UInt8(jpeg.width & 0xFF), UInt8(n)])
        for c in jpeg.components {
            out.append(contentsOf: [c.id, UInt8(c.h << 4 | c.v), UInt8(c.quantTable)])
        }

        var encoder = ScanEncoder(jpeg: jpeg)
        if progressive {
            let interleaveDC = jpeg.maxH == 1 && jpeg.maxV == 1 && n <= 4
            let all = Array(0..<n)
            if interleaveDC {
                encoder.scan([all], ss: 0, se: 0, ah: 0, al: 0, into: &out)
            } else {
                encoder.scan(all.map { [$0] }, ss: 0, se: 0, ah: 0, al: 0, into: &out)
            }
            for (ss, se, ah, al) in [(1, 2, 0, 0), (3, 63, 0, 2), (3, 63, 2, 1), (3, 63, 1, 0)] {
                encoder.scan(all.map { [$0] }, ss: ss, se: se, ah: ah, al: al, into: &out)
            }
        } else {
            encoder.scan([Array(0..<n)], ss: 0, se: 63, ah: 0, al: 0, into: &out)
        }
        out.append(contentsOf: [0xFF, 0xD9])
        return out
    }
}

/// Huffman code built from symbol counts (JPEG Annex K.2, limited to 16 bits).
struct JPEGHuffmanCode {
    var bits = [Int](repeating: 0, count: 17)
    var values: [UInt8] = []
    var codes = [UInt32](repeating: 0, count: 256)
    var lengths = [UInt8](repeating: 0, count: 256)

    init(frequencies input: [Int]) {
        var freq = input + [1]          // reserved symbol 256 keeps the all-ones code unused
        var codesize = [Int](repeating: 0, count: 257)
        var others = [Int](repeating: -1, count: 257)
        while true {
            var c1 = -1, c2 = -1, v = Int.max
            for i in 0...256 where freq[i] > 0 && freq[i] <= v { v = freq[i]; c1 = i }
            v = Int.max
            for i in 0...256 where freq[i] > 0 && freq[i] <= v && i != c1 { v = freq[i]; c2 = i }
            if c2 < 0 { break }
            freq[c1] += freq[c2]
            freq[c2] = 0
            codesize[c1] += 1
            var c = c1
            while others[c] >= 0 { c = others[c]; codesize[c] += 1 }
            others[c] = c2
            codesize[c2] += 1
            c = c2
            while others[c] >= 0 { c = others[c]; codesize[c] += 1 }
        }
        var count = [Int](repeating: 0, count: 33)
        for i in 0...256 where codesize[i] > 0 { count[min(codesize[i], 32)] += 1 }
        var i = 32
        while i > 16 {
            while count[i] > 0 {
                var j = i - 2
                while count[j] == 0 { j -= 1 }
                count[i] -= 2
                count[i - 1] += 1
                count[j + 1] += 2
                count[j] -= 1
            }
            i -= 1
        }
        while count[i] == 0 { i -= 1 }
        count[i] -= 1   // drop the reserved symbol
        for l in 1...16 { bits[l] = count[l] }
        for length in 1...32 {
            for s in 0..<256 where codesize[s] == length { values.append(UInt8(s)) }
        }
        var code: UInt32 = 0, k = 0
        for length in 1...16 {
            for _ in 0..<bits[length] {
                let s = Int(values[k])
                codes[s] = code
                lengths[s] = UInt8(length)
                code += 1
                k += 1
            }
            code <<= 1
        }
    }

    func appendSegment(to out: inout Data, tableClass: Int, id: Int) {
        let length = 2 + 1 + 16 + values.count
        out.append(contentsOf: [0xFF, 0xC4, UInt8(length >> 8), UInt8(length & 0xFF), UInt8(tableClass << 4 | id)])
        out.append(contentsOf: bits[1...16].map { UInt8($0) })
        out.append(contentsOf: values)
    }
}

/// Destination of an entropy-coding pass: either counting symbols or writing bits.
private protocol EntropySink {
    mutating func symbol(_ table: Int, _ symbol: Int)
    mutating func raw(_ value: Int, _ count: Int)
}

private struct SymbolCounter: EntropySink {
    var counts: [[Int]] = Array(repeating: [Int](repeating: 0, count: 256), count: 4)
    @inline(__always) mutating func symbol(_ table: Int, _ symbol: Int) { counts[table][symbol] += 1 }
    @inline(__always) mutating func raw(_ value: Int, _ count: Int) {}
}

private struct BitEmitter: EntropySink {
    var tables: [JPEGHuffmanCode] = []
    var out = Data()
    var acc: UInt64 = 0
    var count = 0

    @inline(__always) mutating func symbol(_ table: Int, _ symbol: Int) {
        let t = tables[table]
        put(UInt64(t.codes[symbol]), Int(t.lengths[symbol]))
    }

    @inline(__always) mutating func raw(_ value: Int, _ count: Int) {
        if count > 0 { put(UInt64(bitPattern: Int64(value)) & ((1 << UInt64(count)) - 1), count) }
    }

    @inline(__always) mutating func put(_ value: UInt64, _ n: Int) {
        acc = (acc << UInt64(n)) | value
        count += n
        while count >= 8 {
            count -= 8
            let byte = UInt8((acc >> UInt64(count)) & 0xFF)
            out.append(byte)
            if byte == 0xFF { out.append(0) }
        }
    }

    mutating func flush() {
        if count > 0 { put((1 << UInt64(8 - count)) - 1, 8 - count) }
    }
}

private struct ScanEncoder {
    let jpeg: JPEGCoefficients

    @inline(__always) static func category(_ v: Int) -> Int {
        var a = v < 0 ? -v : v, n = 0
        while a > 0 { n += 1; a >>= 1 }
        return n
    }

    /// One scan per entry of `groups` (each a list of component indices).
    mutating func scan(_ groups: [[Int]], ss: Int, se: Int, ah: Int, al: Int, into out: inout Data) {
        for comps in groups {
            var counter = SymbolCounter()
            run(comps, ss: ss, se: se, ah: ah, al: al, &counter)
            // Tables: DC 0/1 or AC 0/1 by luma/chroma; slots 0,1 are DC, 2,3 are AC in the counter.
            var emitter = BitEmitter()
            emitter.tables = (0..<4).map { slot in
                counter.counts[slot].contains { $0 > 0 } ? JPEGHuffmanCode(frequencies: counter.counts[slot]) : JPEGHuffmanCode(frequencies: [1] + [Int](repeating: 0, count: 255))
            }
            let refinesDC = ss == 0 && ah > 0
            if !refinesDC {
                for slot in 0..<4 where counter.counts[slot].contains(where: { $0 > 0 }) {
                    emitter.tables[slot].appendSegment(to: &out, tableClass: slot < 2 ? 0 : 1, id: slot & 1)
                }
            }
            let length = 6 + 2 * comps.count
            out.append(contentsOf: [0xFF, 0xDA, UInt8(length >> 8), UInt8(length & 0xFF), UInt8(comps.count)])
            for c in comps {
                let t = UInt8(tableID(c))
                out.append(contentsOf: [jpeg.components[c].id, t << 4 | t])
            }
            out.append(contentsOf: [UInt8(ss), UInt8(se), UInt8(ah << 4 | al)])
            emitter.out.reserveCapacity(jpeg.components.reduce(0) { $0 + $1.coefficients.count / 8 })
            run(comps, ss: ss, se: se, ah: ah, al: al, &emitter)
            emitter.flush()
            out.append(emitter.out)
        }
    }

    private func tableID(_ comp: Int) -> Int { comp == 0 ? 0 : 1 }

    private func run<S: EntropySink>(_ comps: [Int], ss: Int, se: Int, ah: Int, al: Int, _ sink: inout S) {
        let buffers = jpeg.components.map { UnsafePointer($0.coefficients.pointer) }
        var absolute = [Int](repeating: 0, count: 64)
        var predictions = [Int](repeating: 0, count: comps.count)
        var eobRun = 0
        var pending: [UInt8] = []       // correction bits waiting to follow the EOB run
        pending.reserveCapacity(1000)
        var corrections: [UInt8] = []
        corrections.reserveCapacity(64)
        let interleaved = comps.count > 1
        let acTable = 2 + tableID(comps[0])

        func flushEOB(_ sink: inout S) {
            guard eobRun > 0 else { return }
            var n = 0, r = eobRun
            while r > 1 { r >>= 1; n += 1 }
            sink.symbol(acTable, n << 4)
            if n > 0 { sink.raw(eobRun & ((1 << n) - 1), n) }
            eobRun = 0
            for bit in pending { sink.raw(Int(bit), 1) }
            pending.removeAll(keepingCapacity: true)
        }

        func encodeBlock(_ ci: Int, _ comp: Int, _ blk: UnsafePointer<Int16>, _ sink: inout S) {
            let dcTable = tableID(comp)
            let ac = 2 + tableID(comp)
            if ss == 0 && se == 63 {
                // Sequential.
                let v = Int(blk[0])
                let diff = v - predictions[ci]
                predictions[ci] = v
                let s = ScanEncoder.category(diff)
                sink.symbol(dcTable, s)
                sink.raw(diff < 0 ? diff - 1 : diff, s)
                var run = 0
                for k in 1..<64 {
                    let c = Int(blk[jpegZigzag[k]])
                    if c == 0 { run += 1; continue }
                    while run > 15 { sink.symbol(ac, 0xF0); run -= 16 }
                    let size = ScanEncoder.category(c)
                    sink.symbol(ac, run << 4 | size)
                    sink.raw(c < 0 ? c - 1 : c, size)
                    run = 0
                }
                if run > 0 { sink.symbol(ac, 0) }
                return
            }
            if ss == 0 {
                if ah == 0 {
                    let v = Int(blk[0]) >> al
                    let diff = v - predictions[ci]
                    predictions[ci] = v
                    let s = ScanEncoder.category(diff)
                    sink.symbol(dcTable, s)
                    sink.raw(diff < 0 ? diff - 1 : diff, s)
                } else {
                    sink.raw((Int(blk[0]) >> al) & 1, 1)
                }
                return
            }
            if ah == 0 {
                // AC first pass.
                var run = 0
                for k in ss...se {
                    var c = Int(blk[jpegZigzag[k]])
                    var bitsValue: Int
                    if c < 0 { c = (-c) >> al; bitsValue = ~c } else { c >>= al; bitsValue = c }
                    if c == 0 { run += 1; continue }
                    flushEOB(&sink)
                    while run > 15 { sink.symbol(ac, 0xF0); run -= 16 }
                    let size = ScanEncoder.category(c)
                    sink.symbol(ac, run << 4 | size)
                    sink.raw(bitsValue, size)
                    run = 0
                }
                if run > 0 {
                    eobRun += 1
                    if eobRun == 0x7FFF { flushEOB(&sink) }
                }
                return
            }
            // AC refinement.
            var eob = 0
            for k in ss...se {
                let c = Int(blk[jpegZigzag[k]])
                let a = (c < 0 ? -c : c) >> al
                absolute[k] = a
                if a == 1 { eob = k }
            }
            var run = 0
            corrections.removeAll(keepingCapacity: true)
            for k in ss...se {
                let a = absolute[k]
                if a == 0 { run += 1; continue }
                while run > 15 && k <= eob {
                    flushEOB(&sink)
                    sink.symbol(ac, 0xF0)
                    run -= 16
                    for bit in corrections { sink.raw(Int(bit), 1) }
                    corrections.removeAll(keepingCapacity: true)
                }
                if a > 1 {
                    corrections.append(UInt8(a & 1))
                    continue
                }
                flushEOB(&sink)
                sink.symbol(ac, run << 4 | 1)
                sink.raw(blk[jpegZigzag[k]] < 0 ? 0 : 1, 1)
                for bit in corrections { sink.raw(Int(bit), 1) }
                corrections.removeAll(keepingCapacity: true)
                run = 0
            }
            if run > 0 || !corrections.isEmpty {
                eobRun += 1
                pending.append(contentsOf: corrections)
                if eobRun == 0x7FFF || pending.count > 1000 - 63 { flushEOB(&sink) }
            }
        }

        if interleaved {
            for my in 0..<jpeg.mcusHigh {
                for mx in 0..<jpeg.mcusWide {
                    for (ci, comp) in comps.enumerated() {
                        let c = jpeg.components[comp]
                        let base = buffers[comp]
                        for v in 0..<c.v { for h in 0..<c.h {
                            let bx = mx * c.h + h, by = my * c.v + v
                            encodeBlock(ci, comp, base + (by * c.blocksWide + bx) * 64, &sink)
                        } }
                    }
                }
            }
        } else {
            let comp = comps[0], c = jpeg.components[comp]
            let base = buffers[comp]
            for by in 0..<c.heightInBlocks {
                for bx in 0..<c.widthInBlocks {
                    encodeBlock(0, comp, base + (by * c.blocksWide + bx) * 64, &sink)
                }
            }
        }
        flushEOB(&sink)
    }
}

// MARK: - Decoding to pixels

import Accelerate

/// Decodes coefficients to 8-bit pixels the way jpegli's decoder does: float inverse DCT,
/// triangle ("fancy") chroma upsampling, full-range BT.601 YCbCr → RGB, rounded.
enum JPEGPixelDecoder {
    struct Pixels {
        let width: Int
        let height: Int
        /// 1 (gray) or 3 (RGB).
        let channels: Int
        var data: [UInt8]
    }

    static func decode(_ j: JPEGCoefficients) -> Pixels? {
        let n = j.components.count
        guard n == 1 || n == 3 else { return nil }
        for c in j.components where j.quantTables[c.quantTable] == nil { return nil }
        // Adobe APP14 with transform 0 means the three components are RGB, not YCbCr.
        var isRGB = n == 3 && j.components.map(\.id) == [82, 71, 66]
        if let adobe = j.markers.first(where: { $0.marker == 0xEE && $0.payload.starts(with: Array("Adobe".utf8)) }),
           adobe.payload.count >= 12 {
            isRGB = n == 3 && adobe.payload[adobe.payload.startIndex + 11] == 0
        }
        let mh = j.maxH, mv = j.maxV
        // Each component's samples at its own resolution, padded to its block grid.
        var planes: [[Float]] = []
        for c in j.components {
            planes.append(inverseTransform(c, table: j.quantTables[c.quantTable]!,
                                           biased: c.h == mh && c.v == mv, iMCUHeight: c.v))
        }
        let w = j.width, h = j.height
        var out = [UInt8](repeating: 0, count: w * h * (n == 1 ? 1 : 3))
        if n == 1 {
            let c = j.components[0], pw = c.blocksWide * 8
            for y in 0..<h {
                for x in 0..<w { out[y * w + x] = clamp8(planes[0][y * pw + x] + 128) }
            }
            return Pixels(width: w, height: h, channels: 1, data: out)
        }
        // Bring every component to full resolution.
        let full: [[Float]] = j.components.enumerated().map { i, c in
            upsample(planes[i], width: c.blocksWide * 8, height: c.blocksHigh * 8,
                     usedWidth: c.widthInBlocks * 8, usedHeight: c.heightInBlocks * 8,
                     fx: mh / c.h, fy: mv / c.v, outWidth: w, outHeight: h)
        }
        for i in 0..<(w * h) {
            let y = full[0][i], cb = full[1][i], cr = full[2][i]
            if isRGB {
                out[i * 3] = clamp8(y + 128); out[i * 3 + 1] = clamp8(cb + 128); out[i * 3 + 2] = clamp8(cr + 128)
            } else {
                out[i * 3] = clamp8(cr * 1.402 + y + 128)
                out[i * 3 + 1] = clamp8(cr * cgcr + (cb * cgcb + y) + 128)
                out[i * 3 + 2] = clamp8(cb * 1.772 + y + 128)
            }
        }
        return Pixels(width: w, height: h, channels: 3, data: out)
    }

    private static let cgcb: Float = -0.114 * 1.772 / 0.587
    private static let cgcr: Float = -0.299 * 1.402 / 0.587

    @inline(__always) private static func clamp8(_ v: Float) -> UInt8 {
        UInt8(max(0, min(255, v)).rounded(.toNearestOrEven))
    }

    private static let dctMatrix: [Float] = (0..<64).map { i in
        let u = i / 8, x = i % 8
        let c = u == 0 ? 1 / 2.0.squareRoot() : 1.0
        return Float(c / 2 * cos(Double(2 * x + 1) * Double(u) * .pi / 16))
    }

    /// Samples (+128) for every block of the component, `blocksWide·8` wide. Full-resolution
    /// components get jpegli's dequantisation biases (Price & Rabbani's Laplacian model, from the
    /// statistics of the blocks decoded so far, refreshed every four iMCU rows).
    private static func inverseTransform(_ c: JPEGCoefficients.Component, table: [UInt16], biased: Bool,
                                         iMCUHeight: Int) -> [Float] {
        let pw = c.blocksWide * 8, nb = c.blocksWide
        var plane = [Float](repeating: 0, count: pw * c.blocksHigh * 8)
        let deq = UnsafeMutablePointer<Float>.allocate(capacity: 64 * nb)
        let tmp = UnsafeMutablePointer<Float>.allocate(capacity: 64 * nb)
        let rows = UnsafeMutablePointer<Float>.allocate(capacity: 64 * nb)
        defer { deq.deallocate(); tmp.deallocate(); rows.deallocate() }
        let q = table.map(Float.init)
        var nonzeros = [Int](repeating: 0, count: 64), sumabs = [Int](repeating: 0, count: 64)
        var processed = 0
        var bias = [Float](repeating: 0, count: 64)
        dctMatrix.withUnsafeBufferPointer { cm in
            plane.withUnsafeMutableBufferPointer { out in
                for by in 0..<c.blocksHigh {
                    if biased && by % iMCUHeight == 0 {
                        let imcu = by / iMCUHeight
                        for row in by..<min(by + iMCUHeight, c.heightInBlocks) {
                            let base = c.coefficients.pointer + row * nb * 64
                            for i in 0..<(c.widthInBlocks * 64) {
                                let v = Int(base[i])
                                if v != 0 { nonzeros[i & 63] += 1; sumabs[i & 63] += abs(v) }
                            }
                            processed += c.widthInBlocks
                        }
                        if imcu % 4 == 3 { bias = laplacianBiases(processed, nonzeros, sumabs) }
                    }
                    // Lay the row's blocks out as (u, block, v): an (8 × 8·nb) matrix per u.
                    for bx in 0..<nb {
                        let src = c.coefficients.pointer + (by * nb + bx) * 64
                        for u in 0..<8 {
                            for v in 0..<8 {
                                let k = u * 8 + v
                                var value = Float(src[k])
                                if value > 0 { value -= bias[k] } else if value < 0 { value += bias[k] }
                                deq[(u * nb + bx) * 8 + v] = value * q[k]
                            }
                        }
                    }
                    // Horizontal: tmp[(u,b), x] = Σ_v deq[(u,b), v] · C[v][x].
                    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(8 * nb), 8, 8,
                                1, deq, 8, cm.baseAddress!, 8, 0, tmp, 8)
                    // Vertical: rows[y, (b,x)] = Σ_u C[u][y] · tmp[u, (b,x)].
                    cblas_sgemm(CblasRowMajor, CblasTrans, CblasNoTrans, 8, Int32(8 * nb), 8,
                                1, cm.baseAddress!, 8, tmp, Int32(8 * nb), 0, rows, Int32(8 * nb))
                    for y in 0..<8 {
                        let dst = out.baseAddress! + (by * 8 + y) * pw
                        let src = rows + y * 8 * nb
                        for x in 0..<pw { dst[x] = src[x] }
                    }
                }
            }
        }
        return plane
    }

    private static func laplacianBiases(_ blocks: Int, _ nonzeros: [Int], _ sumabs: [Int]) -> [Float] {
        var biases = [Float](repeating: 0, count: 64)
        for k in 1..<64 {
            if nonzeros[k] == 0 { biases[k] = 0.5; continue }
            // Same precision as jpegli: float variables, double where its expressions use double literals.
            let n = Float(blocks), n1 = Float(nonzeros[k]), n0 = n - n1, s = Float(sumabs[k])
            let a = Float(4.0 * Double(s) + 2.0 * Double(n)), b = Float(4.0 * Double(s) - 2.0 * Double(n1))
            let root = (Double(n0) * Double(n0) * 1.0 + Double(a * b)).squareRoot()
            let gamma = Float((-1.0 * Double(n0) + root) / Double(a))
            let g2 = gamma * gamma
            biases[k] = Float(0.5 * ((1.0 + Double(g2)) / (1.0 - Double(g2)) + 1.0 / log(Double(gamma))))
        }
        return biases
    }

    /// Triangle upsampling by 2 (0.75/0.25), replication for other factors.
    private static func upsample(_ plane: [Float], width: Int, height: Int, usedWidth: Int, usedHeight: Int,
                                 fx: Int, fy: Int, outWidth: Int, outHeight: Int) -> [Float] {
        if fx == 1 && fy == 1 {
            if width == outWidth { return Array(plane[0..<(outWidth * outHeight)]) }
            var out = [Float](repeating: 0, count: outWidth * outHeight)
            for y in 0..<outHeight { for x in 0..<outWidth { out[y * outWidth + x] = plane[y * width + x] } }
            return out
        }
        let uw = max(usedWidth, 1), uh = max(usedHeight, 1)
        // Vertical pass.
        let vh = uh * fy
        var vert = [Float](repeating: 0, count: uw * vh)
        for y in 0..<uh {
            let cur = y * width
            let prev = max(y - 1, 0) * width, next = min(y + 1, uh - 1) * width
            for x in 0..<uw {
                if fy == 2 {
                    vert[(2 * y) * uw + x] = 0.75 * plane[cur + x] + 0.25 * plane[prev + x]
                    vert[(2 * y + 1) * uw + x] = 0.75 * plane[cur + x] + 0.25 * plane[next + x]
                } else {
                    for k in 0..<fy { vert[(y * fy + k) * uw + x] = plane[cur + x] }
                }
            }
        }
        // Horizontal pass, cropped to the image.
        var out = [Float](repeating: 0, count: outWidth * outHeight)
        for y in 0..<outHeight {
            let row = min(y, vh - 1) * uw
            for x in 0..<outWidth {
                if fx == 2 {
                    let sx = x / 2
                    let other = x & 1 == 0 ? max(sx - 1, 0) : min(sx + 1, uw - 1)
                    out[y * outWidth + x] = 0.75 * vert[row + min(sx, uw - 1)] + 0.25 * vert[row + other]
                } else {
                    out[y * outWidth + x] = vert[row + min(x / fx, uw - 1)]
                }
            }
        }
        return out
    }
}
