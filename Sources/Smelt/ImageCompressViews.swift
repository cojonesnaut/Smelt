import SwiftUI
import ImageIO
import UniformTypeIdentifiers

struct ImageFile: Identifiable {
    let id = UUID()
    let url: URL
    let format: ImageCompressionJob.Format
    /// Size as displayed, orientation applied.
    let pixelSize: CGSize
    let fileSize: Int64
    let thumbnail: NSImage?
    /// Set after compressing.
    var outcome: ImageCompressionJob.Outcome?

    var name: String { url.lastPathComponent }

    /// nil when the file isn't an image this tool can compress.
    init?(url: URL) {
        guard let format = ImageCompressionJob.outputFormat(for: url),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let width = props[kCGImagePropertyPixelWidth] as? CGFloat ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? CGFloat ?? 0
        let rotated = (props[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
        self.url = url
        self.format = format
        pixelSize = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        fileSize = PDFCompressionJob.fileSize(url)
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 128] as CFDictionary
        thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options)
            .map { NSImage(cgImage: $0, size: .zero) }
    }

    /// "PNG", or "HEIC → JPG" when the format changes.
    var formatLabel: String {
        let from = url.pathExtension.uppercased()
        let to = format == .jpeg ? "JPG" : "PNG"
        let same = (format == .jpeg && ["JPG", "JPEG"].contains(from)) || (format == .png && from == "PNG")
        return same ? from : "\(from) → \(to)"
    }
}

@MainActor
final class ImageCompressStore: ObservableObject {
    private static let levelKey = "imageCompressionLevel"

    @Published var files: [ImageFile] = []
    /// The compression slider, 5–100.
    @Published var level: Double {
        didSet { UserDefaults.standard.set(level, forKey: Self.levelKey) }
    }
    @Published var keepMetadata = false
    @Published var location: OutputLocation = .sameFolder
    @Published var showInFinder = true
    @Published var isCompressing = false
    @Published var progress: Double = 0
    @Published var errorMessage: String?

    init() {
        let stored = UserDefaults.standard.double(forKey: Self.levelKey)
        level = (5...100).contains(stored) ? stored : 30
    }

    var compressionLevel: ImageCompressionLevel { ImageCompressionLevel(factor: Int(level.rounded())) }
    var canCompress: Bool { !files.isEmpty && !isCompressing }

    func add(urls: [URL]) {
        var skipped: [String] = []
        func addFile(_ url: URL) {
            guard let file = ImageFile(url: url) else { skipped.append(url.lastPathComponent); return }
            guard !files.contains(where: { $0.url == file.url }) else { return }
            files.append(file)
        }
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let items = (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                items.filter { item in
                    UTType(filenameExtension: item.pathExtension).map { type in
                        ImageCompressionJob.acceptedTypes.contains { type.conforms(to: $0) }
                    } ?? false
                }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                .forEach(addFile)
            } else {
                addFile(url)
            }
        }
        if !skipped.isEmpty {
            errorMessage = "Only JPEG, PNG, HEIC, WebP, AVIF, BMP and TIFF images can be compressed (GIFs and animated PNGs aren't supported). Skipped: "
                + skipped.joined(separator: ", ")
        }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = ImageCompressionJob.acceptedTypes
        panel.prompt = "Add"
        panel.message = "Choose images, or folders that contain them."
        if panel.runModal() == .OK { add(urls: panel.urls) }
    }

    func remove(_ file: ImageFile) { files.removeAll { $0.id == file.id } }
    func clear() { files.removeAll() }

    func sortByName(ascending: Bool) {
        files.sort {
            let r = $0.name.localizedStandardCompare($1.name)
            return ascending ? r == .orderedAscending : r == .orderedDescending
        }
    }

    func reverse() { files.reverse() }

    func compress() {
        guard canCompress else { return }
        var folder: URL?
        if location == .chooseFolder {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Compress Here"
            panel.message = "Choose where to save the compressed images."
            panel.directoryURL = files.first?.url.deletingLastPathComponent()
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            folder = chosen
        }
        let ids = files.map(\.id)
        let job = ImageCompressionJob(items: ImageCompressionJob.plan(files.map { ($0.url, $0.format) }, into: folder),
                                      level: compressionLevel, keepMetadata: keepMetadata)
        let reveal = showInFinder
        isCompressing = true
        progress = 0
        for i in files.indices { files[i].outcome = nil }
        Task {
            let outcomes = await job.run { value in
                Task { @MainActor in self.progress = value }
            }
            isCompressing = false
            var written: [URL] = [], failed: [String] = []
            for (i, outcome) in outcomes.enumerated() {
                if let index = files.firstIndex(where: { $0.id == ids[i] }) { files[index].outcome = outcome }
                switch outcome {
                case .compressed: written.append(job.items[i].destination)
                case .failed: failed.append(job.items[i].source.lastPathComponent)
                case .alreadyCompact: break
                }
            }
            if reveal, !written.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(written) }
            if !failed.isEmpty { errorMessage = "Couldn't compress: " + failed.joined(separator: ", ") }
        }
    }
}

// MARK: - Left panel

struct ImageCompressPanel: View {
    @EnvironmentObject private var store: ImageCompressStore
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(title: AppTool.compressImages.title, canClear: !store.files.isEmpty,
                       onAdd: { store.presentOpenPanel() }, onClear: { store.clear() })
            dropZone
                .padding(.leading, 18)
                .padding(.trailing, 15)
                .padding(.top, 17)
                .padding(.bottom, 17)
        }
    }

    private var dropZone: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(dropTargeted ? Theme.text.opacity(0.04) : .clear)
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(dropTargeted ? Theme.outline : Theme.dashed,
                              style: StrokeStyle(lineWidth: dropTargeted ? 1.5 : 1, dash: [3, 3]))
            if store.files.isEmpty {
                emptyState
            } else {
                imageList.padding(8)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(from: providers) { store.add(urls: $0) }
            return true
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            ImageCompressToolIcon()
                .scaleEffect(2.2)
                .frame(width: 110, height: 104)
            Text("Drag and drop images here.")
                .font(Theme.body)
                .foregroundStyle(Theme.secondaryText)
                .padding(.top, 14)
            Text("JPEG, PNG, HEIC, WebP, AVIF, BMP, TIFF")
                .font(.system(size: 11))
                .foregroundStyle(Theme.mutedText)
                .padding(.top, 4)
            Button { store.presentOpenPanel() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus").font(.system(size: 13, weight: .regular))
                    Text("Add Files")
                }
            }
            .buttonStyle(GlassRectButtonStyle(prominent: true))
            .frame(width: 136)
            .padding(.top, 15)
        }
        .offset(y: -12)
    }

    private var imageList: some View {
        VStack(spacing: 0) {
            HStack {
                Text(summary)
                Spacer()
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(store.files) { file in
                        ImageRow(file: file) { withAnimation(.easeOut(duration: 0.15)) { store.remove(file) } }
                    }
                }
                .padding(.bottom, 4)
            }
        }
    }

    /// "3 images" before compressing, "3 images · saved 12.4 MB" after.
    private var summary: String {
        let count = store.files.count
        var text = "\(count) image\(count == 1 ? "" : "s")"
        let saved = store.files.reduce(Int64(0)) { total, file in
            if case .compressed(let before, let after) = file.outcome { return total + before - after }
            return total
        }
        if saved > 0 { text += " · saved " + ByteCountFormatter.string(fromByteCount: saved, countStyle: .file) }
        return text
    }
}

private struct ImageRow: View {
    let file: ImageFile
    let onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let thumbnail = file.thumbnail {
                    Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo").foregroundStyle(Theme.mutedText)
                }
            }
            .frame(width: 42, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.fieldBorder, lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 3) {
                Text(file.name)
                    .font(Theme.body)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(details)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            if let result {
                Text(result)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.text)
            }
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hovering ? Theme.text : Theme.mutedText)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(hovering ? Theme.disabledButton : .clear))
            }
            .buttonStyle(.plain)
            .help("Remove")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(hovering ? Theme.rowHover : Theme.row))
        .onHover { hovering = $0 }
    }

    private var details: String {
        let size = ByteCountFormatter.string(fromByteCount: file.fileSize, countStyle: .file)
        let base = "\(file.formatLabel) · \(Int(file.pixelSize.width)) × \(Int(file.pixelSize.height)) · \(size)"
        switch file.outcome {
        case .compressed(_, let after):
            return "\(base) → \(ByteCountFormatter.string(fromByteCount: after, countStyle: .file))"
        case .alreadyCompact: return "\(base) · already compact, not saved"
        case .failed: return "\(base) · couldn't compress"
        case nil: return base
        }
    }

    /// "−74%" after a successful compression.
    private var result: String? {
        guard case .compressed(let before, let after) = file.outcome, before > 0 else { return nil }
        // Round the saving down, so a tiny remainder shows as −99% rather than −100%.
        let kept = Int((Double(after) * 100 / Double(before)).rounded(.up))
        return "−\(min(99, max(1, 100 - kept)))%"
    }
}

// MARK: - Options

struct ImageCompressOptionsPanel: View {
    @EnvironmentObject private var store: ImageCompressStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    compression
                    OptionDivider()
                    OptionToggle(title: "Keep Metadata", isOn: $store.keepMetadata,
                                 on: "Camera details, dates, location and other metadata are kept.",
                                 off: "Camera details, dates, location and other metadata are removed. The colour profile, orientation and resolution are always kept.")
                    OptionDivider()
                    SaveToOption(id: "imageCompressSaveTo", location: $store.location,
                                 caption: "Saved as “name (compressed)”. Originals are never changed, and an image that wouldn't get smaller isn't saved.")
                    OptionDivider()
                    OptionToggle(title: "Show Files in Finder", isOn: $store.showInFinder,
                                 on: "The compressed images are selected in Finder when compressing finishes.",
                                 off: "Finder isn't opened after compressing.")
                }
                .padding(.horizontal, 16)
                .padding(.top, 15)
            }
            .scrollIndicators(.never)

            OptionsActionButton(title: "Compress", busyTitle: "Compressing…", busy: store.isCompressing,
                                progress: store.progress, enabled: store.canCompress) { store.compress() }
        }
    }

    private var compression: some View {
        let level = store.compressionLevel
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading("Compression")
                Spacer()
                Text("\(level.factor)")
                    .font(Theme.body.monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(height: 16)
            .padding(.bottom, 14)

            HStack(spacing: 12) {
                VStack(spacing: 4) {
                    Slider(value: $store.level, in: 5...100, step: 1)
                        .tint(Theme.outline)
                        .controlSize(.small)
                    HStack {
                        Text("Better quality")
                        Spacer()
                        Text("Smaller files")
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.mutedText)
                }
                OptionPill(title: "Default", selected: level.factor == 30) { store.level = 30 }
            }
            OptionCaption(caption(level))
        }
    }

    private func caption(_ level: ImageCompressionLevel) -> String {
        let png = level.pngQuality >= 100
            ? "PNGs are reduced to a palette of up to \(level.pngColors) colours"
            : "PNGs are reduced to at most \(level.pngColors) colours, fewer when quality \(level.pngQuality) allows"
        return "JPEGs are re-encoded at quality \(level.jpegQuality). \(png). HEIC, WebP, AVIF and BMP become JPEG (PNG if transparent); TIFF becomes PNG."
    }
}

/// A photo being squeezed: a neutral photo card with a graphite compress-arrows badge.
struct ImageCompressToolIcon: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(hex: 0xFBFBFC))
                .frame(width: 34, height: 28)
                .overlay(
                    Image(systemName: "photo")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color(hex: 0x9C9EA6))
                )
                .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                .offset(x: -3, y: -2)
            Circle()
                .fill(LinearGradient(colors: [Color(hex: 0x7A7D86), Color(hex: 0x4A4C54)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                )
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .offset(x: 12, y: 13)
        }
        .frame(width: 48, height: 48)
    }
}
