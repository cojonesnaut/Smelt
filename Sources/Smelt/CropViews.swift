import SwiftUI
import ImageIO
import UniformTypeIdentifiers

struct CropFile: Identifiable {
    let id = UUID()
    let url: URL
    /// What the cropped image is saved as.
    let outputType: UTType
    /// Size as displayed, orientation applied: the space crop rectangles are drawn in.
    let pixelSize: CGSize
    let fileSize: Int64
    let thumbnail: NSImage?
    /// Set after cropping.
    var outcome: ImageCropJob.Outcome?

    var name: String { url.lastPathComponent }

    /// nil when the file isn't an image this tool can crop.
    init?(url: URL) {
        guard let type = ImageCropJob.outputType(for: url),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let width = props[kCGImagePropertyPixelWidth] as? CGFloat ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? CGFloat ?? 0
        guard width > 0, height > 0 else { return nil }
        let rotated = (props[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
        self.url = url
        outputType = type
        pixelSize = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        fileSize = PDFCompressionJob.fileSize(url)
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 128] as CFDictionary
        thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options)
            .map { NSImage(cgImage: $0, size: .zero) }
    }

    /// "PNG", or "WEBP → JPG" when the format changes.
    var formatLabel: String {
        let from = url.pathExtension.uppercased()
        let sameType = UTType(filenameExtension: url.pathExtension)?.conforms(to: outputType) == true
        let to = (outputType.preferredFilenameExtension ?? "").uppercased()
        return sameType ? from : "\(from) → \(to)"
    }
}

/// The shape the crop is held to while it's drawn or edited.
enum CropAspect: Hashable {
    case free, original, fixed(Int, Int)

    static let presets: [CropAspect] = [.free, .original, .fixed(1, 1), .fixed(4, 3), .fixed(3, 2), .fixed(16, 9)]

    var title: String {
        switch self {
        case .free: "Free"
        case .original: "Original"
        case .fixed(let w, let h): "\(w):\(h)"
        }
    }
}

@MainActor
final class CropStore: ObservableObject {
    @Published var files: [CropFile] = []
    /// The image the crop rectangle is drawn on.
    @Published var selectedID: CropFile.ID?
    /// The crop in display pixels of `referenceSize`; nil until one is drawn.
    @Published var cropRect: CGRect?
    @Published var referenceSize: CGSize = .zero
    /// The image the crop was last drawn on, if it's still in the list.
    @Published private(set) var referenceID: CropFile.ID?
    @Published var mode: CropSpec.Mode = .pixels { didSet { clearOutcomes() } }
    @Published var anchor: CropSpec.Anchor = .topLeft { didSet { clearOutcomes() } }
    @Published var aspect: CropAspect = .free { didSet { applyAspect() } }
    /// Turns a fixed ratio on its side: 4:3 becomes 3:4.
    @Published var aspectFlipped = false { didSet { if !turning { applyAspect() } } }
    /// Set while a rotation turns the ratio along with the crop, which it already fits.
    private var turning = false
    /// Rotation and flip applied to every image, on top of its own orientation.
    @Published private(set) var transform: ImageTransform = .identity
    @Published var losslessJPEG = true
    @Published var keepMetadata = true
    @Published var location: OutputLocation = .sameFolder
    /// Moves each original to the Trash once its cropped copy has been written.
    @Published var trashOriginals = false
    @Published var showInFinder = true
    @Published var isCropping = false
    @Published var progress: Double = 0
    @Published var errorMessage: String?

    var selectedFile: CropFile? { files.first { $0.id == selectedID } }

    var spec: CropSpec? {
        guard let cropRect, cropRect.width >= 1, cropRect.height >= 1,
              referenceSize.width > 0, referenceSize.height > 0 else { return nil }
        return CropSpec(rect: cropRect, referenceSize: referenceSize, mode: mode, anchor: anchor)
    }

    /// Something to save: a crop, or a rotation or flip of whole images.
    var canCrop: Bool { !files.isEmpty && !isCropping && (spec != nil || !transform.isIdentity) }

    /// `file`'s size as shown, rotation and flip applied: the space crop rectangles are drawn in.
    func shownSize(_ file: CropFile) -> CGSize { transform.size(file.pixelSize) }

    var referenceFile: CropFile? { files.first { $0.id == referenceID } }

    /// Width ÷ height the crop is held to; nil for free. "Original" is the selected image's own shape.
    var aspectRatio: CGFloat? {
        let ratio: CGFloat
        switch aspect {
        case .free: return nil
        case .original:
            guard let size = selectedFile.map(shownSize) ?? (referenceSize.width > 0 ? referenceSize : nil),
                  size.width > 0, size.height > 0 else { return nil }
            ratio = size.width / size.height
        case .fixed(let w, let h): ratio = CGFloat(w) / CGFloat(h)
        }
        return aspectFlipped ? 1 / ratio : ratio
    }

    // MARK: Adding

    func add(urls: [URL]) {
        var skipped: [String] = []
        func addFile(_ url: URL) {
            guard let file = CropFile(url: url) else { skipped.append(url.lastPathComponent); return }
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
                        ImageCropJob.acceptedTypes.contains { type.conforms(to: $0) }
                    } ?? false
                }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                .forEach(addFile)
            } else {
                addFile(url)
            }
        }
        if selectedFile == nil { selectedID = files.first?.id }
        if !skipped.isEmpty {
            errorMessage = "Only JPEG, PNG, HEIC, WebP, AVIF, BMP and TIFF images can be cropped (GIFs and animated PNGs aren't supported). Skipped: "
                + skipped.joined(separator: ", ")
        }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = ImageCropJob.acceptedTypes
        panel.prompt = "Add"
        panel.message = "Choose images, or folders that contain them."
        if panel.runModal() == .OK { add(urls: panel.urls) }
    }

    // MARK: Editing

    func select(_ file: CropFile) { selectedID = file.id }

    /// Selects the image `offset` places from the selected one (← and →).
    func selectAdjacent(_ offset: Int) {
        guard !files.isEmpty else { return }
        let index = files.firstIndex { $0.id == selectedID } ?? 0
        selectedID = files[min(max(0, index + offset), files.count - 1)].id
    }

    func removeSelected() {
        if let file = selectedFile { remove(file) }
    }

    /// Sets the crop as drawn on `file`, which becomes the image it's measured on. Results of an
    /// earlier crop no longer apply, so they're cleared.
    func setCrop(_ rect: CGRect, on file: CropFile) {
        if cropRect != rect { cropRect = rect }
        if referenceSize != shownSize(file) { referenceSize = shownSize(file) }
        if referenceID != file.id { referenceID = file.id }
        clearOutcomes()
    }

    /// Rotates or flips every image by `step`. The crop turns with them, staying on the same part of
    /// the picture, and so does the edge it's anchored to.
    func turn(_ step: ImageTransform) {
        if let rect = cropRect, referenceSize.width > 0 {
            cropRect = step.rect(rect, in: referenceSize)
            referenceSize = step.size(referenceSize)
        }
        let moved = step.unitPoint(x: anchor.x, y: anchor.y)
        if let match = CropSpec.Anchor.allCases.first(where: { $0.x == moved.x && $0.y == moved.y }), match != anchor {
            anchor = match
        }
        transform = transform.then(step)
        // A quarter turn stands a fixed ratio on its side (4:3 becomes 3:4). "Original" follows the image.
        if step.transpose, case .fixed(let w, let h) = aspect, w != h {
            turning = true
            aspectFlipped.toggle()
            turning = false
        }
        clearOutcomes()
    }

    /// Undoes every rotation and flip.
    func resetTransform() { turn(transform.inverse) }

    /// Removes the crop.
    func resetCrop() {
        cropRect = nil
        clearOutcomes()
    }

    /// Sets one side or corner of the crop from the X/Y/W/H fields, in pixels of the image it was drawn on.
    /// A fixed aspect ratio carries a new width over to the height and the other way round.
    func setCropField(x: Int? = nil, y: Int? = nil, width: Int? = nil, height: Int? = nil) {
        guard var r = cropRect else { return }
        let bounds = referenceSize
        if let x { r.origin.x = min(max(0, CGFloat(x)), bounds.width - 1) }
        if let y { r.origin.y = min(max(0, CGFloat(y)), bounds.height - 1) }
        let ratio = aspectRatio
        if let width {
            r.size.width = max(1, CGFloat(width))
            if let ratio { r.size.height = r.width / ratio }
        }
        if let height {
            r.size.height = max(1, CGFloat(height))
            if let ratio { r.size.width = r.height * ratio }
        }
        // Keep it inside the image: shrink what doesn't fit, both sides together with a ratio.
        let room = CGSize(width: bounds.width - r.minX, height: bounds.height - r.minY)
        if let ratio, ratio > 0 {
            let scale = min(1, room.width / r.width, room.height / r.height)
            r.size = CGSize(width: r.width * scale, height: r.height * scale)
        } else {
            r.size = CGSize(width: min(r.width, room.width), height: min(r.height, room.height))
        }
        cropRect = CropGeometry.rounded(r)
        clearOutcomes()
    }

    /// Fits the crop to a newly chosen ratio on the selected image: the same area about the same centre
    /// (as large as the image allows), or, with no crop yet, the largest one centred on the image.
    private func applyAspect() {
        guard let ratio = aspectRatio, let file = selectedFile else { return }
        let bounds = shownSize(file)
        let width: CGFloat, center: CGPoint
        if let shown = spec?.rect(for: bounds)?.rect {
            width = (shown.width * shown.height * ratio).squareRoot()
            center = CGPoint(x: shown.midX, y: shown.midY)
        } else {
            width = min(bounds.width, bounds.height * ratio)
            center = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
        }
        let rect = CropGeometry.sized(anchor: center, width: width, height: width / ratio, dx: 0, dy: 0,
                                      ratio: ratio, in: bounds)
        setCrop(CropGeometry.rounded(rect), on: file)
    }

    private func clearOutcomes() {
        if files.contains(where: { $0.outcome != nil }) {
            for i in files.indices { files[i].outcome = nil }
        }
    }

    func remove(_ file: CropFile) {
        guard let index = files.firstIndex(where: { $0.id == file.id }) else { return }
        files.remove(at: index)
        if selectedID == file.id {
            selectedID = files.isEmpty ? nil : files[min(index, files.count - 1)].id
        }
    }

    func clear() {
        files.removeAll()
        selectedID = nil
    }

    func sortByName(ascending: Bool) {
        files.sort {
            let r = $0.name.localizedStandardCompare($1.name)
            return ascending ? r == .orderedAscending : r == .orderedDescending
        }
    }

    func reverse() { files.reverse() }

    // MARK: Cropping

    func crop() {
        guard canCrop else { return }
        var folder: URL?
        if location == .chooseFolder {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = spec != nil ? "Crop Here" : "Save Here"
            panel.message = spec != nil ? "Choose where to save the cropped images." : "Choose where to save the images."
            panel.directoryURL = files.first?.url.deletingLastPathComponent()
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            folder = chosen
        }
        let ids = files.map(\.id)
        let suffix = spec != nil ? "cropped" : transform.rotates ? "rotated" : "flipped"
        let job = ImageCropJob(items: ImageCropJob.plan(files.map { ($0.url, $0.outputType) }, into: folder, suffix: suffix),
                               spec: spec, transform: transform, losslessJPEG: losslessJPEG, keepMetadata: keepMetadata)
        let reveal = showInFinder, trash = trashOriginals
        isCropping = true
        progress = 0
        for i in files.indices { files[i].outcome = nil }
        Task {
            let outcomes = await job.run { value in
                Task { @MainActor in self.progress = value }
            }
            isCropping = false
            var written: [URL] = [], failed: [String] = [], croppedIDs: [CropFile.ID] = []
            for (i, outcome) in outcomes.enumerated() {
                if let index = files.firstIndex(where: { $0.id == ids[i] }) { files[index].outcome = outcome }
                switch outcome {
                case .cropped:
                    written.append(job.items[i].destination)
                    croppedIDs.append(ids[i])
                case .failed: failed.append(job.items[i].source.lastPathComponent)
                case .outside: break
                }
            }
            var problems: [String] = []
            if !failed.isEmpty { problems.append("Couldn't save: " + failed.joined(separator: ", ")) }
            if trash {
                // Only originals whose cropped copy was written go to the Trash; they leave the list too.
                var kept: [String] = []
                for id in croppedIDs {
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

struct CropPanel: View {
    @EnvironmentObject private var store: CropStore
    @State private var dropTargeted = false
    @FocusState private var focused: Bool
    @StateObject private var viewport = CropViewport()

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(title: AppTool.cropImages.title, canClear: !store.files.isEmpty,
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
                editor.padding(1)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(from: providers) { store.add(urls: $0) }
            return true
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            CropToolIcon()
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

    private var editor: some View {
        VStack(spacing: 0) {
            if let file = store.selectedFile {
                CropCanvas(viewport: viewport, file: file)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack {
                    ZoomBar(viewport: viewport)
                    Spacer()
                    TurnBar()
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 2)
                CropInfo(file: file)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
            Rectangle().fill(Theme.divider).frame(height: 1).padding(.horizontal, 10)
            CropFilmstrip()
        }
        .focusable()
        .focused($focused)
        .onKeyPress(.leftArrow) { store.selectAdjacent(-1); return .handled }
        .onKeyPress(.rightArrow) { store.selectAdjacent(1); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "+=-0")) { press in
            switch press.characters {
            case "+", "=": viewport.step(1)
            case "-": viewport.step(-1)
            default: withAnimation(.easeOut(duration: 0.2)) { viewport.fit() }
            }
            return .handled
        }
        .onKeyPress(.delete) {
            withAnimation(.easeOut(duration: 0.15)) { store.removeSelected() }
            return .handled
        }
        .onChange(of: store.transform) { withAnimation(.easeOut(duration: 0.2)) { viewport.fit() } }
        .onAppear { focused = true }
        .simultaneousGesture(TapGesture().onEnded { focused = true })
    }
}

/// Rotate and flip buttons below the image. They turn every image in the list, and the crop with them.
private struct TurnBar: View {
    @EnvironmentObject private var store: CropStore

    var body: some View {
        HStack(spacing: 6) {
            if !store.transform.isIdentity {
                Text(summary)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                button("arrow.uturn.backward", help: "Undo Rotate and Flip") { store.resetTransform() }
            }
            button("rotate.left", help: "Rotate Left: turns every image 90° anticlockwise") { store.turn(.rotateLeft) }
            button("rotate.right", help: "Rotate Right: turns every image 90° clockwise") { store.turn(.rotateRight) }
            button("arrow.left.and.right.righttriangle.left.righttriangle.right", help: "Flip Horizontal: mirrors every image left to right") {
                store.turn(.flipHorizontal)
            }
            button("arrow.up.and.down.righttriangle.up.righttriangle.down", help: "Flip Vertical: mirrors every image top to bottom") {
                store.turn(.flipVertical)
            }
        }
        .frame(height: 26)
    }

    /// "Rotated 90° right", "Flipped horizontally", "Rotated 90° right, flipped"…
    private var summary: String {
        // Every transform is a turn, followed by a horizontal flip when it mirrors.
        let t = store.transform
        let flipped = t.transpose ? t.flipX == t.flipY : t.flipX != t.flipY
        let turn = flipped ? t.then(.flipHorizontal) : t
        let degrees = turn.transpose ? (turn.flipX ? 90 : 270) : (turn.flipX ? 180 : 0)
        switch (degrees, flipped) {
        case (0, true): return "Flipped horizontally"
        case (180, true): return "Flipped vertically"
        case (90, false): return "Rotated 90° right"
        case (270, false): return "Rotated 90° left"
        case (180, false): return "Rotated 180°"
        case (90, true): return "Rotated 90° right, flipped"
        default: return "Rotated 90° left, flipped"
        }
    }

    private func button(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .regular))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(IconButtonStyle())
        .help(help)
    }
}

/// The selected image's name and position in the list, and how the crop lands on it.
private struct CropInfo: View {
    @EnvironmentObject private var store: CropStore
    let file: CropFile

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(file.name)
                    .font(Theme.body)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(details)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let index = store.files.firstIndex(where: { $0.id == file.id }) {
                    Text("\(index + 1) of \(store.files.count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            HStack(spacing: 5) {
                if let (symbol, color) = statusSymbol {
                    Image(systemName: symbol).foregroundStyle(color)
                }
                Text(status)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
            .font(.system(size: 11.5))
        }
        .frame(height: 40)
    }

    private var details: String {
        let size = ByteCountFormatter.string(fromByteCount: file.fileSize, countStyle: .file)
        let shown = store.shownSize(file)
        return "\(file.formatLabel) · \(Int(shown.width)) × \(Int(shown.height)) · \(size)"
    }

    private var fit: (rect: CGRect, clipped: Bool)?? { store.spec.map { $0.rect(for: store.shownSize(file)) } }

    private var status: String {
        switch file.outcome {
        case .cropped(let rect, let lossless, let clipped):
            var text = "Saved \(Int(rect.width)) × \(Int(rect.height))"
            if lossless { text += ", losslessly" }
            if clipped { text += ", trimmed to fit this image" }
            return text + "."
        case .outside: return "Not saved: the crop area is outside this image."
        case .failed: return "Couldn't save this image."
        case nil: break
        }
        switch fit {
        case .none:
            if !store.transform.isIdentity { return "No crop: each image will be saved whole, turned as shown. Drag to draw an area to keep." }
            return "Drag on the image to draw the area to keep. ← and → step through the images."
        case .some(.none): return "The crop area is outside this image, so it will be skipped."
        case .some(.some(let fit)):
            let r = fit.rect
            let size = "\(Int(r.width)) × \(Int(r.height)) at \(Int(r.minX)), \(Int(r.minY))"
            return fit.clipped ? "The crop area doesn't fit this image; it will be trimmed to \(size)." : "Crop \(size)."
        }
    }

    private var statusSymbol: (String, Color)? {
        switch file.outcome {
        case .cropped(_, _, let clipped): return ("checkmark.circle.fill", clipped ? CropStatus.warning : CropStatus.done)
        case .outside, .failed: return ("exclamationmark.circle.fill", Theme.danger)
        case nil: break
        }
        switch fit {
        case .some(.none): return ("minus.circle.fill", Theme.danger)
        case .some(.some(let fit)) where fit.clipped: return ("exclamationmark.circle.fill", CropStatus.warning)
        default: return nil
        }
    }
}

// MARK: - Options

struct CropOptionsPanel: View {
    @EnvironmentObject private var store: CropStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    cropArea
                    OptionDivider()
                    otherSizes
                    OptionDivider()
                    OptionToggle(title: "Lossless JPEG", isOn: $store.losslessJPEG,
                                 on: "JPEGs are cropped, rotated and flipped without re-encoding, so no quality is lost. To allow this, the crop's edges may move by up to 15 pixels.",
                                 off: "JPEGs are cropped exactly and re-encoded at high quality.")
                    OptionDivider()
                    OptionToggle(title: "Keep Metadata", isOn: $store.keepMetadata,
                                 on: "Camera details, dates, location and other metadata are kept.",
                                 off: "Camera details, dates, location and other metadata are removed. The colour profile, orientation and resolution are always kept.")
                    OptionDivider()
                    SaveToOption(id: "cropSaveTo", location: $store.location,
                                 caption: "Saved as “name (cropped)”, or “(rotated)” or “(flipped)” when there's no crop. Originals are never changed.")
                    OptionDivider()
                    OptionToggle(title: "Trash Originals", isOn: $store.trashOriginals,
                                 on: "After an image is cropped successfully, the original is moved to the Trash.",
                                 off: "Originals are left where they are.")
                    OptionDivider()
                    OptionToggle(title: "Show Files in Finder", isOn: $store.showInFinder,
                                 on: "The cropped images are selected in Finder when cropping finishes.",
                                 off: "Finder isn't opened after cropping.")
                }
                .padding(.horizontal, 16)
                .padding(.top, 15)
            }
            .scrollIndicators(.never)

            OptionsActionButton(title: store.spec == nil && !store.transform.isIdentity ? "Save" : "Crop",
                                busyTitle: store.spec == nil ? "Saving…" : "Cropping…", busy: store.isCropping,
                                progress: store.progress, enabled: store.canCrop) { store.crop() }
        }
    }

    private var cropArea: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading("Crop Area")
                Spacer()
                OptionPill(title: "Reset", selected: false) { store.resetCrop() }
                    .disabled(store.cropRect == nil)
                    .opacity(store.cropRect == nil ? 0.5 : 1)
            }
            .frame(height: 24)
            .padding(.bottom, 12)

            HStack(spacing: 5) {
                ForEach(CropAspect.presets, id: \.self) { aspect in
                    OptionPill(title: aspect.title, selected: store.aspect == aspect) { store.aspect = aspect }
                }
                Spacer(minLength: 0)
                Button { store.aspectFlipped.toggle() } label: {
                    Image(systemName: store.aspectFlipped ? "rectangle.portrait" : "rectangle")
                        .font(.system(size: 13, weight: .regular))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(IconButtonStyle())
                .disabled(!canFlip)
                .opacity(canFlip ? 1 : 0.4)
                .help(store.aspectFlipped ? "Landscape" : "Portrait")
            }
            .padding(.bottom, 14)

            Grid(horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    PixelField(label: "X", value: rect.map { Int($0.minX) }) { store.setCropField(x: $0) }
                    PixelField(label: "Y", value: rect.map { Int($0.minY) }) { store.setCropField(y: $0) }
                }
                GridRow {
                    PixelField(label: "W", value: rect.map { Int($0.width) }) { store.setCropField(width: $0) }
                    PixelField(label: "H", value: rect.map { Int($0.height) }) { store.setCropField(height: $0) }
                }
            }
            OptionCaption(caption)
        }
    }

    private var otherSizes: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionHeading("Images of Other Sizes").frame(height: 16).padding(.bottom, 16)
            PopupField(
                id: "cropMode",
                items: [DropdownItem(id: "pixels", title: "Same size in pixels"),
                        DropdownItem(id: "proportional", title: "Same proportion of the image")],
                selectedID: store.mode == .pixels ? "pixels" : "proportional"
            ) { store.mode = $0 == "pixels" ? .pixels : .proportional }
            if store.mode == .pixels {
                HStack(alignment: .top, spacing: 14) {
                    AnchorPicker(anchor: $store.anchor)
                    OptionCaption("The crop keeps its size and its distance from the \(anchorName) of each image. Images it doesn't fit are trimmed.")
                        .padding(.top, -10)
                }
                .padding(.top, 14)
            } else {
                OptionCaption("The crop covers the same part of each image, so its size in pixels follows the image's size.")
            }
        }
    }

    private var rect: CGRect? { store.cropRect }

    private var canFlip: Bool {
        switch store.aspect {
        case .free: false
        case .fixed(let w, let h): w != h
        case .original: true
        }
    }

    private var caption: String {
        guard let rect = store.cropRect, store.spec != nil else {
            return "Draw the area to keep on an image, or pick a ratio. The same area is cropped from every image in the list."
        }
        let size = store.referenceSize
        let on = store.referenceFile.map { "“\($0.name)” (\(Int(size.width)) × \(Int(size.height)))" }
            ?? "a \(Int(size.width)) × \(Int(size.height)) image"
        return "\(Int(rect.width)) × \(Int(rect.height)) pixels, measured on \(on)."
    }

    private var anchorName: String {
        switch store.anchor {
        case .topLeft: "top-left corner"
        case .top: "top edge"
        case .topRight: "top-right corner"
        case .left: "left edge"
        case .center: "centre"
        case .right: "right edge"
        case .bottomLeft: "bottom-left corner"
        case .bottom: "bottom edge"
        case .bottomRight: "bottom-right corner"
        }
    }
}

/// "X [ 120  ⇕ ]": a whole-pixel field with stepper arrows; empty and disabled without a value.
/// A whole-number field with a label, unit and step arrows. Shared with Resize Images.
struct PixelField: View {
    let label: String
    let value: Int?
    var unit = "px"
    let onChange: (Int) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            if !label.isEmpty {
                Text(label)
                    .font(.system(size: 14))
                    .foregroundStyle(value == nil ? Theme.mutedText : Theme.text)
                    .frame(width: 18, alignment: .leading)
            }
            HStack(spacing: 4) {
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .font(Theme.body.monospacedDigit())
                    .foregroundStyle(Theme.text)
                    .focused($focused)
                    .onSubmit(commit)
                Text(unit).font(.system(size: 11)).foregroundStyle(Theme.mutedText)
                VStack(spacing: 3) {
                    stepButton("arrowtriangle.up.fill", +1)
                    stepButton("arrowtriangle.down.fill", -1)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 6)
            .frame(height: 32)
            .background(FieldBackground(focused: focused))
        }
        .disabled(value == nil)
        .onAppear(perform: refresh)
        .onChange(of: value) { refresh() }
        .onChange(of: focused) { if !focused { commit() } }
    }

    private func stepButton(_ symbol: String, _ direction: Int) -> some View {
        Button {
            if let value { onChange(value + direction) }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 5.5))
                .foregroundStyle(Theme.mutedText)
                .frame(width: 12, height: 9)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func refresh() { text = value.map(String.init) ?? "" }

    private func commit() {
        guard let value else { return refresh() }
        let digits = text.filter(\.isNumber)
        if let typed = Int(digits), typed != value { onChange(typed) } else { refresh() }
    }
}

/// Nine dots, one per corner, edge and the centre: which part of each image a pixel crop stays attached to.
private struct AnchorPicker: View {
    @Binding var anchor: CropSpec.Anchor

    var body: some View {
        Grid(horizontalSpacing: 3, verticalSpacing: 3) {
            ForEach(0..<3) { row in
                GridRow {
                    ForEach(0..<3) { column in
                        let cell = CropSpec.Anchor.allCases[row * 3 + column]
                        Button { anchor = cell } label: {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(cell == anchor ? Theme.text.opacity(0.85) : Theme.field)
                                .overlay(RoundedRectangle(cornerRadius: 3)
                                    .strokeBorder(cell == anchor ? .clear : Theme.fieldBorder, lineWidth: 0.75))
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.field.opacity(0.5)))
        .help("Anchor")
    }
}

/// A photo with crop marks: a neutral photo card with a graphite crop badge.
struct CropToolIcon: View {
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
                    Image(systemName: "crop")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                )
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .offset(x: 12, y: 13)
        }
        .frame(width: 48, height: 48)
    }
}
