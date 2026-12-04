import Foundation

/// Reduces an RGBA image to at most 256 colours, the way pngquant does: a perceptually
/// weighted median cut refined with k-means, a quality target that lets simple images use fewer
/// colours, and Floyd–Steinberg dithering that is toned down on sharp edges.
enum PaletteQuantizer {
    struct Result {
        /// RGBA, non-premultiplied.
        var palette: [UInt32]
        var indices: [UInt8]
    }

    /// - Parameters:
    ///   - pixels: RGBA8, non-premultiplied, `width * height * 4` bytes.
    ///   - maxQuality: pngquant's upper quality bound (0–100). Below 100, fewer colours are used
    ///     when they already reach that quality.
    ///   - maxColors: at most 256.
    ///   - speed: pngquant's speed (1–10); lower runs more palette refinement trials.
    static func quantize(_ pixels: [UInt8], width: Int, height: Int, maxQuality: Int, maxColors: Int = 256,
                         speed: Int = 4, dither: Bool = true) -> Result {
        let count = width * height
        // Contrast maps (libimagequant): noise lowers a pixel's weight in the histogram, edges limit dithering.
        let maps = width >= 4 && height >= 4 ? contrastMaps(pixels, width, height) : nil

        // 1. Histogram of exact colours (fully transparent pixels collapse to one colour).
        var histogram = Histogram(capacity: min(count, 1 << 20))
        pixels.withUnsafeBufferPointer { px in
            let words = UnsafeRawPointer(px.baseAddress!).assumingMemoryBound(to: UInt32.self)
            if let noise = maps?.noise {
                for i in 0..<count { histogram.add(normalised(words[i]), weight: Int32(noise[i])) }
            } else {
                for i in 0..<count { histogram.add(normalised(words[i]), weight: 1) }
            }
        }
        // Few enough colours: keep them exactly.
        if histogram.count <= maxColors {
            let colors = histogram.entries().sorted { $0.count > $1.count }.map(\.color)
            var lookup: [UInt32: UInt8] = [:]
            for (i, c) in colors.enumerated() { lookup[c] = UInt8(i) }
            var indices = [UInt8](repeating: 0, count: count)
            pixels.withUnsafeBufferPointer { px in
                let words = UnsafeRawPointer(px.baseAddress!).assumingMemoryBound(to: UInt32.self)
                for i in 0..<count { indices[i] = lookup[normalised(words[i])]! }
            }
            return Result(palette: colors, indices: indices)
        }

        // 2. Weighted colour points in the internal space. Large histograms are merged on a coarser grid.
        var entries = histogram.entries()
        histogram = Histogram(capacity: 0)
        if entries.count > 1 << 16 { entries = coarsen(entries, mask: 0xFCFC_FCFC) }
        if entries.count > 1 << 16 { entries = coarsen(entries, mask: 0xF8F8_F8F8) }
        var items = entries.map { e -> Item in
            let w = Float(e.count)
            return Item(color: toInternal(e.color), perceptual: w, adjusted: w)
        }
        entries = []

        // 3–4. Median cut and k-means in pngquant's feedback loop.
        var palette = findPalette(&items, maxColors: maxColors, targetMSE: qualityToMSE(maxQuality), speed: speed)

        // 5. Remap: plain nearest colour (with a last k-means step over the whole image), then
        //    Floyd–Steinberg where the image needs it.
        var indices = [UInt8](repeating: 0, count: count)
        remap(pixels, width, height, &palette, dither: dither, edges: maps?.edges, into: &indices)

        // Back to 8-bit RGBA, merging colours that round to the same value.
        var outPalette = palette.map(fromInternal)
        var firstIndex: [UInt32: UInt8] = [:]
        var remapTable = [UInt8](repeating: 0, count: outPalette.count)
        var unique: [UInt32] = []
        for (i, c) in outPalette.enumerated() {
            if let existing = firstIndex[c] { remapTable[i] = existing; continue }
            firstIndex[c] = UInt8(unique.count)
            remapTable[i] = UInt8(unique.count)
            unique.append(c)
        }
        if unique.count < outPalette.count {
            for i in 0..<count { indices[i] = remapTable[Int(indices[i])] }
            outPalette = unique
        }
        return Result(palette: outPalette, indices: indices)
    }

    // MARK: Colour space

    /// Internal colour: gamma-adjusted (≈ linear-light), premultiplied, channel-weighted like libimagequant.
    private static let weightR: Float = 0.5, weightG: Float = 1.0, weightB: Float = 0.45, weightA: Float = 0.625
    private static let gammaLUT: [Float] = (0..<256).map { powf(Float($0) / 255, 0.5499 / 0.45455) }

    @inline(__always) static func normalised(_ c: UInt32) -> UInt32 {
        // Little-endian RGBA bytes: alpha is the top byte.
        (c >> 24) == 0 ? 0 : c
    }

    @inline(__always) static func toInternal(_ c: UInt32) -> SIMD4<Float> {
        let a = Float(c >> 24) / 255
        let r = gammaLUT[Int(c & 0xFF)], g = gammaLUT[Int((c >> 8) & 0xFF)], b = gammaLUT[Int((c >> 16) & 0xFF)]
        return SIMD4(r * a * weightR, g * a * weightG, b * a * weightB, a * weightA)
    }

    static func fromInternal(_ v: SIMD4<Float>) -> UInt32 {
        let a = max(0, min(1, v.w / weightA))
        if a < 0.5 / 255 { return 0 }
        func channel(_ x: Float, _ w: Float) -> UInt32 {
            let linear = max(0, min(1, x / w / a))
            return UInt32(max(0, min(255, (powf(linear, 0.45455 / 0.5499) * 255).rounded())))
        }
        return channel(v.x, weightR) | channel(v.y, weightG) << 8 | channel(v.z, weightB) << 16 | UInt32((a * 255).rounded()) << 24
    }

    /// libimagequant's colour difference: per channel the worse of the difference over black and over white.
    @inline(__always) static func difference(_ p: SIMD4<Float>, _ q: SIMD4<Float>) -> Float {
        let alphas = (q.w - p.w) * (1 / weightA)
        let black = p - q
        let whiteR = black.x + alphas * weightR, whiteG = black.y + alphas * weightG, whiteB = black.z + alphas * weightB
        return max(black.x * black.x, whiteR * whiteR) + max(black.y * black.y, whiteG * whiteG)
            + max(black.z * black.z, whiteB * whiteB)
    }

    /// pngquant's quality → mean squared error target (in the internal space).
    static func qualityToMSE(_ quality: Int) -> Float {
        if quality <= 0 { return .greatestFiniteMagnitude }
        if quality >= 100 { return 0 }
        let q = Double(quality)
        let fudge = max(0, 0.016 / (0.001 + q) - 0.001)
        return Float(0.45 * (fudge + 2.5 / pow(210 + q, 1.2) * (100.1 - q) / 100))
    }

    // MARK: Histogram

    struct Entry { var color: UInt32; var count: Int }

    /// Open-addressing hash map from colour to count.
    struct Histogram {
        private var keys: [UInt32]
        private var counts: [Int32]
        private var used: [Bool]
        private(set) var count = 0
        private var mask: Int

        init(capacity: Int) {
            var size = 1024
            while size < capacity * 2 { size <<= 1 }
            keys = [UInt32](repeating: 0, count: size)
            counts = [Int32](repeating: 0, count: size)
            used = [Bool](repeating: false, count: size)
            mask = size - 1
        }

        mutating func add(_ c: UInt32, weight: Int32) {
            var i = Int((c &* 0x9E3779B1) >> 8) & mask
            while used[i] {
                if keys[i] == c { counts[i] &+= weight; return }
                i = (i + 1) & mask
            }
            used[i] = true
            keys[i] = c
            counts[i] = weight
            count += 1
            if count * 2 > keys.count { grow() }
        }

        private mutating func grow() {
            let old = entries()
            let size = keys.count * 2
            keys = [UInt32](repeating: 0, count: size)
            counts = [Int32](repeating: 0, count: size)
            used = [Bool](repeating: false, count: size)
            mask = size - 1
            count = 0
            for e in old {
                var i = Int((e.color &* 0x9E3779B1) >> 8) & mask
                while used[i] { i = (i + 1) & mask }
                used[i] = true; keys[i] = e.color; counts[i] = Int32(e.count); count += 1
            }
        }

        func entries() -> [Entry] {
            var out: [Entry] = []
            out.reserveCapacity(count)
            for i in 0..<keys.count where used[i] { out.append(Entry(color: keys[i], count: Int(counts[i]))) }
            return out
        }
    }

    /// Merges colours on a coarser grid (keeping their weighted mean) when there are too many to cluster quickly.
    private static func coarsen(_ entries: [Entry], mask: UInt32) -> [Entry] {
        struct Acc { var r = 0, g = 0, b = 0, a = 0, n = 0 }
        var buckets: [UInt32: Acc] = [:]
        buckets.reserveCapacity(entries.count / 4)
        for e in entries {
            let c = e.color
            let key = c & mask
            var acc = buckets[key] ?? Acc()
            acc.r += Int(c & 0xFF) * e.count
            acc.g += Int((c >> 8) & 0xFF) * e.count
            acc.b += Int((c >> 16) & 0xFF) * e.count
            acc.a += Int(c >> 24) * e.count
            acc.n += e.count
            buckets[key] = acc
        }
        return buckets.values.map { acc in
            let n = acc.n
            let c = UInt32((acc.r + n / 2) / n) | UInt32((acc.g + n / 2) / n) << 8
                | UInt32((acc.b + n / 2) / n) << 16 | UInt32((acc.a + n / 2) / n) << 24
            return Entry(color: c, count: n)
        }
    }

    // MARK: Palette search (libimagequant's find_best_palette, mediancut and kmeans)

    struct Item {
        var color: SIMD4<Float>
        var perceptual: Float
        var adjusted: Float
    }

    private static func findPalette(_ items: inout [Item], maxColors: Int, targetMSE: Float, speed: Int) -> [SIMD4<Float>] {
        let totalWeight = items.reduce(Float(0)) { $0 + $1.perceptual }
        var trialsLeft = max(0, 56 - 9 * speed)
        var maxColors = maxColors
        var overshoot: Float = trialsLeft > 0 ? 1.05 : 1
        var failsInARow = 0
        var best: [SIMD4<Float>]?
        var bestError = Float.greatestFiniteMagnitude
        let maxMSEPerColor = max(90.0 / 65536, targetMSE) * 1.2
        while true {
            var palette = medianCut(&items, maxColors: maxColors, targetMSE: targetMSE * overshoot,
                                    maxMSE: maxMSEPerColor, totalWeight: totalWeight)
            if trialsLeft <= 0 { if best == nil { best = palette }; break }
            let firstRunOfTarget = best == nil && targetMSE > 0
            let error = kmeansIteration(&items, &palette, adjustWeights: !firstRunOfTarget, totalWeight: totalWeight)
            if best == nil || error < bestError || (error <= targetMSE && palette.count < maxColors) {
                if error < targetMSE && error > 0 { overshoot = min(overshoot * 1.25, targetMSE / error) }
                bestError = error
                maxColors = min(maxColors, palette.count + 1)
                best = palette
                failsInARow = 0
            } else {
                failsInARow += 1
                overshoot = 1
                trialsLeft -= 5 + failsInARow
            }
            trialsLeft -= 1
        }
        var palette = best!
        // Final k-means.
        let iterations = max(0, 8 - speed)
        let total = iterations + iterations * iterations / 2
        let limit = 1 / Float(1 << (23 - speed))
        var previous = Float.greatestFiniteMagnitude
        for _ in 0..<total {
            let error = kmeansIteration(&items, &palette, adjustWeights: false, totalWeight: totalWeight)
            if previous - error < previous * limit { break }
            previous = error
        }
        return palette
    }

    private struct Box {
        var start: Int
        var end: Int
        var color: SIMD4<Float>
        var variance: SIMD4<Float>
        var sum: Float          // adjusted weight
        var maxError: Float
        var totalError: Float   // perceptual-weighted error, < 0 until computed
    }

    private static func makeBox(_ items: UnsafeMutableBufferPointer<Item>, _ start: Int, _ end: Int) -> Box {
        var sum = SIMD4<Float>(repeating: 0), w: Float = 0
        for i in start..<end { sum += items[i].color * items[i].adjusted; w += items[i].adjusted }
        let mean = w > 0 ? sum / w : items[start].color
        var variance = SIMD4<Float>(repeating: 0), maxError: Float = 0
        for i in start..<end {
            let d = items[i].color - mean
            variance += d * d * items[i].adjusted
            maxError = max(maxError, difference(mean, items[i].color))
        }
        return Box(start: start, end: end, color: mean, variance: w > 0 ? variance / w : variance,
                   sum: w, maxError: maxError, totalError: -1)
    }

    private static func medianCut(_ items: inout [Item], maxColors: Int, targetMSE: Float, maxMSE: Float,
                                  totalWeight: Float) -> [SIMD4<Float>] {
        items.withUnsafeMutableBufferPointer { items in
            var boxes = [makeBox(items, 0, items.count)]
            while boxes.count < maxColors {
                // Boxes whose worst colour is far off get split first; the limit rises as colours run out.
                let currentMaxMSE = maxMSE + Float(boxes.count) / Float(maxColors) * 16 * maxMSE
                var bi = -1, maxSum: Float = 0
                for (i, b) in boxes.enumerated() where b.end - b.start >= 2 {
                    let cv = max(b.variance.x, b.variance.y, b.variance.z)
                    var score = b.sum * max(b.variance.w, cv)
                    if b.maxError > currentMaxMSE { score *= b.maxError / currentMaxMSE }
                    if score > maxSum { maxSum = score; bi = i }
                }
                if bi < 0 { break }
                let box = boxes[bi]
                // Sort along the channel of largest variance and split where the sum of
                // sqrt(weight) × distance from the box colour reaches half.
                let v = box.variance
                let axis = v.x >= v.y && v.x >= v.z && v.x >= v.w ? 0 : v.y >= v.z && v.y >= v.w ? 1 : v.z >= v.w ? 2 : 3
                var slice = UnsafeMutableBufferPointer(rebasing: items[box.start..<box.end])
                slice.sort { $0.color[axis] < $1.color[axis] }
                var total: Float = 0
                for i in box.start..<box.end { total += items[i].adjusted.squareRoot() * difference(box.color, items[i].color) }
                var acc: Float = 0, breakAt = box.start
                for i in box.start..<box.end {
                    acc += items[i].adjusted.squareRoot() * difference(box.color, items[i].color)
                    breakAt = i
                    if acc >= total / 2 { break }
                }
                breakAt = max(box.start + 1, min(box.end - 1, breakAt + 1))
                boxes[bi] = makeBox(items, box.start, breakAt)
                boxes.append(makeBox(items, breakAt, box.end))

                if targetMSE > 0 {
                    let limit = targetMSE * totalWeight
                    var error: Float = 0, below = true
                    for k in boxes.indices {
                        if boxes[k].totalError < 0 {
                            var e: Float = 0
                            let c = boxes[k].color
                            for i in boxes[k].start..<boxes[k].end { e += difference(c, items[i].color) * items[i].perceptual }
                            boxes[k].totalError = e
                        }
                        error += boxes[k].totalError
                        if error > limit { below = false; break }
                    }
                    if below { break }
                }
            }
            return boxes.map(\.color)
        }
    }

    @inline(__always) private static func nearest(_ c: SIMD4<Float>, _ palette: UnsafeBufferPointer<SIMD4<Float>>) -> (Int, Float) {
        var best = 0, bestD = Float.greatestFiniteMagnitude
        for j in 0..<palette.count {
            let dd = difference(c, palette[j])
            if dd < bestD { bestD = dd; best = j }
        }
        return (best, bestD)
    }

    /// One k-means step. With `adjustWeights`, colours that would be badly represented (judged by
    /// where dithering would push them) gain weight for the next median cut. Returns the mean error.
    private static func kmeansIteration(_ items: inout [Item], _ palette: inout [SIMD4<Float>], adjustWeights: Bool,
                                        totalWeight: Float) -> Float {
        let n = palette.count
        let chunks = max(1, min(8, items.count / 4096))
        var sums = [[SIMD4<Float>]](repeating: [SIMD4<Float>](repeating: .zero, count: n), count: chunks)
        var weights = [[Float]](repeating: [Float](repeating: 0, count: n), count: chunks)
        var errors = [Double](repeating: 0, count: chunks)
        let lock = NSLock()
        items.withUnsafeMutableBufferPointer { items in
            palette.withUnsafeBufferPointer { pal in
                let count = items.count
                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                    var s = [SIMD4<Float>](repeating: .zero, count: n)
                    var w = [Float](repeating: 0, count: n)
                    var e: Double = 0
                    for i in (count * chunk / chunks)..<(count * (chunk + 1) / chunks) {
                        let c = items[i].color
                        var (j, diff) = nearest(c, pal)
                        if adjustWeights {
                            diff = nearest(c + c - pal[j], pal).1
                            items[i].adjusted = (items[i].perceptual + 2 * items[i].adjusted) * (0.5 + diff)
                        }
                        e += Double(diff * items[i].perceptual)
                        s[j] += c * items[i].adjusted
                        w[j] += items[i].adjusted
                    }
                    lock.lock(); sums[chunk] = s; weights[chunk] = w; errors[chunk] = e; lock.unlock()
                }
            }
        }
        for j in 0..<n {
            var s = SIMD4<Float>.zero, w: Float = 0
            for k in 0..<chunks { s += sums[k][j]; w += weights[k][j] }
            if w > 0 { palette[j] = s / w }
        }
        return Float(errors.reduce(0, +) / Double(totalWeight))
    }

    // MARK: Contrast maps

    /// libimagequant's `contrast_maps`: per pixel, a noise weight (80–255, lower in noisy areas) and an
    /// edge value (0 on hard edges, 255 in flat areas).
    private static func contrastMaps(_ pixels: [UInt8], _ cols: Int, _ rows: Int) -> (noise: [UInt8], edges: [UInt8]) {
        let count = cols * rows
        var noise = [UInt8](repeating: 0, count: count)
        var edges = [UInt8](repeating: 0, count: count)
        func row(_ y: Int) -> [SIMD4<Float>] {
            (0..<cols).map { x in
                let i = (y * cols + x) * 4
                let a = Float(pixels[i + 3]) / 255
                return SIMD4(gammaLUT[Int(pixels[i])] * a, gammaLUT[Int(pixels[i + 1])] * a, gammaLUT[Int(pixels[i + 2])] * a, a)
            }
        }
        var prevRow = row(0), currRow = prevRow, nextRow = prevRow
        for j in 0..<rows {
            prevRow = currRow
            currRow = nextRow
            nextRow = row(min(rows - 1, j + 1))
            var curr = currRow[0], next = curr, prev = curr
            for i in 0..<cols {
                prev = curr
                curr = next
                next = currRow[min(cols - 1, i + 1)]
                let h = absolute(prev + next - curr * 2)
                let v = absolute(prevRow[i] + nextRow[i] - curr * 2)
                let horiz = h.max(), vert = v.max()
                let edge = max(horiz, vert)
                var z = edge - abs(horiz - vert) * 0.5
                z = 1 - max(z, min(horiz, vert))
                z *= z
                z *= z
                noise[j * cols + i] = UInt8(min(255, 80 + Int(max(0, z) * 176)))
                let e = 255 - Int(edge * 256)
                edges[j * cols + i] = UInt8(max(0, min(255, e)))
            }
        }
        var tmp = [UInt8](repeating: 0, count: count)
        neighbourhood(noise, &tmp, cols, rows, max)
        neighbourhood(tmp, &noise, cols, rows, max)
        blur(&noise, &tmp, cols, rows, 3)
        neighbourhood(noise, &tmp, cols, rows, max)
        neighbourhood(tmp, &noise, cols, rows, min)
        neighbourhood(noise, &tmp, cols, rows, min)
        neighbourhood(tmp, &noise, cols, rows, min)
        neighbourhood(edges, &tmp, cols, rows, min)
        neighbourhood(tmp, &edges, cols, rows, max)
        for i in 0..<count { edges[i] = min(noise[i], edges[i]) }
        return (noise, edges)
    }

    /// liq_max3 / liq_min3: the pixel and its four neighbours.
    private static func neighbourhood(_ src: [UInt8], _ dst: inout [UInt8], _ width: Int, _ height: Int,
                                      _ pick: (UInt8, UInt8) -> UInt8) {
        src.withUnsafeBufferPointer { s in
            dst.withUnsafeMutableBufferPointer { d in
                for j in 0..<height {
                    let row = j * width, prev = (j > 1 ? j - 1 : 0) * width, next = min(height - 1, j + 1) * width
                    var curr = s[row], nx = s[row], pv = curr
                    for i in 0..<(width - 1) {
                        pv = curr; curr = nx; nx = s[row + i + 1]
                        d[row + i] = pick(curr, pick(pick(pv, nx), pick(s[next + i], s[prev + i])))
                    }
                    d[row + width - 1] = pick(pick(curr, nx), pick(s[next + width - 1], s[prev + width - 1]))
                }
            }
        }
    }

    private static func blur(_ data: inout [UInt8], _ tmp: inout [UInt8], _ width: Int, _ height: Int, _ size: Int) {
        guard width >= 2 * size + 1, height >= 2 * size + 1 else { return }
        transposingBlur(data, &tmp, width, height, size)
        transposingBlur(tmp, &data, height, width, size)
    }

    private static func transposingBlur(_ src: [UInt8], _ dst: inout [UInt8], _ width: Int, _ height: Int, _ size: Int) {
        for j in 0..<height {
            let row = j * width
            var sum = Int(src[row]) * size
            for i in 0..<size { sum += Int(src[row + i]) }
            for i in 0..<width {
                sum -= Int(src[row + max(0, i - size)])
                sum += Int(src[row + min(width - 1, i + size)])
                dst[i * height + j] = UInt8(sum / (size * 2))
            }
        }
    }

    // MARK: Remapping

    /// libimagequant's remapping: a plain nearest-colour pass; then, when dithering, a dither map (flat areas that would band get
    /// full dithering, edges and noise little) and Floyd–Steinberg with large errors damped.
    private static func remap(_ pixels: [UInt8], _ width: Int, _ height: Int, _ palette: inout [SIMD4<Float>],
                              dither: Bool, edges: [UInt8]?, into indices: inout [UInt8]) {
        let count = width * height
        var cache: [UInt32: (UInt8, Float)] = [:]
        var totalError: Float = 0
        pixels.withUnsafeBufferPointer { px in
            let words = UnsafeRawPointer(px.baseAddress!).assumingMemoryBound(to: UInt32.self)
            palette.withUnsafeBufferPointer { pal in
                for i in 0..<count {
                    let key = normalised(words[i])
                    let hit: (UInt8, Float)
                    if let cached = cache[key] { hit = cached } else {
                        let c = toInternal(key)
                        let (j, _) = nearest(c, pal)
                        hit = (UInt8(j), difference(c, pal[j]))
                        cache[key] = hit
                    }
                    indices[i] = hit.0
                    totalError += hit.1
                }
            }
        }
        cache = [:]
        // (libimagequant also moves each entry to the mean of its pixels here; that drifts flat UI
        // colours such as pure white in screenshots, so the histogram k-means result is kept.)
        guard dither else { return }

        // Dither map from the undithered result (update_dither_map).
        // libimagequant skips the dither map for images over 2000×2000.
        let useMap = edges != nil && count <= 2000 * 2000
        var ditherMap = useMap ? edges! : [UInt8](repeating: 255, count: count)
        if useMap {
            for row in 0..<height {
                let base = row * width
                var last = indices[base], lastCol = 0
                for col in 1..<max(width, 2) where col < width {
                    let px = indices[base + col]
                    guard px != last || col == width - 1 else { continue }
                    var neighbours = 10 * (col - lastCol)
                    for i in lastCol..<col {
                        if row > 0 && indices[base - width + i] == last { neighbours += 15 }
                        if row < height - 1 && indices[base + width + i] == last { neighbours += 15 }
                    }
                    let factor = 1 - 20 / Float(20 + neighbours)
                    while lastCol <= col {
                        let e = Float(ditherMap[base + lastCol])
                        ditherMap[base + lastCol] = UInt8(min(255, (e + 128) * (255.0 / (255 + 128)) * factor))
                        lastCol += 1
                    }
                    last = px
                }
            }
        }

        // Dither against the palette as it will be stored.
        palette = palette.map { toInternal(fromInternal($0)) }
        let maxDitherError = max(totalError / Float(count) * 2.4, qualityToMSE(35))
        let baseLevel: Float = 15.0 / 16
        let weightsV = SIMD4<Float>(weightR, weightG, weightB, weightA)
        let overflow = weightsV * 1.1, underflow = weightsV * -0.1
        var errCur = [SIMD4<Float>](repeating: .zero, count: width + 2)
        var errNext = [SIMD4<Float>](repeating: .zero, count: width + 2)
        pixels.withUnsafeBufferPointer { px in
            let words = UnsafeRawPointer(px.baseAddress!).assumingMemoryBound(to: UInt32.self)
            palette.withUnsafeBufferPointer { pal in
                for y in 0..<height {
                    let leftToRight = y & 1 == 0
                    for step in 0..<width {
                        let x = leftToRight ? step : width - 1 - step
                        let i = y * width + x
                        let c = toInternal(normalised(words[i]))
                        let level = baseLevel * Float(ditherMap[i]) / 255
                        // get_dithered_pixel
                        let s = errCur[x + 1] * level
                        var ratio: Float = 1
                        for k in 0..<3 {
                            if c[k] + s[k] > overflow[k] { ratio = min(ratio, (overflow[k] - c[k]) / s[k]) }
                            else if c[k] + s[k] < underflow[k] { ratio = min(ratio, (underflow[k] - c[k]) / s[k]) }
                        }
                        if c.w + s.w > weightA { ratio = min(ratio, (weightA - c.w) / s.w) }
                        else if c.w + s.w < 0 { ratio = min(ratio, c.w / -s.w) }
                        let ditherError = (s * s).sum()
                        let want: SIMD4<Float>
                        if ditherError > maxDitherError { want = c + s * (ratio * 0.8) }
                        else if ditherError < 2.0 / 256 / 256 { want = c }
                        else { want = c + s * ratio }

                        let j = nearest(want, pal).0
                        indices[i] = UInt8(j)
                        var e = want - pal[j]
                        if (e * e).sum() > maxDitherError { e *= 0.75 }
                        let dir = leftToRight ? 1 : -1
                        errCur[x + 1 + dir] += e * (7.0 / 16)
                        errNext[x + 1 - dir] += e * (3.0 / 16)
                        errNext[x + 1] += e * (5.0 / 16)
                        errNext[x + 1 + dir] += e * (1.0 / 16)
                    }
                    swap(&errCur, &errNext)
                    for k in errNext.indices { errNext[k] = .zero }
                }
            }
        }
    }
}

@inline(__always) private func simd_clamp(_ v: SIMD4<Float>, _ lo: SIMD4<Float>, _ hi: SIMD4<Float>) -> SIMD4<Float> {
    v.replacing(with: lo, where: v .< lo).replacing(with: hi, where: v .> hi)
}

@inline(__always) private func absolute(_ v: SIMD4<Float>) -> SIMD4<Float> {
    v.replacing(with: -v, where: v .< 0)
}
