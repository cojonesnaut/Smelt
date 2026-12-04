import SwiftUI
import PDFKit
import UniformTypeIdentifiers

struct CompressFile: Identifiable {
    let id = UUID()
    let url: URL
    let pageCount: Int
    let fileSize: Int64
    let thumbnail: NSImage?
    /// Set after compressing.
    var outcome: PDFCompressionJob.Outcome?

    var name: String { url.lastPathComponent }
}

@MainActor
final class CompressStore: ObservableObject {
    @Published var files: [CompressFile] = []
    /// Index into `CompressionDPI.stops`.
    @Published var dpiIndex = 3
    @Published var adaptive = true
    @Published var mrc = false
    @Published var location: OutputLocation = .sameFolder
    @Published var showInFinder = true
    @Published var isCompressing = false
    @Published var progress: Double = 0
    @Published var errorMessage: String?

    var dpi: Double { CompressionDPI.stops[dpiIndex] }
    var canCompress: Bool { !files.isEmpty && !isCompressing }

    func add(urls: [URL]) {
        var skipped: [String] = [], locked: [String] = []
        func addFile(_ url: URL) {
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true,
                  let doc = PDFDocument(url: url) else { skipped.append(url.lastPathComponent); return }
            guard !doc.isLocked else { locked.append(url.lastPathComponent); return }
            guard !files.contains(where: { $0.url == url }) else { return }
            files.append(CompressFile(
                url: url, pageCount: doc.pageCount, fileSize: PDFCompressionJob.fileSize(url),
                thumbnail: doc.page(at: 0)?.thumbnail(of: CGSize(width: 96, height: 128), for: .cropBox)))
        }
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let items = (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                items.filter { $0.pathExtension.lowercased() == "pdf" }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    .forEach(addFile)
            } else {
                addFile(url)
            }
        }
        var problems: [String] = []
        if !skipped.isEmpty { problems.append("Only PDFs can be compressed. Skipped: " + skipped.joined(separator: ", ")) }
        if !locked.isEmpty { problems.append("Password-protected PDFs can't be compressed: " + locked.joined(separator: ", ")) }
        if !problems.isEmpty { errorMessage = problems.joined(separator: "\n") }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.pdf]
        panel.prompt = "Add"
        panel.message = "Choose PDFs, or folders that contain them."
        if panel.runModal() == .OK { add(urls: panel.urls) }
    }

    func remove(_ file: CompressFile) { files.removeAll { $0.id == file.id } }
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
            panel.message = "Choose where to save the compressed PDFs."
            panel.directoryURL = files.first?.url.deletingLastPathComponent()
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            folder = chosen
        }
        let ids = files.map(\.id)
        let job = PDFCompressionJob(items: PDFCompressionJob.plan(files.map(\.url), into: folder),
                                    dpi: adaptive ? nil : dpi, mrc: mrc)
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

struct CompressPanel: View {
    @EnvironmentObject private var store: CompressStore
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(title: AppTool.compress.title, canClear: !store.files.isEmpty,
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
                fileList.padding(8)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(from: providers) { store.add(urls: $0) }
            return true
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            CompressToolIcon()
                .scaleEffect(2.2)
                .frame(width: 110, height: 104)
            Text("Drag and drop PDFs here.")
                .font(Theme.body)
                .foregroundStyle(Theme.secondaryText)
                .padding(.top, 14)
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

    private var fileList: some View {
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
                        CompressRow(file: file) { withAnimation(.easeOut(duration: 0.15)) { store.remove(file) } }
                    }
                }
                .padding(.bottom, 4)
            }
        }
    }

    /// "3 PDFs" before compressing, "3 PDFs · saved 12.4 MB" after.
    private var summary: String {
        let count = store.files.count
        var text = "\(count) PDF\(count == 1 ? "" : "s")"
        let saved = store.files.reduce(Int64(0)) { total, file in
            if case .compressed(let before, let after) = file.outcome { return total + before - after }
            return total
        }
        if saved > 0 { text += " · saved " + ByteCountFormatter.string(fromByteCount: saved, countStyle: .file) }
        return text
    }
}

private struct CompressRow: View {
    let file: CompressFile
    let onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let thumbnail = file.thumbnail {
                    Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "doc").foregroundStyle(Theme.mutedText)
                }
            }
            .frame(width: 32, height: 42)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Theme.fieldBorder, lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 3) {
                Text(file.name)
                    .font(Theme.body)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(details)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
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
        let pages = "\(file.pageCount) page\(file.pageCount == 1 ? "" : "s")"
        switch file.outcome {
        case .compressed(_, let after):
            return "\(pages) · \(size) → \(ByteCountFormatter.string(fromByteCount: after, countStyle: .file))"
        case .alreadyCompact: return "\(pages) · \(size) · already compact, not saved"
        case .failed: return "\(pages) · \(size) · couldn't compress"
        case nil: return "\(pages) · \(size)"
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

struct CompressOptionsPanel: View {
    @EnvironmentObject private var store: CompressStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    compression
                    OptionDivider()
                    OptionToggle(title: "Mixed Raster Content (MRC)", isOn: $store.mrc,
                                 on: "Scanned text pages are split into a sharp black-and-white text layer and a low-resolution background. Saves a lot on scans, but can smudge faint text, and those pages lose any searchable text. Screenshots and photos are left as they are.",
                                 off: "Scanned pages are compressed like any other image.")
                    OptionDivider()
                    SaveToOption(id: "compressSaveTo", location: $store.location,
                                 caption: "Saved as “name (compressed).pdf”. Originals are never changed, and a PDF that wouldn't get smaller isn't saved.")
                    OptionDivider()
                    OptionToggle(title: "Show Files in Finder", isOn: $store.showInFinder,
                                 on: "The compressed PDFs are selected in Finder when compressing finishes.",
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
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading("Compression")
                Spacer()
                Text(store.adaptive ? "Per PDF" : "\(Int(store.dpi)) DPI")
                    .font(Theme.body.monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(height: 16)
            .padding(.bottom, 12)

            HStack(spacing: 12) {
                DPISlider(index: $store.dpiIndex, count: CompressionDPI.stops.count)
                    .disabled(store.adaptive)
                    .opacity(store.adaptive ? 0.45 : 1)
                OptionPill(title: "Adaptive", selected: store.adaptive) { store.adaptive.toggle() }
            }
            OptionCaption(store.adaptive
                ? "Picks a DPI for each PDF from its image density, about half of it, between 120 and 200 DPI, and downscales images above that."
                : "Images above \(Int(store.dpi)) DPI are downscaled. 150 DPI suits screens; 300 DPI suits printing.")
        }
    }
}

/// Slider snapping to the DPI stops, with a tick under each.
private struct DPISlider: View {
    @Binding var index: Int
    let count: Int

    var body: some View {
        VStack(spacing: 3) {
            Slider(value: Binding(get: { Double(index) }, set: { index = Int($0.rounded()) }),
                   in: 0...Double(count - 1), step: 1)
                .tint(Theme.outline)
                .controlSize(.small)
            GeometryReader { proxy in
                // The small slider's knob centre travels 8 pt in from each end.
                let inset: CGFloat = 8
                let span = proxy.size.width - inset * 2
                ForEach(0..<count, id: \.self) { i in
                    Circle()
                        .fill(Theme.mutedText.opacity(0.6))
                        .frame(width: 3, height: 3)
                        .position(x: inset + span * CGFloat(i) / CGFloat(count - 1), y: 1.5)
                }
            }
            .frame(height: 3)
        }
    }
}
