// Parts of this file are ported from jpegli (libjxl): Copyright (c) the JPEG XL Project Authors.
// All rights reserved. Use of that source code is governed by a BSD-style license:
// https://github.com/libjxl/libjxl/blob/main/LICENSE

import Foundation
import Accelerate

/// A Swift port of the lossy path of Google's jpegli encoder (BSD-licensed, part of libjxl), as
/// used by jpegoptim: jpegli's quantisation tables, its adaptive quantisation field and
/// zero-biased quantisation, YCbCr 4:2:0 with box-filtered chroma. Produces coefficients;
/// `JPEGCoefficientWriter` entropy-codes them.
enum JpegliEncoder {
    /// `pixels` holds 8-bit RGB (3 channels) or gray (1 channel) rows.
    static func encode(pixels: UnsafePointer<UInt8>, width: Int, height: Int, channels: Int,
                       bytesPerRow: Int, quality: Int) -> JPEGCoefficients {
        let color = channels >= 3
        let mcu = color ? 16 : 8
        let paddedW = (width + mcu - 1) / mcu * mcu
        let paddedH = (height + mcu - 1) / mcu * mcu

        // Planes in jpegli's input range: 0…255, chroma centred on 128.
        let y = UnsafeMutablePointer<Float>.allocate(capacity: paddedW * paddedH)
        defer { y.deallocate() }
        let cw = paddedW / 2, ch = paddedH / 2
        var cb: UnsafeMutablePointer<Float>?
        var cr: UnsafeMutablePointer<Float>?
        if color {
            cb = .allocate(capacity: cw * ch)
            cr = .allocate(capacity: cw * ch)
        }
        defer { cb?.deallocate(); cr?.deallocate() }
        fillPlanes(pixels, width, height, channels, bytesPerRow, paddedW, paddedH, y, cb, cr)

        // Quantisation tables (natural order).
        let distance = qualityToDistance(quality)
        let luma = quantTable(distance: distance, base: 0, is420: color, chroma: false)
        let chroma = quantTable(distance: distance, base: 2, is420: color, chroma: true)

        // Zero-bias thresholds per component.
        var zeroBiasMul = [[Float]](repeating: [Float](repeating: 0.5, count: 64), count: 3)
        var zeroBiasOffset = [[Float]](repeating: [Float](repeating: 0.5, count: 64), count: 3)
        for c in 0..<3 { zeroBiasMul[c][0] = 0; zeroBiasOffset[c][0] = 0 }
        if color {
            let d = quantValsToDistance(luma: luma, chroma: chroma)
            let mix0 = min(1, max(0, (d - 1) / 2)), mix1 = 1 - mix0
            for c in 0..<3 {
                for k in 0..<64 {
                    zeroBiasMul[c][k] = mix0 * zeroBiasMulLQ[c * 64 + k] + mix1 * zeroBiasMulHQ[c * 64 + k]
                    zeroBiasOffset[c][k] = k == 0 ? 0 : zeroBiasOffsetAC[c]
                }
            }
        }

        // Adaptive quantisation field, one value per luma block.
        let bw = paddedW / 8, bh = paddedH / 8
        let field = adaptiveQuantField(y, paddedW, paddedH, yQuant01: Float(luma[1]))
        defer { field.deallocate() }

        var jpeg = JPEGCoefficients(width: width, height: height, components: color
            ? [.init(id: 1, h: 2, v: 2, quantTable: 0), .init(id: 2, h: 1, v: 1, quantTable: 1),
               .init(id: 3, h: 1, v: 1, quantTable: 1)]
            : [.init(id: 1, h: 1, v: 1, quantTable: 0)])
        jpeg.layOut()
        jpeg.quantTables = [luma, color ? chroma : nil, nil, nil]

        transform(y, paddedW, paddedH, table: luma, zbMul: zeroBiasMul[0], zbOffset: zeroBiasOffset[0],
                  field: field, fieldStride: bw, fieldStep: 1, into: jpeg.components[0].coefficients.pointer)
        if color, let cb, let cr {
            transform(cb, cw, ch, table: chroma, zbMul: zeroBiasMul[1], zbOffset: zeroBiasOffset[1],
                      field: field, fieldStride: bw, fieldStep: 2, into: jpeg.components[1].coefficients.pointer)
            transform(cr, cw, ch, table: chroma, zbMul: zeroBiasMul[2], zbOffset: zeroBiasOffset[2],
                      field: field, fieldStride: bw, fieldStep: 2, into: jpeg.components[2].coefficients.pointer)
        }
        _ = bh
        return jpeg
    }

    // MARK: Colour conversion and downsampling

    private static func fillPlanes(_ px: UnsafePointer<UInt8>, _ width: Int, _ height: Int, _ channels: Int,
                                   _ stride: Int, _ pw: Int, _ ph: Int, _ y: UnsafeMutablePointer<Float>,
                                   _ cb: UnsafeMutablePointer<Float>?, _ cr: UnsafeMutablePointer<Float>?) {
        if channels < 3 {
            for row in 0..<ph {
                let src = px + min(row, height - 1) * stride
                let dst = y + row * pw
                for x in 0..<pw { dst[x] = Float(src[min(x, width - 1)]) }
            }
            return
        }
        guard let cb, let cr else { return }
        let kR: Float = 0.299, kG: Float = 0.587, kB: Float = 0.114
        let kDiffR: Float = 0.701 + kR, kDiffB: Float = 0.886 + kB
        let kNormR: Float = 1 / (0.701 + (kG + kB)), kNormB: Float = 1 / (kR + (kG + 0.886))
        let cw = pw / 2
        var cbRow = [Float](repeating: 0, count: pw), crRow = [Float](repeating: 0, count: pw)
        for row in 0..<ph {
            let src = px + min(row, height - 1) * stride
            let dst = y + row * pw
            for x in 0..<pw {
                let p = src + min(x, width - 1) * channels
                let r = Float(p[0]), g = Float(p[1]), b = Float(p[2])
                let base = r * kR + (g * kG + b * kB)
                dst[x] = base
                let cbv = (b * kDiffB - base) * kNormB + 128
                let crv = (r * kDiffR - base) * kNormR + 128
                if row & 1 == 0 {
                    cbRow[x] = cbv
                    crRow[x] = crv
                } else {
                    cbRow[x] += cbv
                    crRow[x] += crv
                }
            }
            if row & 1 == 1 {
                let o = (row / 2) * cw
                for x in 0..<cw {
                    cb[o + x] = 0.25 * (cbRow[2 * x] + cbRow[2 * x + 1])
                    cr[o + x] = 0.25 * (crRow[2 * x] + crRow[2 * x + 1])
                }
            }
        }
    }

    // MARK: DCT and quantisation

    /// JPEG's forward DCT matrix: C[u][x] = c(u)/2 · cos((2x+1)uπ/16).
    private static let dctMatrix: [Float] = (0..<64).map { i in
        let u = i / 8, x = i % 8
        let c = u == 0 ? 1 / 2.0.squareRoot() : 1.0
        return Float(c / 2 * cos(Double(2 * x + 1) * Double(u) * .pi / 16))
    }

    private static func transform(_ plane: UnsafeMutablePointer<Float>, _ w: Int, _ h: Int, table: [UInt16],
                                  zbMul: [Float], zbOffset: [Float], field: UnsafeMutablePointer<Float>,
                                  fieldStride: Int, fieldStep: Int, into out: UnsafeMutablePointer<Int16>) {
        let nb = w / 8
        let tmp = UnsafeMutablePointer<Float>.allocate(capacity: 8 * w)
        let coef = UnsafeMutablePointer<Float>.allocate(capacity: 8 * w)
        defer { tmp.deallocate(); coef.deallocate() }
        let inverse = table.map { 1 / Float($0) }
        dctMatrix.withUnsafeBufferPointer { cm in
            for by in 0..<(h / 8) {
                let rows = plane + by * 8 * w
                // Columns: T(8×w) = C(8×8) · P(8×w).
                cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, 8, Int32(w), 8,
                            1, cm.baseAddress!, 8, rows, Int32(w), 0, tmp, Int32(w))
                // Rows: view T as (8·nb × 8) and multiply by Cᵀ.
                cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(8 * nb), 8, 8,
                            1, tmp, 8, cm.baseAddress!, 8, 0, coef, 8)
                let fieldRow = field + (by * fieldStep) * fieldStride
                for bx in 0..<nb {
                    let aq = fieldRow[bx * fieldStep]
                    let dst = out + (by * nb + bx) * 64
                    for u in 0..<8 {
                        let src = coef + (u * nb + bx) * 8
                        for v in 0..<8 {
                            let k = u * 8 + v
                            if k == 0 {
                                let dc = (src[0] - 1024) * inverse[0]
                                dst[0] = Int16(clamping: Int(dc.rounded()))
                                continue
                            }
                            let q = src[v] * inverse[k]
                            let threshold = zbOffset[k] + zbMul[k] * aq
                            dst[k] = abs(q) >= threshold ? Int16(clamping: Int(q.rounded(.toNearestOrEven))) : 0
                        }
                    }
                }
            }
        }
    }

    // MARK: Quantisation tables

    static func qualityToDistance(_ quality: Int) -> Float {
        let q = Float(quality)
        if quality >= 100 { return 0.01 }
        if quality >= 30 { return 0.1 + (100 - q) * 0.09 }
        return 53.0 / 3000.0 * q * q - 23.0 / 20.0 * q + 25.0
    }

    private static let globalScaleYCbCr: Float = 1.73966010
    private static let dist0: Float = 1.5

    private static func distanceToScale(_ distance: Float, _ k: Int) -> Float {
        if distance < dist0 { return distance }
        let e = exponent[k]
        let mul = powf(dist0, 1 - e)
        return max(0.5 * distance, mul * powf(distance, e))
    }

    private static func scaleToDistance(_ scale: Float, _ k: Int) -> Float {
        if scale < dist0 { return scale }
        let e = 1 / exponent[k]
        let mul = powf(dist0, 1 - e)
        return min(2 * scale, mul * powf(scale, e))
    }

    private static func quantTable(distance: Float, base: Int, is420: Bool, chroma: Bool) -> [UInt16] {
        let global = globalScaleYCbCr * (is420 ? 1.22 : 1)
        return (0..<64).map { k in
            var scale = global * distanceToScale(distance, k)
            if is420 && chroma { scale *= rescale420[k] }
            let q = Int((scale * baseQuantMatrix[base * 64 + k]).rounded())
            return UInt16(max(1, min(q, 255)))
        }
    }

    /// jpegli's QuantValsToDistance for a YCbCr image whose chroma components share table 1.
    private static func quantValsToDistance(luma: [UInt16], chroma: [UInt16]) -> Float {
        let distMax: Float = 10000
        var lo: Float = 0, hi = distMax
        for (c, table) in [(0, luma), (1, chroma), (1, chroma)] {
            for k in 0..<64 {
                var dmin: Float = 0, dmax = distMax
                let invq = 1 / baseQuantMatrix[c * 64 + k] / globalScaleYCbCr
                let q = Float(table[k])
                if table[k] > 1 { dmin = scaleToDistance((q - 0.5) * invq, k) }
                if table[k] < 255 { dmax = scaleToDistance((q + 0.5) * invq, k) }
                if dmin <= hi { lo = max(dmin, lo) }
                if dmax >= lo { hi = min(hi, dmax) }
            }
        }
        if lo == 0 { return hi }
        if hi == distMax { return lo }
        return 0.5 * (lo + hi)
    }

    // MARK: Adaptive quantisation (jpegli adaptive_quantization.cc)

    private static let inputScaling: Float = 1.0 / 255.0
    private static let kSGmul: Float = 226.0480446705883
    private static let kSGmul2: Float = 1.0 / 73.377132366608819
    private static let kInvLog2e: Float = 0.6931471805599453
    private static let kSGRetMul: Float = kSGmul2 * 18.6580932135 * kInvLog2e
    private static let kSGVOffset: Float = 7.14672470003
    private static let ratioNumOffset: Float = 1e-2 / inputScaling / inputScaling
    private static let ratioNumMul: Float = kSGRetMul * 3 * kSGmul
    private static let ratioVOffset: Float = (kSGVOffset * kInvLog2e + 1e-2) / inputScaling
    private static let ratioDenMul: Float = kInvLog2e * kSGmul * inputScaling * inputScaling

    @inline(__always) private static func ratio(_ value: Float, invert: Bool) -> Float {
        let v = max(value, 0)
        let v2 = v * v
        let num = ratioNumMul * v2 + ratioNumOffset
        let den = (ratioDenMul * v) * v2 + ratioVOffset
        return invert ? num / den : den / num
    }

    private static func adaptiveQuantField(_ y: UnsafeMutablePointer<Float>, _ w: Int, _ h: Int,
                                           yQuant01: Float) -> UnsafeMutablePointer<Float> {
        // Pre-erosion: local contrast, 4×4 subsampled.
        let pw = w / 4, ph = h / 4
        let pre = UnsafeMutablePointer<Float>.allocate(capacity: pw * ph)
        defer { pre.deallocate() }
        pre.initialize(repeating: 0, count: pw * ph)
        let matchGammaOffset: Float = 0.019 / inputScaling
        let limit: Float = 0.2
        let sqrtMul = (Float(211.50759899638012) * 1e8).squareRoot()
        var rowSums = [Float](repeating: 0, count: w)
        for row in 0..<h {
            let cur = y + row * w
            let up = y + max(row - 1, 0) * w
            let down = y + min(row + 1, h - 1) * w
            for x in 0..<w {
                let v = cur[x]
                let l = cur[max(x - 1, 0)], r = cur[min(x + 1, w - 1)]
                let base = 0.25 * ((r + l) + (up[x] + down[x]))
                let g = ratio(v + matchGammaOffset, invert: false)
                var d = g * (v - base)
                d = min(d * d, limit)
                d = 0.25 * (d * sqrtMul + 28).squareRoot()
                rowSums[x] = row & 3 == 0 ? d : rowSums[x] + d
            }
            if row & 3 == 3 {
                let o = (row / 4) * pw
                for px in 0..<pw {
                    pre[o + px] = (rowSums[px * 4] + rowSums[px * 4 + 1] + rowSums[px * 4 + 2] + rowSums[px * 4 + 3]) * 0.25
                }
            }
        }

        // Fuzzy erosion: weighted sum of the four smallest values in each 3×3 neighbourhood,
        // then summed over 2×2 to one value per 8×8 block.
        let bw = w / 8, bh = h / 8
        let field = UnsafeMutablePointer<Float>.allocate(capacity: bw * bh)
        field.initialize(repeating: 0, count: bw * bh)
        for py in 0..<ph {
            let rows = [pre + max(py - 1, 0) * pw, pre + py * pw, pre + min(py + 1, ph - 1) * pw]
            for px in 0..<pw {
                let xl = max(px - 1, 0), xr = min(px + 1, pw - 1)
                var m0 = Float.greatestFiniteMagnitude, m1 = m0, m2 = m0, m3 = m0
                for r in rows {
                    for v in [r[xl], r[px], r[xr]] {
                        if v < m3 {
                            if v < m2 {
                                m3 = m2
                                if v < m1 {
                                    m2 = m1
                                    if v < m0 { m1 = m0; m0 = v } else { m1 = v }
                                } else { m2 = v }
                            } else { m3 = v }
                        }
                    }
                }
                let value = 0.125 * m0 + 0.075 * m1 + (0.06 * m2 + 0.05 * m3)
                field[(py / 2) * bw + px / 2] += value
            }
        }

        // Per-block modulations.
        let kAcQuant: Float = 0.841
        let baseLevel: Float = 0.48 * kAcQuant
        var dampen: Float = 1
        if yQuant01 >= 9 { dampen = max(0, 1 - (yQuant01 - 9) / (65 - 9)) }
        let mul = kAcQuant * dampen, add = (1 - dampen) * baseLevel
        let sumCoeff: Float = -2.0052193233688884 * inputScaling / 112.0
        let gammaBias: Float = 0.16 / inputScaling
        let gammaScale: Float = inputScaling / 64
        let kGamma: Float = -0.15526878023684174 * kInvLog2e
        for by in 0..<bh {
            for bx in 0..<bw {
                var out = computeMask(field[by * bw + bx])
                // High-frequency content.
                var sum: Float = 0
                var gammaSum: Float = 0
                for dy in 0..<8 {
                    let row = y + (by * 8 + dy) * w + bx * 8
                    let next = dy == 7 ? row : row + w
                    for dx in 0..<8 {
                        let p = row[dx]
                        if dx < 7 { sum += abs(p - row[dx + 1]) }
                        sum += abs(p - next[dx])
                        gammaSum += ratio(p + gammaBias, invert: true)
                    }
                }
                out += sum * sumCoeff
                out += kGamma * log2(gammaSum * gammaScale)
                let v = expf(out) * mul + add
                field[by * bw + bx] = max(0, 0.6 / v - 1)
            }
        }
        return field
    }

    @inline(__always) private static func computeMask(_ value: Float) -> Float {
        let kBase: Float = -0.74174993
        let kMul4: Float = 3.2353257320940401
        let kMul2: Float = 12.906028311180409
        let kOffset2: Float = 305.04035728311436
        let kMul3: Float = 5.0220313103171232
        let kOffset3: Float = 2.1925739705298404
        let kOffset4: Float = 0.25 * kOffset3
        let kMul0: Float = 0.74760422233706747
        let v1 = max(value * kMul0, 1e-3)
        let v2 = 1 / (v1 + kOffset2)
        let v3 = 1 / (v1 * v1 + kOffset3)
        let v4 = 1 / (v1 * v1 + kOffset4)
        return kBase + (kMul4 * v4 + (kMul2 * v2 + kMul3 * v3))
    }

    // MARK: Constants (jpegli quant.cc)

    private static let exponent: [Float] = [
        1.00, 0.51, 0.67, 0.74, 1.00, 1.00, 1.00, 1.00,
        0.51, 0.66, 0.69, 0.87, 1.00, 1.00, 1.00, 1.00,
        0.67, 0.69, 0.84, 0.83, 0.96, 1.00, 1.00, 1.00,
        0.74, 0.87, 0.83, 1.00, 1.00, 0.91, 0.91, 1.00,
        1.00, 1.00, 0.96, 1.00, 1.00, 1.00, 1.00, 1.00,
        1.00, 1.00, 1.00, 0.91, 1.00, 1.00, 1.00, 1.00,
        1.00, 1.00, 1.00, 0.91, 1.00, 1.00, 1.00, 1.00,
        1.00, 1.00, 1.00, 1.00, 1.00, 1.00, 1.00, 1.00,
    ]

    private static let rescale420: [Float] = [
        0.4093, 0.3209, 0.3477, 0.3333, 0.3144, 0.2823, 0.3214, 0.3354,
        0.3209, 0.3111, 0.3489, 0.2801, 0.3059, 0.3119, 0.4135, 0.3445,
        0.3477, 0.3489, 0.3586, 0.3257, 0.2727, 0.3754, 0.3369, 0.3484,
        0.3333, 0.2801, 0.3257, 0.3020, 0.3515, 0.3410, 0.3971, 0.3839,
        0.3144, 0.3059, 0.2727, 0.3515, 0.3105, 0.3397, 0.2716, 0.3836,
        0.2823, 0.3119, 0.3754, 0.3410, 0.3397, 0.3212, 0.3203, 0.0726,
        0.3214, 0.4135, 0.3369, 0.3971, 0.2716, 0.3203, 0.0798, 0.0553,
        0.3354, 0.3445, 0.3484, 0.3839, 0.3836, 0.0726, 0.0553, 0.3368,
    ]

    private static let baseQuantMatrix: [Float] = [
        // Y
        1.2397409345866273, 1.7227115097630963, 2.9212167156636855, 2.812737435286529,
        3.339819711906184, 3.463603762596166, 3.840915217993518, 3.86956,
        1.7227115097630963, 2.0928894413636874, 2.8456760904429297, 2.704506820909662,
        3.4407673520905337, 3.166232352090534, 4.025208741558432, 4.035324490952577,
        2.9212167156636855, 2.8456760904429297, 2.9587403520905338, 3.3862948970669273,
        3.619523781336757, 3.9046279999999998, 3.757835838431854, 4.237447515714274,
        2.812737435286529, 2.704506820909662, 3.3862948970669273, 3.380058821812233,
        4.1679867415584315, 4.805510627261856, 4.784259, 4.605934,
        3.339819711906184, 3.4407673520905337, 3.619523781336757, 4.1679867415584315,
        4.579851258441568, 4.923237, 5.574107, 5.48533336146308,
        3.463603762596166, 3.166232352090534, 3.9046279999999998, 4.805510627261856,
        4.923237, 5.43936, 5.093895741558431, 6.0872254423617225,
        3.840915217993518, 4.025208741558432, 3.757835838431854, 4.784259,
        5.574107, 5.093895741558431, 5.438461, 5.4037359493250845,
        3.86956, 4.035324490952577, 4.237447515714274, 4.605934,
        5.48533336146308, 6.0872254423617225, 5.4037359493250845, 4.37787101190424,
        // Cb
        2.8236197786377537, 6.495639358561486, 9.310489207538302, 10.64747864717083,
        11.07419143098738, 17.146390223910462, 18.463982229408998, 29.087001644203088,
        6.495639358561486, 8.890103846667353, 8.976895794294748, 13.666270550318826,
        16.547071905624193, 16.63871382827686, 26.778396930893695, 21.33034294694781,
        9.310489207538302, 8.976895794294748, 11.08737706005991, 18.20548239870446,
        19.752481654011646, 23.985660533114896, 102.6457378402362, 24.450989,
        10.64747864717083, 13.666270550318826, 18.20548239870446, 18.628012327860365,
        16.042509519487183, 25.04918273242625, 25.017140189353015, 35.79788782635831,
        11.07419143098738, 16.547071905624193, 19.752481654011646, 16.042509519487183,
        19.373482748612577, 14.677529999999999, 19.94695960400931, 51.094112,
        17.146390223910462, 16.63871382827686, 23.985660533114896, 25.04918273242625,
        14.677529999999999, 31.320412426835304, 46.357234000000005, 67.48111451705412,
        18.463982229408998, 26.778396930893695, 102.6457378402362, 25.017140189353015,
        19.94695960400931, 46.357234000000005, 61.315764694388044, 88.34665293823721,
        29.087001644203088, 21.33034294694781, 24.450989, 35.79788782635831,
        51.094112, 67.48111451705412, 88.34665293823721, 112.16099098350989,
        // Cr
        2.9217254961255255, 4.497681013199305, 7.356344520940414, 6.583891506504051,
        8.535608740100237, 8.799434353234647, 9.188341534163023, 9.482700481227672,
        4.497681013199305, 6.309548851989123, 7.024608962670982, 7.156445324163424,
        8.049059218663244, 7.0124290657218555, 6.711923184393611, 8.380307846134853,
        7.356344520940414, 7.024608962670982, 6.892101177327445, 6.882819916277163,
        8.782226090078568, 6.8774750000000004, 7.8858175969577955, 8.67909,
        6.583891506504051, 7.156445324163424, 6.882819916277163, 7.003072944847055,
        7.7223464701024875, 7.955425720217421, 7.4734110000000005, 8.362933242943903,
        8.535608740100237, 8.049059218663244, 8.782226090078568, 7.7223464701024875,
        6.778005927001542, 9.484922741558432, 9.043702663686046, 8.053178199770173,
        8.799434353234647, 7.0124290657218555, 6.8774750000000004, 7.955425720217421,
        9.484922741558432, 8.607606527385098, 9.922697394370815, 64.25135180237939,
        9.188341534163023, 6.711923184393611, 7.8858175969577955, 7.4734110000000005,
        9.043702663686046, 9.922697394370815, 63.184936549738225, 83.35294340273799,
        9.482700481227672, 8.380307846134853, 8.67909, 8.362933242943903,
        8.053178199770173, 64.25135180237939, 83.35294340273799, 114.89202448569779,
    ]

    private static let zeroBiasMulLQ: [Float] = [
        0.0000, 0.0568, 0.3880, 0.6190, 0.6190, 0.4490, 0.4490, 0.6187,
        0.0568, 0.5829, 0.6189, 0.6190, 0.6190, 0.7190, 0.6190, 0.6189,
        0.3880, 0.6189, 0.6190, 0.6190, 0.6190, 0.6190, 0.6187, 0.6100,
        0.6190, 0.6190, 0.6190, 0.6190, 0.5890, 0.3839, 0.7160, 0.6190,
        0.6190, 0.6190, 0.6190, 0.5890, 0.6190, 0.3880, 0.5860, 0.4790,
        0.4490, 0.7190, 0.6190, 0.3839, 0.3880, 0.6190, 0.6190, 0.6190,
        0.4490, 0.6190, 0.6187, 0.7160, 0.5860, 0.6190, 0.6204, 0.6190,
        0.6187, 0.6189, 0.6100, 0.6190, 0.4790, 0.6190, 0.6190, 0.3480,
        0.0000, 1.1640, 0.9373, 1.1319, 0.8016, 0.9136, 1.1530, 0.9430,
        1.1640, 0.9188, 0.9160, 1.1980, 1.1830, 0.9758, 0.9430, 0.9430,
        0.9373, 0.9160, 0.8430, 1.1720, 0.7083, 0.9430, 0.9430, 0.9430,
        1.1319, 1.1980, 1.1720, 1.1490, 0.8547, 0.9430, 0.9430, 0.9430,
        0.8016, 1.1830, 0.7083, 0.8547, 0.9430, 0.9430, 0.9430, 0.9430,
        0.9136, 0.9758, 0.9430, 0.9430, 0.9430, 0.9430, 0.9430, 0.9430,
        1.1530, 0.9430, 0.9430, 0.9430, 0.9430, 0.9430, 0.9430, 0.9480,
        0.9430, 0.9430, 0.9430, 0.9430, 0.9430, 0.9430, 0.9480, 0.9430,
        0.0000, 1.3190, 0.4308, 0.4460, 0.0661, 0.0660, 0.2660, 0.2960,
        1.3190, 0.3280, 0.3093, 0.0750, 0.0505, 0.1594, 0.3060, 0.2113,
        0.4308, 0.3093, 0.3060, 0.1182, 0.0500, 0.3060, 0.3915, 0.2426,
        0.4460, 0.0750, 0.1182, 0.0512, 0.0500, 0.2130, 0.3930, 0.1590,
        0.0661, 0.0505, 0.0500, 0.0500, 0.3055, 0.3360, 0.5148, 0.5403,
        0.0660, 0.1594, 0.3060, 0.2130, 0.3360, 0.5060, 0.5874, 0.3060,
        0.2660, 0.3060, 0.3915, 0.3930, 0.5148, 0.5874, 0.3060, 0.3060,
        0.2960, 0.2113, 0.2426, 0.1590, 0.5403, 0.3060, 0.3060, 0.3060,
    ]

    private static let zeroBiasMulHQ: [Float] = [
        0.0000, 0.0044, 0.2521, 0.6547, 0.8161, 0.6130, 0.8841, 0.8155,
        0.0044, 0.6831, 0.6553, 0.6295, 0.7848, 0.7843, 0.8474, 0.7836,
        0.2521, 0.6553, 0.7834, 0.7829, 0.8161, 0.8072, 0.7743, 0.9242,
        0.6547, 0.6295, 0.7829, 0.8654, 0.7829, 0.6986, 0.7818, 0.7726,
        0.8161, 0.7848, 0.8161, 0.7829, 0.7471, 0.7827, 0.7843, 0.7653,
        0.6130, 0.7843, 0.8072, 0.6986, 0.7827, 0.7848, 0.9508, 0.7653,
        0.8841, 0.8474, 0.7743, 0.7818, 0.7843, 0.9508, 0.7839, 0.8437,
        0.8155, 0.7836, 0.9242, 0.7726, 0.7653, 0.7653, 0.8437, 0.7819,
        0.0000, 1.0816, 1.0556, 1.2876, 1.1554, 1.1567, 1.8851, 0.5488,
        1.0816, 1.1537, 1.1850, 1.0712, 1.1671, 2.0719, 1.0544, 1.4764,
        1.0556, 1.1850, 1.2870, 1.1981, 1.8181, 1.2618, 1.0564, 1.1191,
        1.2876, 1.0712, 1.1981, 1.4753, 2.0609, 1.0564, 1.2645, 1.0564,
        1.1554, 1.1671, 1.8181, 2.0609, 0.7324, 1.1163, 0.8464, 1.0564,
        1.1567, 2.0719, 1.2618, 1.0564, 1.1163, 1.0040, 1.0564, 1.0564,
        1.8851, 1.0544, 1.0564, 1.2645, 0.8464, 1.0564, 1.0564, 1.0564,
        0.5488, 1.4764, 1.1191, 1.0564, 1.0564, 1.0564, 1.0564, 1.0564,
        0.0000, 0.5392, 0.6659, 0.8968, 0.6829, 0.6328, 0.5802, 0.4836,
        0.5392, 0.6746, 0.6760, 0.6102, 0.6015, 0.6958, 0.7327, 0.4897,
        0.6659, 0.6760, 0.6957, 0.6543, 0.4396, 0.6330, 0.7081, 0.2583,
        0.8968, 0.6102, 0.6543, 0.5913, 0.6457, 0.5828, 0.5139, 0.3565,
        0.6829, 0.6015, 0.4396, 0.6457, 0.5633, 0.4263, 0.6371, 0.5949,
        0.6328, 0.6958, 0.6330, 0.5828, 0.4263, 0.2847, 0.2909, 0.6629,
        0.5802, 0.7327, 0.7081, 0.5139, 0.6371, 0.2909, 0.6644, 0.6644,
        0.4836, 0.4897, 0.2583, 0.3565, 0.5949, 0.6629, 0.6644, 0.6644,
    ]

    private static let zeroBiasOffsetAC: [Float] = [0.59082, 0.58146, 0.57988]
}
