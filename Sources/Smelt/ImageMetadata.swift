import Foundation
import ImageIO

/// What the image tools keep of a photo's metadata. The colour profile, orientation and resolution
/// are always kept.
enum MetadataMode: String, CaseIterable, Sendable {
    case keepAll, removeLocation, removeAll

    var title: String {
        switch self {
        case .keepAll: "Keep all"
        case .removeLocation: "Remove location"
        case .removeAll: "Remove all"
        }
    }

    var caption: String {
        switch self {
        case .keepAll: "Camera details, dates, location and other metadata are kept."
        case .removeLocation: "Where the photo was taken (GPS position, and city and country fields) is removed. Camera details, dates and the rest are kept."
        case .removeAll: "Camera details, dates, location and other metadata are removed. The colour profile, orientation and resolution are always kept."
        }
    }

    /// Whether metadata is carried over at all.
    var keeps: Bool { self != .removeAll }
    var removesLocation: Bool { self == .removeLocation }
}

/// Takes the location out of a photo's metadata, leaving everything else as it was:
/// - EXIF: the GPS block is unlinked and its bytes zeroed, so no coordinates remain in the file.
/// - XMP: GPS tags and the IPTC and Photoshop city, state, country and location fields.
/// - IPTC (Photoshop APP13): the city, sublocation, state, country and location datasets.
enum LocationStripper {
    // MARK: JPEG segments

    /// `markers` with the location taken out of every segment that can hold one. Extended XMP, which
    /// can't be rewritten piecemeal, is dropped.
    static func markers(_ markers: [(marker: UInt8, payload: Data)]) -> [(marker: UInt8, payload: Data)] {
        markers.compactMap { m in
            if m.marker == 0xE1, m.payload.starts(with: exifPrefix) {
                return (m.marker, exifPrefix + tiff(Data(m.payload.dropFirst(exifPrefix.count))))
            }
            if m.marker == 0xE1, m.payload.starts(with: xmpPrefix) {
                guard let xmp = xmp(Data(m.payload.dropFirst(xmpPrefix.count))) else { return nil }
                return (m.marker, xmpPrefix + xmp)
            }
            if m.marker == 0xE1, m.payload.starts(with: Data("http://ns.adobe.com/xmp/extension/\0".utf8)) { return nil }
            if m.marker == 0xED, m.payload.starts(with: photoshopPrefix) {
                return (m.marker, photoshopPrefix + photoshop(Data(m.payload.dropFirst(photoshopPrefix.count))))
            }
            return m
        }
    }

    static let exifPrefix = Data("Exif\0\0".utf8)
    static let xmpPrefix = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
    static let photoshopPrefix = Data("Photoshop 3.0\0".utf8)

    // MARK: ImageIO properties

    /// Image properties for ImageIO without the GPS dictionary and the IPTC location fields.
    static func properties(_ props: [CFString: Any]) -> [CFString: Any] {
        var out = props
        out.removeValue(forKey: kCGImagePropertyGPSDictionary)
        if var iptc = out[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            for key in [kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCProvinceState,
                        kCGImagePropertyIPTCCountryPrimaryLocationCode, kCGImagePropertyIPTCCountryPrimaryLocationName,
                        kCGImagePropertyIPTCContentLocationCode, kCGImagePropertyIPTCContentLocationName] {
                iptc.removeValue(forKey: key)
            }
            out[kCGImagePropertyIPTCDictionary] = iptc
        }
        return out
    }

    // MARK: EXIF

    /// A TIFF structure (EXIF without its "Exif\0\0" prefix, or a PNG eXIf chunk) with the GPS block
    /// unlinked from IFD0 and its entries and values zeroed.
    static func tiff(_ data: Data) -> Data {
        var b = [UInt8](data)
        guard b.count >= 8, b[0] == b[1], b[0] == 0x49 || b[0] == 0x4D else { return data }
        let little = b[0] == 0x49
        func read(_ o: Int, _ n: Int) -> Int? {
            guard o >= 0, o + n <= b.count else { return nil }
            var v = 0
            for k in 0..<n { v |= Int(b[o + (little ? k : n - 1 - k)]) << (8 * k) }
            return v
        }
        func zero(_ o: Int, _ n: Int) {
            guard o >= 0, n > 0, o + n <= b.count else { return }
            for i in o..<(o + n) { b[i] = 0 }
        }
        guard let ifd0 = read(4, 4), let count = read(ifd0, 2), ifd0 + 2 + count * 12 + 4 <= b.count,
              let index = (0..<count).first(where: { read(ifd0 + 2 + $0 * 12, 2) == 0x8825 }) else { return data }

        // Zero the GPS IFD: its out-of-line values, then its entries.
        let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8]
        if let gps = read(ifd0 + 2 + index * 12 + 8, 4), let entries = read(gps, 2), entries < 1000 {
            for i in 0..<entries {
                let e = gps + 2 + i * 12
                guard let type = read(e + 2, 2), let n = read(e + 4, 4), let unit = sizes[type] else { continue }
                if unit * n > 4, let offset = read(e + 8, 4) { zero(offset, unit * n) }
            }
            zero(gps, 2 + entries * 12 + 4)
        }

        // Unlink it: close the gap in IFD0's entries and move the next-IFD offset up.
        let start = ifd0 + 2
        let tail = Array(b[(start + (index + 1) * 12)..<(start + count * 12 + 4)])
        b.replaceSubrange((start + index * 12)..<(start + index * 12 + tail.count), with: tail)
        zero(start + (count - 1) * 12 + 4, 12)
        let newCount = count - 1
        b[ifd0 + (little ? 0 : 1)] = UInt8(newCount & 0xFF)
        b[ifd0 + (little ? 1 : 0)] = UInt8(newCount >> 8)
        return Data(b)
    }

    // MARK: XMP

    /// An XMP packet without location tags, or nil when it can't be parsed (the caller then drops it).
    static func xmp(_ packet: Data) -> Data? {
        guard let metadata = CGImageMetadataCreateFromXMPData(packet as CFData),
              let mutable = CGImageMetadataCreateMutableCopy(metadata) else { return nil }
        var paths: [String] = []
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, nil) { path, tag in
            let space = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
            let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
            if isLocation(namespace: space, name: name) { paths.append(path as String) }
            return true
        }
        guard !paths.isEmpty else { return packet }
        for path in paths { CGImageMetadataRemoveTagWithPath(mutable, nil, path as CFString) }
        return CGImageMetadataCreateXMPData(mutable, nil) as Data?
    }

    private static func isLocation(namespace: String, name: String) -> Bool {
        switch namespace {
        case "http://ns.adobe.com/exif/1.0/": name.hasPrefix("GPS")
        case "http://ns.adobe.com/photoshop/1.0/": ["City", "State", "Country"].contains(name)
        case "http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/": ["Location", "CountryCode"].contains(name)
        case "http://iptc.org/std/Iptc4xmpExt/2008-02-29/": ["LocationCreated", "LocationShown"].contains(name)
        default: false
        }
    }

    // MARK: IPTC

    /// Photoshop image resources (APP13 after its prefix) with the IPTC location datasets removed, and
    /// the IPTC digest dropped since it would no longer match.
    static func photoshop(_ data: Data) -> Data {
        let b = [UInt8](data)
        var out = Data()
        var p = 0
        while p + 12 <= b.count, b[p..<(p + 4)].elementsEqual("8BIM".utf8) {
            let id = Int(b[p + 4]) << 8 | Int(b[p + 5])
            let nameLength = Int(b[p + 6])
            let namePadded = (nameLength + 2) & ~1          // length byte + name, to an even count
            let sizeAt = p + 6 + namePadded
            guard sizeAt + 4 <= b.count else { return data }
            let size = Int(b[sizeAt]) << 24 | Int(b[sizeAt + 1]) << 16 | Int(b[sizeAt + 2]) << 8 | Int(b[sizeAt + 3])
            let body = sizeAt + 4
            guard body + size <= b.count else { return data }
            let next = body + size + (size & 1)
            if id != 0x0425 {
                var content = Data(b[body..<(body + size)])
                if id == 0x0404 { content = iim(content) }
                out.append(contentsOf: b[p..<sizeAt])
                out.append(contentsOf: [UInt8(content.count >> 24 & 0xFF), UInt8(content.count >> 16 & 0xFF),
                                        UInt8(content.count >> 8 & 0xFF), UInt8(content.count & 0xFF)])
                out.append(content)
                if content.count & 1 == 1 { out.append(0) }
            }
            p = next
        }
        return p == 0 ? data : out
    }

    /// IPTC-IIM datasets without record 2's location ones (content location, city, sublocation,
    /// province/state, country code and name).
    private static func iim(_ data: Data) -> Data {
        let b = [UInt8](data)
        let location: Set<Int> = [26, 27, 90, 92, 95, 100, 101]
        var out = Data()
        var p = 0
        while p + 5 <= b.count, b[p] == 0x1C {
            let record = Int(b[p + 1]), dataset = Int(b[p + 2])
            var length = Int(b[p + 3]) << 8 | Int(b[p + 4])
            var header = 5
            if length & 0x8000 != 0 {   // extended length: the next n bytes hold it
                let n = length & 0x7FFF
                guard n <= 4, p + 5 + n <= b.count else { return data }
                length = b[(p + 5)..<(p + 5 + n)].reduce(0) { $0 << 8 | Int($1) }
                header += n
            }
            let end = p + header + length
            guard end <= b.count else { return data }
            if !(record == 2 && location.contains(dataset)) { out.append(contentsOf: b[p..<end]) }
            p = end
        }
        if p < b.count { out.append(contentsOf: b[p...]) }
        return out
    }
}
