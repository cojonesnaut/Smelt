import SwiftUI
import ImageIO
import UniformTypeIdentifiers

struct ResizeFile: Identifiable {
    let id = UUID()
    let url: URL
    /// Size as displayed, orientation applied.
    let pixelSize: CGSize
    let fileSize: Int64
    let thumbnail: NSImage?
    /// Set after resizing.
    var outcome: ImageResizeJob.Outcome?

    var name: String { url.lastPathComponent }

    /// nil when the file isn't an image this tool can resize.
    init?(url: URL) {
        guard ImageWriter.outputType(for: url) != nil,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let width = props[kCGImagePropertyPixelWidth] as? CGFloat ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? CGFloat ?? 0
        guard width > 0, height > 0 else { return nil }
        let rotated = (props[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
        self.url = url
        pixelSize = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        fileSize = PDFCompressionJob.fileSize(url)
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 128] as CFDictionary
        thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options)
            .map { NSImage(cgImage: $0, size: .zero) }
    }
}

@MainActor
final class ResizeStore: ObservableObject {
    @Published var files: [ResizeFile] = []
    @Published var mode: ResizeSpec.Mode { didSet { save(mode.rawValue, "mode"); clearOutcomes() } }
    @Published var length: Int { didSet { save(length, "length"); clearOutcomes() } }
    @Published var percent: Int { didSet { save(percent, "percent"); clearOutcomes() } }
    @Published var boxWidth: Int { didSet { save(boxWidth, "boxWidth"); clearOutcomes() } }
    @Published var boxHeight: Int { didSet { save(boxHeight, "boxHeight"); clearOutcomes() } }
    @Published var enlarge = false { didSet { clearOutcomes() } }
    @Published var format: ResizeFormat { didSet { save(format.rawValue, "format"); clearOutcomes() } }
    /// JPEG and HEIC quality, 50–100.
    @Published var quality: Double { didSet { save(quality, "quality") } }
    @Published var keepMetadata = true
    @Published var location: OutputLocation = .sameFolder
    @Published var trashOriginals = false
    @Published var showInFinder = true
    @Published var isResizing = false
    @Published var progress: Double = 0
    @Published var errorMessage: String?

    static let lengthPresets = [1080, 1920, 2048, 3840]
    static let percentPresets = [25, 50, 75]
    static let boxPresets = [(1280, 720), (1920, 1080), (3840, 2160)]

    init() {
        let d = UserDefaults.standard
        func int(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>) -> Int {
            let v = d.integer(forKey: "resize." + key)
            return range.contains(v) ? v : fallback
        }
        mode = d.string(forKey: "resize.mode").flatMap(ResizeSpec.Mode.init) ?? .longEdge
        length = int("length", 2048, 1...Self.maxPixels)
        percent = int("percent", 50, 1...1000)
        boxWidth = int("boxWidth", 1920, 1...Self.maxPixels)
        boxHeight = int("boxHeight", 1080, 1...Self.maxPixels)
        format = d.string(forKey: "resize.format").flatMap(ResizeFormat.init) ?? .original
        let q = d.double(forKey: "resize.quality")
        quality = (50...100).contains(q) ? q : 85
    }

    static let maxPixels = 30000

    private func save(_ value: Any, _ key: String) { UserDefaults.standard.set(value, forKey: "resize." + key) }

    var spec: ResizeSpec {
        ResizeSpec(mode: mode, length: length, percent: percent, boxWidth: boxWidth, boxHeight: boxHeight, enlarge: enlarge)
    }

    var canResize: Bool { !files.isEmpty && !isResizing }

    /// Whether any image will be saved in a lossy format, so the quality setting matters.
    var usesQuality: Bool {
        files.isEmpty ? format != .png
            : files.contains { format.outputType(for: $0.url).map(ResizeFormat.isLossy) ?? false }
    }

    func outputType(_ file: ResizeFile) -> UTType? { format.outputType(for: file.url) }

    /// "PNG", or "PNG → JPG" when the format changes.
    func formatLabel(_ file: ResizeFile) -> String {
        let from = file.url.pathExtension.uppercased()
        guard let to = outputType(file) else { return from }
        let same = UTType(filenameExtension: file.url.pathExtension)?.conforms(to: to) == true
        let name = to == .jpeg ? "JPG" : (to.preferredFilenameExtension ?? "").uppercased()
        return same ? from : "\(from) → \(name)"
    }

    // MARK: Adding

    func add(urls: [URL]) {
        var skipped: [String] = []
        func addFile(_ url: URL) {
            guard let file = ResizeFile(url: url) else { skipped.append(url.lastPathComponent); return }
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
            errorMessage = "Only JPEG, PNG, HEIC, WebP, AVIF, BMP and TIFF images can be resized (GIFs and animated PNGs aren't supported). Skipped: "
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

    func remove(_ file: ResizeFile) { files.removeAll { $0.id == file.id } }
    func clear() { files.removeAll() }

    func sortByName(ascending: Bool) {
        files.sort {
            let r = $0.name.localizedStandardCompare($1.name)
            return ascending ? r == .orderedAscending : r == .orderedDescending
        }
    }

    func reverse() { files.reverse() }

    private func clearOutcomes() {
        if files.contains(where: { $0.outcome != nil }) {
            for i in files.indices { files[i].outcome = nil }
        }
    }

    // MARK: Resizing

    func resize() {
        guard canResize else { return }
        var folder: URL?
        if location == .chooseFolder {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Resize Here"
            panel.message = "Choose where to save the resized images."
            panel.directoryURL = files.first?.url.deletingLastPathComponent()
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            folder = chosen
        }
        let ready = files.compactMap { file in outputType(file).map { (file.id, file.url, $0) } }
        let ids = ready.map(\.0)
        let job = ImageResizeJob(items: ImageWriter.plan(ready.map { ($0.1, $0.2) }, into: folder, suffix: "resized"),
                                 spec: spec, quality: Int(quality.rounded()), keepMetadata: keepMetadata)
        let reveal = showInFinder, trash = trashOriginals
        isResizing = true
        progress = 0
        for i in files.indices { files[i].outcome = nil }
        Task {
            let outcomes = await job.run { value in
                Task { @MainActor in self.progress = value }
            }
            isResizing = false
            var written: [URL] = [], failed: [String] = [], doneIDs: [ResizeFile.ID] = []
            for (i, outcome) in outcomes.enumerated() {
                if let index = files.firstIndex(where: { $0.id == ids[i] }) { files[index].outcome = outcome }
                switch outcome {
                case .resized, .unchanged:
                    written.append(job.items[i].destination)
                    doneIDs.append(ids[i])
                case .failed: failed.append(job.items[i].source.lastPathComponent)
                }
            }
            var problems: [String] = []
            if !failed.isEmpty { problems.append("Couldn't resize: " + failed.joined(separator: ", ")) }
            if trash {
                // Only originals whose resized copy was written go to the Trash; they leave the list too.
                var kept: [String] = []
                for id in doneIDs {
                    guard let file = files.first(where: { $0.id == id }) else { continue }
                    do {
                        try FileManager.default.trashItem(at: file.url, resultingItemURL: nil)
                        remove(file)
                    } catch {
                        kept.append(file.name)
                    }
                }
                if !kept.isEmpty { problems.append("Couldn't move to the Trash: " + kept.joined(separator: ", ")) }
            }
            if reveal, !written.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(written) }
            if !problems.isEmpty { errorMessage = problems.joined(separator: "\n") }
        }
    }
}

// MARK: - Left panel

struct ResizePanel: View {
    @EnvironmentObject private var store: ResizeStore
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(title: AppTool.resizeImages.title, canClear: !store.files.isEmpty,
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
            ResizeToolIcon()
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
                        ResizeRow(file: file) { withAnimation(.easeOut(duration: 0.15)) { store.remove(file) } }
                    }
                }
                .padding(.bottom, 4)
            }
        }
    }

    /// "3 images" before resizing, "3 images · 24.1 MB → 3.2 MB" after.
    private var summary: String {
        let count = store.files.count
        var text = "\(count) image\(count == 1 ? "" : "s")"
        var before: Int64 = 0, after: Int64 = 0
        for file in store.files {
            switch file.outcome {
            case .resized(_, let bytes), .unchanged(let bytes):
                before += file.fileSize
                after += bytes
            default: break
            }
        }
        if after > 0 {
            text += " · " + ByteCountFormatter.string(fromByteCount: before, countStyle: .file)
                + " → " + ByteCountFormatter.string(fromByteCount: after, countStyle: .file)
        }
        return text
    }
}

private struct ResizeRow: View {
    @EnvironmentObject private var store: ResizeStore
    let file: ResizeFile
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
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol.name).foregroundStyle(symbol.color)
                }
                Text(newSize)
                    .foregroundStyle(Theme.text)
            }
            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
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
        let base = "\(store.formatLabel(file)) · \(Int(file.pixelSize.width)) × \(Int(file.pixelSize.height)) · \(size)"
        switch file.outcome {
        case .resized(_, let bytes): return "\(base) → \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        case .unchanged(let bytes):
            return "\(base) → \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)), already this size"
        case .failed: return "\(base) · couldn't resize"
        case nil: return base
        }
    }

    /// "→ 2048 × 1536" live from the options, or the size saved.
    private var newSize: String {
        let size: CGSize
        if case .resized(let saved, _) = file.outcome { size = saved } else { size = store.spec.size(for: file.pixelSize) }
        if size == file.pixelSize { return "Same size" }
        return "→ \(Int(size.width)) × \(Int(size.height))"
    }

    private var symbol: (name: String, color: Color)? {
        switch file.outcome {
        case .resized, .unchanged: ("checkmark.circle.fill", CropStatus.done)
        case .failed: ("exclamationmark.circle.fill", Theme.danger)
        case nil: nil
        }
    }
}

// MARK: - Options

struct ResizeOptionsPanel: View {
    @EnvironmentObject private var store: ResizeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    resizeBy
                    OptionDivider()
                    OptionToggle(title: "Enlarge Smaller Images", isOn: $store.enlarge,
                                 on: "Images smaller than this are enlarged to it.",
                                 off: "Images already smaller than this keep their own size.")
                    OptionDivider()
                    formatOption
                    if store.usesQuality {
                        OptionDivider()
                        qualityOption
                    }
                    OptionDivider()
                    OptionToggle(title: "Keep Metadata", isOn: $store.keepMetadata,
                                 on: "Camera details, dates, location and other metadata are kept.",
                                 off: "Camera details, dates, location and other metadata are removed. The colour profile, orientation and resolution are always kept.")
                    OptionDivider()
                    SaveToOption(id: "resizeSaveTo", location: $store.location,
                                 caption: "Saved as “name (resized)”. Originals are never changed.")
                    OptionDivider()
                    OptionToggle(title: "Trash Originals", isOn: $store.trashOriginals,
                                 on: "After an image is resized successfully, the original is moved to the Trash.",
                                 off: "Originals are left where they are.")
                    OptionDivider()
                    OptionToggle(title: "Show Files in Finder", isOn: $store.showInFinder,
                                 on: "The resized images are selected in Finder when resizing finishes.",
                                 off: "Finder isn't opened after resizing.")
                }
                .padding(.horizontal, 16)
                .padding(.top, 15)
            }
            .scrollIndicators(.never)

            OptionsActionButton(title: "Resize", busyTitle: "Resizing…", busy: store.isResizing,
                                progress: store.progress, enabled: store.canResize) { store.resize() }
        }
    }

    private var resizeBy: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionHeading("Resize By").frame(height: 16).padding(.bottom, 16)
            PopupField(
                id: "resizeMode",
                items: [DropdownItem(id: ResizeSpec.Mode.longEdge.rawValue, title: "Long edge"),
                        DropdownItem(id: ResizeSpec.Mode.width.rawValue, title: "Width"),
                        DropdownItem(id: ResizeSpec.Mode.height.rawValue, title: "Height"),
                        DropdownItem(id: ResizeSpec.Mode.percent.rawValue, title: "Percentage"),
                        DropdownItem(id: ResizeSpec.Mode.fit.rawValue, title: "Fit within a box")],
                selectedID: store.mode.rawValue
            ) { store.mode = ResizeSpec.Mode(rawValue: $0) ?? .longEdge }
            .padding(.bottom, 14)

            switch store.mode {
            case .longEdge, .width, .height:
                PixelField(label: "", value: store.length) { store.length = min(max(1, $0), ResizeStore.maxPixels) }
                presets(ResizeStore.lengthPresets.map { n in ("\(n)", n == store.length, { store.length = n }) })
            case .percent:
                PixelField(label: "", value: store.percent, unit: "%") { store.percent = min(max(1, $0), 1000) }
                presets(ResizeStore.percentPresets.map { n in ("\(n)%", n == store.percent, { store.percent = n }) })
            case .fit:
                HStack(spacing: 16) {
                    PixelField(label: "W", value: store.boxWidth) { store.boxWidth = min(max(1, $0), ResizeStore.maxPixels) }
                    PixelField(label: "H", value: store.boxHeight) { store.boxHeight = min(max(1, $0), ResizeStore.maxPixels) }
                }
                presets(ResizeStore.boxPresets.map { w, h in
                    ("\(w) × \(h)", store.boxWidth == w && store.boxHeight == h, { store.boxWidth = w; store.boxHeight = h })
                })
            }
            OptionCaption(caption)
        }
    }

    private func presets(_ items: [(title: String, selected: Bool, action: () -> Void)]) -> some View {
        HStack(spacing: 5) {
            ForEach(items.indices, id: \.self) { i in
                OptionPill(title: items[i].title, selected: items[i].selected, action: items[i].action)
            }
        }
        .padding(.top, 10)
    }

    private var caption: String {
        switch store.mode {
        case .longEdge: "Each image's longer side becomes \(store.length) px; the other side follows, keeping its shape."
        case .width: "Each image becomes \(store.length) px wide; the height follows, keeping its shape."
        case .height: "Each image becomes \(store.length) px high; the width follows, keeping its shape."
        case .percent: "Each image's width and height are scaled to \(store.percent)%."
        case .fit: "Each image is scaled to fit within \(store.boxWidth) × \(store.boxHeight) px, keeping its shape."
        }
    }

    private var formatOption: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionHeading("Format").frame(height: 16).padding(.bottom, 14)
            HStack(spacing: 5) {
                ForEach(ResizeFormat.allCases, id: \.self) { format in
                    OptionPill(title: format.title, selected: store.format == format) { store.format = format }
                }
            }
            OptionCaption(formatCaption)
        }
    }

    private var formatCaption: String {
        switch store.format {
        case .original: "Images keep their format. WebP and AVIF become JPEG (PNG if transparent), since macOS can't write them."
        case .jpeg: "Saved as JPEG, encoded with jpegli. Transparent areas become white."
        case .png: "Saved as PNG, losslessly. Files are larger than JPEG or HEIC for photos."
        case .heic: "Saved as HEIC: about half the size of JPEG at the same quality."
        }
    }

    private var qualityOption: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading("Quality")
                Spacer()
                Text("\(Int(store.quality.rounded()))")
                    .font(Theme.body.monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(height: 16)
            .padding(.bottom, 14)
            HStack(spacing: 12) {
                Slider(value: $store.quality, in: 50...100, step: 1)
                    .tint(Theme.outline)
                    .controlSize(.small)
                OptionPill(title: "Default", selected: Int(store.quality.rounded()) == 85) { store.quality = 85 }
            }
            OptionCaption("For JPEG and HEIC. Higher keeps more detail but makes larger files; 85 looks like the original at a fraction of its size.")
        }
    }
}

/// A photo with a graphite resize-arrows badge.
struct ResizeToolIcon: View {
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
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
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
