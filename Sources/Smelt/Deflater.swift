import Foundation

/// A deflate (RFC 1951) compressor with near-optimal parsing, in the spirit of libdeflate's
/// strongest levels (which oxipng uses): every match length at every position is considered,
/// the cheapest path through the block is found with a shortest-path pass, and the symbol costs
/// are refined from the resulting Huffman codes over a few iterations.
enum Deflater {
    /// zlib-wrapped (RFC 1950) output, as PNG's IDAT expects.
    static func zlib(_ data: [UInt8], effort: Int = 2) -> Data {
        var out = Data([0x78, 0xDA])
        out.append(raw(data, effort: effort))
        var a: UInt32 = 1, b: UInt32 = 0
        var i = 0
        while i < data.count {
            let end = min(i + 5552, data.count)
            while i < end { a += UInt32(data[i]); b += a; i += 1 }
            a %= 65521; b %= 65521
        }
        let adler = (b << 16) | a
        out.append(contentsOf: [UInt8(adler >> 24), UInt8((adler >> 16) & 0xFF), UInt8((adler >> 8) & 0xFF), UInt8(adler & 0xFF)])
        return out
    }

    static func raw(_ data: [UInt8], effort: Int = 2) -> Data {
        var writer = BitWriter()
        if data.isEmpty {
            writer.bits(1, 1); writer.bits(1, 2); writer.bits(0, 7)   // final fixed block with just end-of-block
            writer.flush()
            return writer.out
        }
        data.withUnsafeBufferPointer { input in
            let finder = MatchFinder(input: input, maxChain: effort >= 2 ? 100 : effort == 1 ? 24 : 6)
            let chunk = 1 << 17
            var start = 0
            while start < input.count {
                let end = min(start + chunk, input.count)
                let matches = finder.find(start, end)
                encodeBlock(input, start, end, matches, final: end == input.count, iterations: effort >= 2 ? 4 : effort == 1 ? 2 : 1, &writer)
                start = end
            }
        }
        writer.flush()
        return writer.out
    }

    // MARK: Match finding

    /// Matches per position: for each position, increasing lengths with the smallest distance found for each.
    struct Matches {
        var offsets: [Int32]     // per position: start index into lengths/dists; count = offsets[i+1]-offsets[i]
        var lengths: [UInt16] = []
        var dists: [UInt16] = []
    }

    /// Binary-tree match finder (as in libdeflate's bt_matchfinder): positions sharing a 4-byte hash
    /// form a binary search tree ordered by their following bytes, so the longest matches are found
    /// even in long runs where hash chains degenerate. A one-entry 3-byte hash adds length-3 matches.
    private final class MatchFinder {
        let input: UnsafeBufferPointer<UInt8>
        let maxDepth: Int
        let niceLength: Int
        static let windowBits = 15
        static let window = 1 << windowBits
        static let hash3Bits = 15
        static let hash4Bits = 16
        let hash3 = UnsafeMutableBufferPointer<Int32>.allocate(capacity: 1 << hash3Bits)
        let hash4 = UnsafeMutableBufferPointer<Int32>.allocate(capacity: 1 << hash4Bits)
        let children = UnsafeMutableBufferPointer<Int32>.allocate(capacity: 2 * window)

        init(input: UnsafeBufferPointer<UInt8>, maxChain: Int) {
            self.input = input
            maxDepth = maxChain
            niceLength = maxChain >= 64 ? 258 : 128
            hash3.initialize(repeating: -1)
            hash4.initialize(repeating: -1)
            children.initialize(repeating: -1)
        }

        deinit {
            hash3.deallocate(); hash4.deallocate(); children.deallocate()
        }

        func find(_ start: Int, _ end: Int) -> Matches {
            var m = Matches(offsets: [Int32](repeating: 0, count: end - start + 1))
            m.lengths.reserveCapacity((end - start) * 2)
            m.dists.reserveCapacity((end - start) * 2)
            var skipUntil = start
            var i = start
            while i < end {
                m.offsets[i - start] = Int32(m.lengths.count)
                let recording = i >= skipUntil
                let best = advance(i, record: recording, &m, children, hash3, hash4)
                // Inside a match of nice length, positions are only inserted, not searched.
                if recording && best >= niceLength { skipUntil = i + best }
                i += 1
            }
            m.offsets[end - start] = Int32(m.lengths.count)
            return m
        }

        /// Inserts position `cur` into the tree, recording increasingly long matches when asked.
        /// Returns the longest match length found.
        @inline(__always)
        private func advance(_ cur: Int, record: Bool, _ m: inout Matches,
                             _ children: UnsafeMutableBufferPointer<Int32>,
                             _ hash3: UnsafeMutableBufferPointer<Int32>,
                             _ hash4: UnsafeMutableBufferPointer<Int32>) -> Int {
            let base = input.baseAddress!
            let n = input.count
            let maxLen = min(258, n - cur)
            let mask = MatchFinder.window - 1
            let left = 2 * (cur & mask), right = left + 1
            guard maxLen >= 4 else {
                children[left] = -1; children[right] = -1
                return 0
            }
            let cutoff = cur - MatchFinder.window + 1
            let seq4 = UnsafeRawPointer(base + cur).loadUnaligned(as: UInt32.self)
            let seq3 = seq4 & 0xFFFFFF
            let h3 = Int((seq3 &* 0x1E35A7BD) >> UInt32(32 - MatchFinder.hash3Bits))
            let h4 = Int((seq4 &* 0x1E35A7BD) >> UInt32(32 - MatchFinder.hash4Bits))
            var bestLen = 2

            let c3 = Int(hash3[h3])
            hash3[h3] = Int32(cur)
            if record && c3 >= 0 && c3 >= cutoff {
                let other = UnsafeRawPointer(base + c3).loadUnaligned(as: UInt32.self) & 0xFFFFFF
                if other == seq3 {
                    bestLen = 3
                    m.lengths.append(3)
                    m.dists.append(UInt16(cur - c3))
                }
            }

            var node = Int(hash4[h4])
            hash4[h4] = Int32(cur)
            var pendingLT = left, pendingGT = right
            if node < 0 || node < cutoff {
                children[left] = -1; children[right] = -1
                return bestLen
            }
            var bestLTLen = 0, bestGTLen = 0, len = 0
            var depth = maxDepth
            while true {
                let match = base + node
                let here = base + cur
                if match[len] == here[len] {
                    len += 1
                    while len + 8 <= maxLen {
                        let a = UnsafeRawPointer(match + len).loadUnaligned(as: UInt64.self)
                        let b = UnsafeRawPointer(here + len).loadUnaligned(as: UInt64.self)
                        if a != b { len += (a ^ b).trailingZeroBitCount >> 3; break }
                        len += 8
                    }
                    if len + 8 > maxLen { while len < maxLen && match[len] == here[len] { len += 1 } }
                    len = min(len, maxLen)
                    if len > bestLen {
                        bestLen = len
                        if record {
                            m.lengths.append(UInt16(len))
                            m.dists.append(UInt16(cur - node))
                        }
                    }
                    if len >= maxLen || len >= niceLength {
                        children[pendingLT] = children[2 * (node & mask)]
                        children[pendingGT] = children[2 * (node & mask) + 1]
                        return bestLen
                    }
                }
                if match[len] < here[len] {
                    children[pendingLT] = Int32(node)
                    pendingLT = 2 * (node & mask) + 1
                    node = Int(children[pendingLT])
                    bestLTLen = len
                    if bestGTLen < len { len = bestGTLen }
                } else {
                    children[pendingGT] = Int32(node)
                    pendingGT = 2 * (node & mask)
                    node = Int(children[pendingGT])
                    bestGTLen = len
                    if bestLTLen < len { len = bestLTLen }
                }
                depth -= 1
                if node < 0 || node < cutoff || depth == 0 {
                    children[pendingLT] = -1
                    children[pendingGT] = -1
                    return bestLen
                }
            }
        }
    }

    // MARK: Symbols

    static let lengthBase: [Int] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
                                    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    static let lengthExtra: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
                                     3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    static let distBase: [Int] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
                                  257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
                                  8193, 12289, 16385, 24577]
    static let distExtra: [Int] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
                                   7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]

    /// Length (3…258) → index into lengthBase.
    static let lengthSlot: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 259)
        for s in 0..<29 {
            let hi = s == 28 ? 258 : (s + 1 < 29 ? lengthBase[s + 1] - 1 : 258)
            for l in lengthBase[s]...min(hi, 258) { t[l] = UInt8(s) }
        }
        t[258] = 28
        return t
    }()

    @inline(__always) static func distSlot(_ d: Int) -> Int {
        if d <= 4 { return d - 1 }
        let msb = Int.bitWidth - 1 - (d - 1).leadingZeroBitCount
        return 2 * msb + (((d - 1) >> (msb - 1)) & 1)
    }

    // MARK: Parsing and block encoding

    private static func encodeBlock(_ input: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ m: Matches,
                                    final: Bool, iterations: Int, _ writer: inout BitWriter) {
        let n = end - start
        // Initial costs: literals from byte statistics, lengths/distances from a flat guess.
        var litFreq = [Int](repeating: 0, count: 286)
        for i in start..<end { litFreq[Int(input[i])] += 1 }
        var litCost = [Int32](repeating: 0, count: 286)
        for s in 0..<256 {
            let p = Double(max(litFreq[s], 1)) / Double(n)
            litCost[s] = Int32((-log2(p)).rounded() + 0.5).clamped(1, 15)
        }
        for s in 256..<286 { litCost[s] = 7 }
        var distCost = [Int32](repeating: 6, count: 30)

        var best: (symbols: [UInt32], size: Int, lit: [UInt8], dist: [UInt8])?
        var cost = [Int32](repeating: 0, count: n + 1)
        var choiceLen = [UInt16](repeating: 0, count: n + 1)
        var choiceDist = [UInt16](repeating: 0, count: n + 1)

        for _ in 0..<iterations {
            // Per-length cost table for this iteration.
            var lenCost = [Int32](repeating: 0, count: 259)
            for l in 3...258 {
                let s = Int(lengthSlot[l])
                lenCost[l] = litCost[257 + s] + Int32(lengthExtra[s])
            }
            var dCost = [Int32](repeating: 0, count: 30)
            for s in 0..<30 { dCost[s] = distCost[s] + Int32(distExtra[s]) }

            cost[n] = 0
            m.offsets.withUnsafeBufferPointer { offs in
                m.lengths.withUnsafeBufferPointer { lens in
                    m.dists.withUnsafeBufferPointer { dists in
                        cost.withUnsafeMutableBufferPointer { cost in
                            var i = n - 1
                            while i >= 0 {
                                var bestCost = litCost[Int(input[start + i])] + cost[i + 1]
                                var bl: UInt16 = 0, bd: UInt16 = 0
                                var prevLen = 2
                                for j in Int(offs[i])..<Int(offs[i + 1]) {
                                    let L = min(Int(lens[j]), n - i)
                                    let d = Int(dists[j])
                                    let dc = dCost[distSlot(d)]
                                    if L > prevLen {
                                        for l in (prevLen + 1)...L {
                                            let c = lenCost[l] + dc + cost[i + l]
                                            if c < bestCost { bestCost = c; bl = UInt16(l); bd = UInt16(d) }
                                        }
                                        prevLen = L
                                    }
                                }
                                cost[i] = bestCost
                                choiceLen[i] = bl
                                choiceDist[i] = bd
                                i -= 1
                            }
                        }
                    }
                }
            }
            // Walk the path, collecting symbols and frequencies.
            var symbols: [UInt32] = []
            symbols.reserveCapacity(n)
            var lf = [Int](repeating: 0, count: 286), df = [Int](repeating: 0, count: 30)
            var i = 0
            while i < n {
                let l = Int(choiceLen[i])
                if l == 0 {
                    symbols.append(UInt32(input[start + i]))
                    lf[Int(input[start + i])] += 1
                    i += 1
                } else {
                    let d = Int(choiceDist[i])
                    symbols.append(UInt32(l) << 16 | UInt32(d) | 0x8000_0000)
                    lf[257 + Int(lengthSlot[l])] += 1
                    df[distSlot(d)] += 1
                    i += l
                }
            }
            lf[256] = 1
            let litLengths = huffmanLengths(lf, limit: 15)
            let distLengths = huffmanLengths(df.allSatisfy { $0 == 0 } ? [1] + [Int](repeating: 0, count: 29) : df, limit: 15)
            let size = blockSize(symbols, litLengths, distLengths)
            if best == nil || size < best!.size { best = (symbols, size, litLengths, distLengths) }
            // Costs for the next round come from these codes; unused symbols get a pessimistic cost.
            for s in 0..<286 { litCost[s] = litLengths[s] > 0 ? Int32(litLengths[s]) : 15 }
            for s in 0..<30 { distCost[s] = distLengths[s] > 0 ? Int32(distLengths[s]) : 15 }
        }
        guard let chosen = best else { return }

        // Compare with a fixed-code block and a stored block.
        let fixedLit: [UInt8] = (0..<288).map { $0 < 144 ? 8 : $0 < 256 ? 9 : $0 < 280 ? 7 : 8 }
        let fixedDist = [UInt8](repeating: 5, count: 30)
        let fixedSize = 3 + symbolsSize(chosen.symbols, Array(fixedLit[0..<286]), fixedDist) + 7
        let storedSize = (n / 65535 + 1) * 40 + n * 8 + 8
        if storedSize < min(fixedSize, chosen.size) {
            writeStored(input, start, end, final: final, &writer)
        } else if fixedSize <= chosen.size {
            writer.bits(final ? 1 : 0, 1)
            writer.bits(1, 2)
            writeSymbols(chosen.symbols, Array(fixedLit[0..<286]), fixedDist, &writer)
            writeCode(256, codes(fixedLit)[256], fixedLit[256], &writer)
        } else {
            writer.bits(final ? 1 : 0, 1)
            writer.bits(2, 2)
            writeDynamicHeader(chosen.lit, chosen.dist, &writer)
            writeSymbols(chosen.symbols, chosen.lit, chosen.dist, &writer)
            let litCodes = codes(chosen.lit)
            writeCode(256, litCodes[256], chosen.lit[256], &writer)
        }
    }

    private static func writeStored(_ input: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, final: Bool, _ writer: inout BitWriter) {
        var p = start
        repeat {
            let len = min(65535, end - p)
            let last = final && p + len == end
            writer.bits(last ? 1 : 0, 1)
            writer.bits(0, 2)
            writer.alignToByte()
            writer.out.append(contentsOf: [UInt8(len & 0xFF), UInt8(len >> 8), UInt8(~len & 0xFF), UInt8((~len >> 8) & 0xFF)])
            writer.out.append(contentsOf: input[p..<(p + len)])
            p += len
        } while p < end
    }

    // MARK: Huffman codes

    /// Code lengths limited to `limit` bits (miniz's method: build, then rebalance the length counts).
    static func huffmanLengths(_ freq: [Int], limit: Int) -> [UInt8] {
        var lengths = [UInt8](repeating: 0, count: freq.count)
        let used = freq.indices.filter { freq[$0] > 0 }
        if used.isEmpty { return lengths }
        if used.count == 1 { lengths[used[0]] = 1; return lengths }
        // Huffman tree via two queues over sorted leaves.
        let leaves = used.sorted { freq[$0] < freq[$1] || (freq[$0] == freq[$1] && $0 < $1) }
        var weight = leaves.map { freq[$0] }
        var parent = [Int](repeating: -1, count: leaves.count * 2)
        var nodeWeight = weight + [Int](repeating: 0, count: leaves.count)
        var li = 0, ni = leaves.count, next = leaves.count
        func takeMin() -> Int {
            if li < leaves.count && (ni >= next || nodeWeight[li] <= nodeWeight[ni]) { li += 1; return li - 1 }
            ni += 1
            return ni - 1
        }
        while next < leaves.count * 2 - 1 {
            let a = takeMin(), b = takeMin()
            nodeWeight[next] = nodeWeight[a] + nodeWeight[b]
            parent[a] = next
            parent[b] = next
            next += 1
        }
        _ = weight
        weight = []
        var depth = [Int](repeating: 0, count: next)
        var counts = [Int](repeating: 0, count: 64)
        for node in stride(from: next - 2, through: 0, by: -1) { depth[node] = depth[parent[node]] + 1 }
        for i in 0..<leaves.count { counts[min(depth[i], 63)] += 1 }
        // Enforce the limit.
        for l in (limit + 1)..<64 { counts[limit] += counts[l]; counts[l] = 0 }
        var total = 0
        for l in 1...limit { total += counts[l] << (limit - l) }
        while total > 1 << limit {
            counts[limit] -= 1
            for l in stride(from: limit - 1, through: 1, by: -1) where counts[l] > 0 {
                counts[l] -= 1
                counts[l + 1] += 2
                break
            }
            total -= 1
        }
        // Longest codes go to the least frequent symbols.
        var idx = 0
        for l in stride(from: limit, through: 1, by: -1) {
            for _ in 0..<counts[l] { lengths[leaves[idx]] = UInt8(l); idx += 1 }
        }
        return lengths
    }

    static func codes(_ lengths: [UInt8]) -> [UInt16] {
        var blCount = [Int](repeating: 0, count: 16)
        for l in lengths where l > 0 { blCount[Int(l)] += 1 }
        var nextCode = [Int](repeating: 0, count: 16)
        var code = 0
        for bits in 1...15 { code = (code + blCount[bits - 1]) << 1; nextCode[bits] = code }
        var out = [UInt16](repeating: 0, count: lengths.count)
        for (s, l) in lengths.enumerated() where l > 0 {
            // Deflate sends Huffman codes most-significant bit first; our writer is LSB-first, so reverse.
            var c = nextCode[Int(l)], r = 0
            for _ in 0..<Int(l) { r = (r << 1) | (c & 1); c >>= 1 }
            out[s] = UInt16(r)
            nextCode[Int(l)] += 1
        }
        return out
    }

    // MARK: Sizes and output

    private static func symbolsSize(_ symbols: [UInt32], _ lit: [UInt8], _ dist: [UInt8]) -> Int {
        var bits = 0
        for s in symbols {
            if s & 0x8000_0000 == 0 {
                bits += Int(lit[Int(s)])
            } else {
                let l = Int((s >> 16) & 0x7FFF), d = Int(s & 0xFFFF)
                let ls = Int(lengthSlot[l]), ds = distSlot(d)
                bits += Int(lit[257 + ls]) + lengthExtra[ls] + Int(dist[ds]) + distExtra[ds]
            }
        }
        return bits + Int(lit[256])
    }

    private static func blockSize(_ symbols: [UInt32], _ lit: [UInt8], _ dist: [UInt8]) -> Int {
        3 + headerSize(lit, dist) + symbolsSize(symbols, lit, dist)
    }

    private static let codeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    /// Run-length coded code lengths: (symbol, extra value, extra bit count).
    private static func runLengths(_ lengths: [UInt8]) -> [(Int, Int, Int)] {
        var out: [(Int, Int, Int)] = []
        var i = 0
        while i < lengths.count {
            let v = lengths[i]
            var run = 1
            while i + run < lengths.count && lengths[i + run] == v { run += 1 }
            var r = run
            if v == 0 {
                while r >= 11 { let k = min(r, 138); out.append((18, k - 11, 7)); r -= k }
                if r >= 3 { out.append((17, r - 3, 3)); r = 0 }
                while r > 0 { out.append((0, 0, 0)); r -= 1 }
            } else {
                out.append((Int(v), 0, 0))
                r -= 1
                while r >= 3 { let k = min(r, 6); out.append((16, k - 3, 2)); r -= k }
                while r > 0 { out.append((Int(v), 0, 0)); r -= 1 }
            }
            i += run
        }
        return out
    }

    private static func headerParts(_ lit: [UInt8], _ dist: [UInt8]) -> (hlit: Int, hdist: Int, rle: [(Int, Int, Int)], clLengths: [UInt8], hclen: Int) {
        var hlit = 286
        while hlit > 257 && lit[hlit - 1] == 0 { hlit -= 1 }
        var hdist = 30
        while hdist > 1 && dist[hdist - 1] == 0 { hdist -= 1 }
        let rle = runLengths(Array(lit[0..<hlit]) + Array(dist[0..<hdist]))
        var clFreq = [Int](repeating: 0, count: 19)
        for (s, _, _) in rle { clFreq[s] += 1 }
        let clLengths = huffmanLengths(clFreq, limit: 7)
        var hclen = 19
        while hclen > 4 && clLengths[codeLengthOrder[hclen - 1]] == 0 { hclen -= 1 }
        return (hlit, hdist, rle, clLengths, hclen)
    }

    private static func headerSize(_ lit: [UInt8], _ dist: [UInt8]) -> Int {
        let h = headerParts(lit, dist)
        var bits = 5 + 5 + 4 + 3 * h.hclen
        for (s, _, eb) in h.rle { bits += Int(h.clLengths[s]) + eb }
        return bits
    }

    private static func writeDynamicHeader(_ lit: [UInt8], _ dist: [UInt8], _ writer: inout BitWriter) {
        let h = headerParts(lit, dist)
        writer.bits(h.hlit - 257, 5)
        writer.bits(h.hdist - 1, 5)
        writer.bits(h.hclen - 4, 4)
        for i in 0..<h.hclen { writer.bits(Int(h.clLengths[codeLengthOrder[i]]), 3) }
        let clCodes = codes(h.clLengths)
        for (s, extra, eb) in h.rle {
            writeCode(s, clCodes[s], h.clLengths[s], &writer)
            if eb > 0 { writer.bits(extra, eb) }
        }
    }

    @inline(__always) private static func writeCode(_ symbol: Int, _ code: UInt16, _ length: UInt8, _ writer: inout BitWriter) {
        writer.bits(Int(code), Int(length))
    }

    private static func writeSymbols(_ symbols: [UInt32], _ lit: [UInt8], _ dist: [UInt8], _ writer: inout BitWriter) {
        let litCodes = codes(lit), distCodes = codes(dist)
        for s in symbols {
            if s & 0x8000_0000 == 0 {
                writer.bits(Int(litCodes[Int(s)]), Int(lit[Int(s)]))
            } else {
                let l = Int((s >> 16) & 0x7FFF), d = Int(s & 0xFFFF)
                let ls = Int(lengthSlot[l]), ds = distSlot(d)
                writer.bits(Int(litCodes[257 + ls]), Int(lit[257 + ls]))
                if lengthExtra[ls] > 0 { writer.bits(l - lengthBase[ls], lengthExtra[ls]) }
                writer.bits(Int(distCodes[ds]), Int(dist[ds]))
                if distExtra[ds] > 0 { writer.bits(d - distBase[ds], distExtra[ds]) }
            }
        }
    }

    struct BitWriter {
        var out = Data()
        var acc: UInt64 = 0
        var count = 0

        @inline(__always) mutating func bits(_ value: Int, _ n: Int) {
            guard n > 0 else { return }
            acc |= (UInt64(truncatingIfNeeded: value) & ((1 << UInt64(n)) - 1)) << UInt64(count)
            count += n
            if count >= 32 {
                var word = UInt32(truncatingIfNeeded: acc).littleEndian
                withUnsafeBytes(of: &word) { out.append(contentsOf: $0) }
                acc >>= 32
                count -= 32
            }
        }

        mutating func alignToByte() {
            while count % 8 != 0 { bits(0, 1) }
            while count > 0 { out.append(UInt8(acc & 0xFF)); acc >>= 8; count -= 8 }
        }

        mutating func flush() { alignToByte() }
    }
}

private extension Int32 {
    func clamped(_ lo: Int32, _ hi: Int32) -> Int32 { Swift.max(lo, Swift.min(hi, self)) }
}
