import Foundation

/// Writes palette PNGs the way oxipng optimises them: unused entries dropped, transparent entries
/// first (short tRNS), the smallest bit depth, several palette orders and row filters scored with a
/// quick deflate, then the two best compressed fully with `Deflater`.
enum PNGWriter {
    /// - Parameters:
    ///   - palette: RGBA (little-endian bytes r, g, b, a in a UInt32).
    ///   - extraChunks: ancillary chunks to keep (type and data), written before PLTE (colour) or after it.
    static func indexed(width: Int, height: Int, palette input: [UInt32], indices inputIndices: [UInt8],
                        colorChunks: [(String, Data)], otherChunks: [(String, Data)]) -> Data {
        // Drop unused entries.
        var used = [Int](repeating: 0, count: input.count)
        for i in inputIndices { used[Int(i)] += 1 }
        let kept = input.indices.filter { used[$0] > 0 }
        var palette = kept.map { input[$0] }
        var freq = kept.map { used[$0] }
        var compact = [UInt8](repeating: 0, count: input.count)
        for (n, old) in kept.enumerated() { compact[old] = UInt8(n) }
        var indices = inputIndices.map { compact[Int($0)] }

        // Candidate orders (each a permutation: new position → old index), transparent entries first.
        let n = palette.count
        func transparentFirst(_ order: [Int]) -> [Int] {
            order.filter { palette[$0] >> 24 != 255 } + order.filter { palette[$0] >> 24 == 255 }
        }
        let byFrequency = transparentFirst((0..<n).sorted { freq[$0] > freq[$1] })
        let byLuma = transparentFirst((0..<n).sorted { luma(palette[$0]) < luma(palette[$1]) })
        let byNeighbours = transparentFirst(neighbourOrder(indices, width, n, freq))
        let byColourPath = transparentFirst(colourPath(palette))
        let depth = n <= 2 ? 1 : n <= 4 ? 2 : n <= 16 ? 4 : 8

        // Score every (order, filter) pair with a quick deflate, then compress the two best fully.
        let orders = [byFrequency, byLuma, byNeighbours, byColourPath]
        let filters: [Filter] = depth == 8 ? [.none, .sub, .minSum, .bigrams] : [.none, .minSum]
        let stride = rowBytes(width, depth)
        func scanlines(_ candidate: Int) -> [UInt8] {
            let order = orders[candidate / filters.count]
            var inverse = [UInt8](repeating: 0, count: n)
            for (newIndex, old) in order.enumerated() { inverse[old] = UInt8(newIndex) }
            let rows = packRows(indices.map { inverse[Int($0)] }, width, height, depth)
            return applyFilter(filters[candidate % filters.count], rows, width: stride, height: height, bpp: 1)
        }
        let candidates = orders.count * filters.count
        var quick = [Int](repeating: .max, count: candidates)
        quick.withUnsafeMutableBufferPointer { out in
            let results = out.baseAddress!
            DispatchQueue.concurrentPerform(iterations: candidates) { c in
                results[c] = Deflater.zlib(scanlines(c), effort: 0).count
            }
        }
        let finalists = Array((0..<candidates).sorted { quick[$0] < quick[$1] }.prefix(2))
        var compressed = [Data](repeating: Data(), count: finalists.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: finalists.count) { k in
            let z = Deflater.zlib(scanlines(finalists[k]))
            lock.lock(); compressed[k] = z; lock.unlock()
        }
        let winner = compressed[0].count <= compressed[1].count ? 0 : 1
        palette = orders[finalists[winner] / filters.count].map { palette[$0] }
        let idat = compressed[winner]
        freq = []
        indices = []

        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var ihdr = Data()
        ihdr.appendBE32(UInt32(width)); ihdr.appendBE32(UInt32(height))
        ihdr.append(contentsOf: [UInt8(depth), 3, 0, 0, 0])
        appendChunk("IHDR", ihdr, to: &png)
        for (type, data) in colorChunks { appendChunk(type, data, to: &png) }
        var plte = Data()
        for c in palette { plte.append(contentsOf: [UInt8(c & 0xFF), UInt8((c >> 8) & 0xFF), UInt8((c >> 16) & 0xFF)]) }
        appendChunk("PLTE", plte, to: &png)
        if let last = palette.lastIndex(where: { $0 >> 24 != 255 }) {
            appendChunk("tRNS", Data(palette[0...last].map { UInt8($0 >> 24) }), to: &png)
        }
        for (type, data) in otherChunks { appendChunk(type, data, to: &png) }
        appendChunk("IDAT", idat, to: &png)
        appendChunk("IEND", Data(), to: &png)
        return png
    }

    private static func luma(_ c: UInt32) -> Int {
        Int(c & 0xFF) * 299 + Int((c >> 8) & 0xFF) * 587 + Int((c >> 16) & 0xFF) * 114 + Int(c >> 24) * 10
    }

    /// Modified Zeng re-indexing (as in oxipng): grow an ordered list from the pair of colours that
    /// most often touch, adding at either end the colour whose co-occurrence with the nearby end
    /// entries is highest, so neighbouring pixels get nearby indices and filters/deflate do better.
    private static func neighbourOrder(_ indices: [UInt8], _ width: Int, _ n: Int, _ freq: [Int]) -> [Int] {
        guard n > 2 else { return Array(0..<n) }
        var co = [Int](repeating: 0, count: n * n)
        indices.withUnsafeBufferPointer { idx in
            let count = idx.count
            for i in 0..<count {
                let a = Int(idx[i])
                if i % width != width - 1 { let b = Int(idx[i + 1]); if a != b { co[a * n + b] += 1; co[b * n + a] += 1 } }
                if i + width < count { let b = Int(idx[i + width]); if a != b { co[a * n + b] += 1; co[b * n + a] += 1 } }
            }
        }
        var bestPair = (0, 1), bestCount = -1
        for a in 0..<n { for b in (a + 1)..<n where co[a * n + b] > bestCount { bestCount = co[a * n + b]; bestPair = (a, b) } }
        var list = [bestPair.0, bestPair.1]
        var placed = [Bool](repeating: false, count: n)
        placed[bestPair.0] = true; placed[bestPair.1] = true
        // Scores for adding c at each end: Σ_k (L − k)·C(c, k-th entry counted from that end).
        var left = [Int](repeating: 0, count: n), right = [Int](repeating: 0, count: n), total = [Int](repeating: 0, count: n)
        for c in 0..<n where !placed[c] {
            let a = co[c * n + list[0]], b = co[c * n + list[1]]
            left[c] = 2 * a + b; right[c] = 2 * b + a; total[c] = a + b
        }
        while list.count < n {
            var best = -1, bestScore = -1, atLeft = false
            for c in 0..<n where !placed[c] {
                if left[c] > bestScore { bestScore = left[c]; best = c; atLeft = true }
                if right[c] > bestScore { bestScore = right[c]; best = c; atLeft = false }
            }
            placed[best] = true
            let newLength = list.count + 1
            if atLeft { list.insert(best, at: 0) } else { list.append(best) }
            for c in 0..<n where !placed[c] {
                let x = co[c * n + best]
                total[c] += x
                if atLeft { left[c] += newLength * x; right[c] += total[c] }
                else { right[c] += newLength * x; left[c] += total[c] }
            }
        }
        return list
    }

    /// A short path through colour space (greedy nearest neighbour from the brightest colour, then
    /// 2-opt), so similar colours get adjacent indices and the Sub filter leaves small differences.
    private static func colourPath(_ palette: [UInt32]) -> [Int] {
        let n = palette.count
        guard n > 2 else { return Array(0..<n) }
        let v = palette.map { c in SIMD4<Float>(Float(c & 0xFF), Float((c >> 8) & 0xFF), Float((c >> 16) & 0xFF), Float(c >> 24)) }
        func d(_ a: Int, _ b: Int) -> Float { let x = v[a] - v[b]; return (x * x).sum().squareRoot() }
        var path = [(0..<n).max { luma(palette[$0]) < luma(palette[$1]) }!]
        var used = [Bool](repeating: false, count: n)
        used[path[0]] = true
        while path.count < n {
            let last = path[path.count - 1]
            var best = -1, bestD = Float.greatestFiniteMagnitude
            for c in 0..<n where !used[c] { let dd = d(last, c); if dd < bestD { bestD = dd; best = c } }
            used[best] = true
            path.append(best)
        }
        // 2-opt on the open path.
        var improved = true, rounds = 0
        while improved && rounds < 20 {
            improved = false; rounds += 1
            for i in 0..<(n - 2) {
                for j in (i + 2)..<n {
                    let a = path[i], b = path[i + 1], c = path[j]
                    let before = d(a, b) + (j + 1 < n ? d(c, path[j + 1]) : 0)
                    let after = d(a, c) + (j + 1 < n ? d(b, path[j + 1]) : 0)
                    if after + 0.001 < before { path[(i + 1)...j].reverse(); improved = true }
                }
            }
        }
        return path
    }

    private static func rowBytes(_ width: Int, _ depth: Int) -> Int { (width * depth + 7) / 8 }

    private static func packRows(_ indices: [UInt8], _ width: Int, _ height: Int, _ depth: Int) -> [UInt8] {
        if depth == 8 { return indices }
        let stride = rowBytes(width, depth)
        var out = [UInt8](repeating: 0, count: stride * height)
        let perByte = 8 / depth
        for y in 0..<height {
            for x in 0..<width {
                let shift = 8 - depth * (x % perByte + 1)
                out[y * stride + x / perByte] |= indices[y * width + x] << UInt8(shift)
            }
        }
        return out
    }

    enum Filter { case none, sub, up, minSum, bigrams }

    /// Rows with their filter-type bytes. `bpp` is bytes per complete pixel (at least 1).
    static func applyFilter(_ filter: Filter, _ rows: [UInt8], width stride: Int, height: Int, bpp: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: (stride + 1) * height)
        let zero = [UInt8](repeating: 0, count: stride)
        func filtered(_ type: Int, _ y: Int) -> [UInt8] {
            var r = [UInt8](repeating: 0, count: stride)
            let cur = y * stride
            for x in 0..<stride {
                let a = x >= bpp ? rows[cur + x - bpp] : 0
                let b = y > 0 ? rows[cur - stride + x] : 0
                let c = (x >= bpp && y > 0) ? rows[cur - stride + x - bpp] : 0
                let v = rows[cur + x]
                switch type {
                case 1: r[x] = v &- a
                case 2: r[x] = v &- b
                case 3: r[x] = v &- UInt8((Int(a) + Int(b)) / 2)
                case 4:
                    let p = Int(a) + Int(b) - Int(c)
                    let pa = abs(p - Int(a)), pb = abs(p - Int(b)), pc = abs(p - Int(c))
                    r[x] = v &- (pa <= pb && pa <= pc ? a : pb <= pc ? b : c)
                default: r[x] = v
                }
            }
            return r
        }
        for y in 0..<height {
            var type = 0
            var row: [UInt8]
            switch filter {
            case .none: row = Array(rows[(y * stride)..<((y + 1) * stride)])
            case .sub: type = 1; row = filtered(1, y)
            case .up: type = 2; row = filtered(2, y)
            case .minSum, .bigrams:
                var bestScore = Int.max
                row = zero
                for t in 0...4 {
                    let candidate = filtered(t, y)
                    let score: Int
                    if filter == .minSum {
                        score = candidate.reduce(0) { $0 + min(Int($1), 256 - Int($1)) }
                    } else {
                        var seen = Set<UInt16>()
                        for k in 1..<max(candidate.count, 1) { seen.insert(UInt16(candidate[k - 1]) << 8 | UInt16(candidate[k])) }
                        score = seen.count
                    }
                    if score < bestScore { bestScore = score; type = t; row = candidate }
                }
            }
            out[y * (stride + 1)] = UInt8(type)
            out.replaceSubrange((y * (stride + 1) + 1)...(y * (stride + 1) + stride), with: row)
        }
        return out
    }

    static func appendChunk(_ type: String, _ data: Data, to png: inout Data) {
        png.appendBE32(UInt32(data.count))
        let typeBytes = Data(type.utf8)
        png.append(typeBytes)
        png.append(data)
        png.appendBE32(crc32(typeBytes + data))
    }

    private static let crcTable: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in data { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

extension Data {
    mutating func appendBE32(_ v: UInt32) {
        append(contentsOf: [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }
}
