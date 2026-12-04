import AppKit
import ImageIO
import UniformTypeIdentifiers

struct HEICFile: Identifiable {
    let id = UUID()
    let url: URL
    /// Size as displayed, orientation applied.
    let pixelSize: CGSize
    let fileSize: Int64
    let thumbnail: NSImage?

    var name: String { url.lastPathComponent }

    /// nil when the file isn't a readable HEIC/HEIF image.
    init?(url: URL) {
        guard let type = UTType(filenameExtension: url.pathExtension),
              HEICStore.acceptedTypes.contains(where: { type.conforms(to: $0) }),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let width = props[kCGImagePropertyPixelWidth] as? CGFloat ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? CGFloat ?? 0
        // EXIF orientations 5–8 are rotated a quarter turn.
        let rotated = (props[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
        self.url = url
        pixelSize = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 128] as CFDictionary
        thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options)
            .map { NSImage(cgImage: $0, size: .zero) }
    }
}

enum OutputLocation: String, CaseIterable {
    case sameFolder, chooseFolder

    var title: String {
        switch self {
        case .sameFolder: "Same folder as originals"
        case .chooseFolder: "Choose a folder…"
        }
    }
}

@MainActor
final class HEICStore: ObservableObject {
    @Published var files: [HEICFile] = []
    /// JPEG quality, 0.5–1.
    @Published var quality = 0.9
    @Published var keepMetadata = true
    @Published var keepHDR = true
    @Published var preserveDates = true
    @Published var location: OutputLocation = .sameFolder
    @Published var trashOriginals = false
    @Published var showInFinder = true
    @Published var isConverting = false
    @Published var progress: Double = 0
    @Published var errorMessage: String?

    nonisolated static let acceptedTypes: [UTType] = [.heic, .heif]

    var canConvert: Bool { !files.isEmpty && !isConverting }

    // MARK: Adding

    func add(urls: [URL]) {
        var skipped: [String] = []
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let items = (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                items.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    .compactMap(HEICFile.init)
                    .forEach(append)
            } else if let file = HEICFile(url: url) {
                append(file)
            } else {
                skipped.append(url.lastPathComponent)
            }
        }
        if !skipped.isEmpty {
            errorMessage = "Only HEIC and HEIF photos can be converted. Skipped: " + skipped.joined(separator: ", ")
        }
    }

    private func append(_ file: HEICFile) {
        guard !files.contains(where: { $0.url == file.url }) else { return }
        files.append(file)
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = Self.acceptedTypes
        panel.prompt = "Add"
        panel.message = "Choose HEIC photos, or folders that contain them."
        if panel.runModal() == .OK { add(urls: panel.urls) }
    }

    // MARK: Editing

    func remove(_ file: HEICFile) { files.removeAll { $0.id == file.id } }
    func clear() { files.removeAll() }

    func sortByName(ascending: Bool) {
        files.sort {
            let r = $0.name.localizedStandardCompare($1.name)
            return ascending ? r == .orderedAscending : r == .orderedDescending
        }
    }

    func reverse() { files.reverse() }

    // MARK: Converting

    func convert() {
        guard canConvert else { return }
        var folder: URL?
        if location == .chooseFolder {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Convert Here"
            panel.message = "Choose where to save the JPG files."
            panel.directoryURL = files.first?.url.deletingLastPathComponent()
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            folder = chosen
        }

        let job = HEICConversionJob(
            items: HEICConversionJob.plan(files.map(\.url), into: folder),
            quality: quality, keepMetadata: keepMetadata, keepHDR: keepHDR, preserveDates: preserveDates)
        let trash = trashOriginals, reveal = showInFinder
        isConverting = true
        progress = 0
        Task {
            let result = await job.run { value in
                Task { @MainActor in self.progress = value }
            }
            isConverting = false
            var problems: [String] = []
            if !result.failed.isEmpty {
                problems.append("Couldn't convert: " + result.failed.joined(separator: ", "))
            }
            if trash {
                // Only originals whose JPG was written successfully go to the Trash.
                var trashed: Set<URL> = []
                var kept: [String] = []
                for item in result.converted {
                    do {
                        try FileManager.default.trashItem(at: item.source, resultingItemURL: nil)
                        trashed.insert(item.source)
                    } catch {
                        kept.append(item.source.lastPathComponent)
                    }
                }
                files.removeAll { trashed.contains($0.url) }
                if !kept.isEmpty { problems.append("Couldn't move to the Trash: " + kept.joined(separator: ", ")) }
            }
            if reveal, !result.converted.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(result.converted.map(\.destination))
            }
            if !problems.isEmpty { errorMessage = problems.joined(separator: "\n") }
        }
    }
}

/// Converts HEIC/HEIF photos to JPEG files. Runs off the main thread.
struct HEICConversionJob: Sendable {
    struct Item: Sendable {
        let source: URL
        let destination: URL
    }

    let items: [Item]
    let quality: Double
    let keepMetadata: Bool
    /// Copy an HDR photo's gain map, so it still shows brighter highlights on HDR displays.
    let keepHDR: Bool
    /// Give each JPG its original's creation and modification dates.
    let preserveDates: Bool

    /// Picks a destination for each photo up front: `name.jpg` next to the original (or in `folder`),
    /// numbered `name 2.jpg`, `name 3.jpg`… so nothing existing or converted in this run is overwritten.
    static func plan(_ sources: [URL], into folder: URL?) -> [Item] {
        var taken = Set<String>()
        return sources.map { source in
            let dir = folder ?? source.deletingLastPathComponent()
            let base = source.deletingPathExtension().lastPathComponent
            var candidate = dir.appendingPathComponent(base).appendingPathExtension("jpg")
            var n = 2
            while taken.contains(candidate.path.lowercased()) || FileManager.default.fileExists(atPath: candidate.path) {
                candidate = dir.appendingPathComponent("\(base) \(n)").appendingPathExtension("jpg")
                n += 1
            }
            taken.insert(candidate.path.lowercased())
            return Item(source: source, destination: candidate)
        }
    }

    /// Returns the items that converted, in order, and the names of the photos that didn't.
    func run(progress: @escaping @Sendable (Double) -> Void) async -> (converted: [Item], failed: [String]) {
        await Task.detached(priority: .userInitiated) {
            let lock = NSLock()
            var converted = [Item?](repeating: nil, count: items.count)
            var done = 0
            DispatchQueue.concurrentPerform(iterations: items.count) { i in
                let ok = convert(items[i])
                lock.lock()
                if ok { converted[i] = items[i] }
                done += 1
                let fraction = Double(done) / Double(items.count)
                lock.unlock()
                progress(fraction)
            }
            let failed = items.indices.filter { converted[$0] == nil }.map { items[$0].source.lastPathComponent }
            return (converted.compactMap { $0 }, failed)
        }.value
    }

    /// HDR photos store their extra brightness as a gain map next to the normal image; JPEG can carry it too.
    /// Newer photos use the ISO (Adaptive HDR) format, older iPhone photos Apple's own.
    private func copyGainMap(from source: CGImageSource, index: Int, to destination: CGImageDestination) {
        var types: [CFString] = []
        if #available(macOS 15.0, *) { types.append(kCGImageAuxiliaryDataTypeISOGainMap) }
        types.append(kCGImageAuxiliaryDataTypeHDRGainMap)
        for type in types {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, type) {
                CGImageDestinationAddAuxiliaryDataInfo(destination, type, info)
            }
        }
    }

    /// Writes one JPEG. The primary image is used for files that hold several (bursts, Live Photo stills).
    private func convert(_ item: Item) -> Bool {
        guard let source = CGImageSourceCreateWithURL(item.source as CFURL, nil),
              let destination = CGImageDestinationCreateWithURL(
                item.destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if keepMetadata {
            // Copies EXIF, GPS, TIFF and the colour profile along with the pixels.
            CGImageDestinationAddImageFromSource(destination, source, index, options as CFDictionary)
        } else {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { return false }
            // Keep only the orientation so the photo isn't shown sideways.
            let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            if let orientation = props?[kCGImagePropertyOrientation] {
                options[kCGImagePropertyOrientation] = orientation
            }
            CGImageDestinationAddImage(destination, image, options as CFDictionary)
        }
        if keepHDR {
            copyGainMap(from: source, index: index, to: destination)
        }
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: item.destination)
            return false
        }
        if preserveDates {
            copyDates(from: item.source, to: item.destination)
        }
        return true
    }

    private func copyDates(from source: URL, to destination: URL) {
        guard let original = try? source.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]) else { return }
        var dates = URLResourceValues()
        dates.creationDate = original.creationDate
        dates.contentModificationDate = original.contentModificationDate
        var target = destination
        try? target.setResourceValues(dates)
    }
}
