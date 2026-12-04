import SwiftUI
import PDFKit

@MainActor
final class PDFImagesStore: ObservableObject {
    @Published var files: [PDFListFile] = [] {
        // A row's range was edited: earlier results no longer describe what the tool would write.
        didSet {
            if files.map(\.id) == oldValue.map(\.id), files.map(\.pageRange) != oldValue.map(\.pageRange) { clearOutcomes() }
        }
    }
    @Published var format: PDFImageFormat = .png { didSet { clearOutcomes() } }
    /// JPEG quality, 0.5–1.
    @Published var jpegQuality = 0.9
    @Published var dpi: Double = 150
    /// The range for every PDF whose own range is empty; empty means all pages.
    @Published var sharedRange = "" { didSet { clearOutcomes() } }
    /// PNG only: keep what the page doesn't paint transparent.
    @Published var transparent = false
    /// Put each PDF's images in a new "name (images)" folder rather than straight next to the PDF.
    @Published var folderPerPDF = true
    @Published var location: OutputLocation = .sameFolder
    @Published var showInFinder = true
    @Published var isConverting = false
    @Published var progress: Double = 0
    @Published var errorMessage: String?

    static let dpiPresets: [Double] = [72, 150, 300]
    static let dpiRange: ClosedRange<Double> = 72...600

    /// The range a PDF uses: its own, or the shared one.
    func range(for file: PDFListFile) -> String {
        let own = file.pageRange.trimmingCharacters(in: .whitespaces)
        return own.isEmpty ? sharedRange : own
    }

    /// The pages of `file` to render, each once, in the order given; nil when its range is invalid.
    func pages(for file: PDFListFile) -> [Int]? {
        guard let pages = PageRangeParser.parse(range(for: file), pageCount: file.pageCount) else { return nil }
        var seen = Set<Int>()
        return pages.filter { seen.insert($0).inserted }
    }

    var imageCount: Int { files.reduce(0) { $0 + (pages(for: $1)?.count ?? 0) } }

    var canConvert: Bool { !files.isEmpty && !isConverting && files.allSatisfy { pages(for: $0) != nil } }

    func add(urls: [URL]) {
        let (added, problem) = PDFListLoader.load(urls, existing: files, purpose: "convert it to images")
        if !added.isEmpty { clearOutcomes() }
        files += added
        if let problem { errorMessage = problem }
    }

    func presentOpenPanel() {
        if let urls = PDFListLoader.chooseFiles() { add(urls: urls) }
    }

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

    func convert() {
        guard canConvert else { return }
        var folder: URL?
        if location == .chooseFolder {
            guard let chosen = PDFListLoader.chooseOutputFolder(
                prompt: "Convert Here", message: "Choose where to save the image folders.",
                near: files.first?.url) else { return }
            folder = chosen
        }
        let dpi = dpi.rounded()
        let sources = files.map { (url: $0.url, pages: pages(for: $0) ?? [], pageCount: $0.pageCount) }
        let plan = PDFImageJob.plan(sources, into: folder, folderPerPDF: folderPerPDF, format: format)
        var largest = 1
        let items = zip(files, zip(sources, plan)).map { file, planned in
            let (source, output) = planned
            for index in source.pages {
                if let page = file.document.page(at: index) {
                    let size = PDFImageJob.pixelSize(of: page, dpi: dpi)
                    largest = max(largest, min(size.width * size.height, PDFImageJob.maxPixels))
                }
            }
            return PDFImageJob.Item(source: file.url, password: file.password, pages: source.pages,
                                    destinations: output.destinations, folder: output.folder)
        }
        let ids = files.map(\.id)
        let job = PDFImageJob(items: items, format: format, dpi: dpi, jpegQuality: Int((jpegQuality * 100).rounded()),
                              transparent: transparent, largestPixels: largest)
        let reveal = showInFinder
        isConverting = true
        progress = 0
        for i in files.indices { files[i].outcome = nil }
        Task {
            let outcomes = await job.run { value in
                Task { @MainActor in self.progress = value }
            }
            isConverting = false
            var written: [URL] = [], failed: [String] = []
            for (i, outcome) in outcomes.enumerated() {
                if let index = files.firstIndex(where: { $0.id == ids[i] }) { files[index].outcome = outcome }
                let item = items[i]
                if case .failed(let count) = outcome {
                    failed.append(item.source.lastPathComponent)
                    // Don't leave an empty folder behind.
                    if count == 0, let folder = item.folder { try? FileManager.default.removeItem(at: folder) }
                }
                if let folder = item.folder {
                    if FileManager.default.fileExists(atPath: folder.path) { written.append(folder) }
                } else {
                    written += item.destinations.filter { FileManager.default.fileExists(atPath: $0.path) }
                }
            }
            if reveal, !written.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(written) }
            if !failed.isEmpty {
                errorMessage = "Couldn't save every page of: " + failed.joined(separator: ", ")
                    + ". Very large pages may be too big to render at this resolution."
            }
        }
    }
}

// MARK: - Left panel

struct PDFImagesPanel: View {
    @EnvironmentObject private var store: PDFImagesStore

    var body: some View {
        PDFListPanel(
            title: AppTool.pdfToImages.title,
            files: $store.files,
            summary: summary,
            rangeHeading: "Pages",
            rangePlaceholder: store.sharedRange.isEmpty ? "All pages" : store.sharedRange,
            rangeHelp: "Pages to convert. Examples: 1-3, 5, 8-  ·  Leave empty to use the range in the options, or all pages.",
            rangeInvalid: { store.pages(for: $0) == nil },
            trailing: trailing,
            onAdd: { store.presentOpenPanel() },
            onDropURLs: { store.add(urls: $0) },
            onClear: { store.clear() }
        ) {
            PDFImagesToolIcon()
        }
    }

    /// "3 PDFs · 72 images"; after converting, how many were saved.
    private var summary: String {
        if store.files.contains(where: { $0.outcome != nil }) {
            let saved = store.files.reduce(0) { total, file in
                switch file.outcome {
                case .written(let n), .failed(let n): total + n
                case nil: total
                }
            }
            return "\(pdfCount(store.files.count)) · \(saved) image\(saved == 1 ? "" : "s") saved"
        }
        let count = store.imageCount
        return "\(pdfCount(store.files.count)) · \(count) image\(count == 1 ? "" : "s") to save"
    }

    private func trailing(_ file: PDFListFile) -> String? {
        switch file.outcome {
        case .written(let n), .failed(let n): return "\(n) saved"
        case nil: break
        }
        guard let pages = store.pages(for: file) else { return "Invalid" }
        return "→ \(pages.count) image\(pages.count == 1 ? "" : "s")"
    }
}

// MARK: - Options

struct PDFImagesOptionsPanel: View {
    @EnvironmentObject private var store: PDFImagesStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    format
                    if store.format == .jpeg {
                        OptionDivider()
                        quality
                    }
                    OptionDivider()
                    resolution
                    OptionDivider()
                    pages
                    if store.format == .png {
                        OptionDivider()
                        OptionToggle(title: "Transparent Background", isOn: $store.transparent,
                                     on: "Areas the PDF doesn't paint stay transparent. Most PDFs paint nothing behind their text.",
                                     off: "Pages are rendered on white, as a PDF viewer shows them.")
                    }
                    OptionDivider()
                    saveTo
                    OptionDivider()
                    OptionToggle(title: "Show Files in Finder", isOn: $store.showInFinder,
                                 on: store.folderPerPDF
                                     ? "The new folders are selected in Finder when converting finishes."
                                     : "The new images are selected in Finder when converting finishes.",
                                 off: "Finder isn't opened after converting.")
                }
                .padding(.horizontal, 16)
                .padding(.top, 15)
            }
            .scrollIndicators(.never)

            OptionsActionButton(title: "Convert", busyTitle: "Converting…", busy: store.isConverting,
                                progress: store.progress, enabled: store.canConvert) { store.convert() }
        }
    }

    /// Where the images go: the location, and whether each PDF gets a folder of its own there. One caption
    /// describes both together, so they read as one choice.
    private var saveTo: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionHeading("Save To").frame(height: 16).padding(.bottom, 16)
            PopupField(
                id: "pdfImagesSaveTo",
                items: OutputLocation.allCases.map { DropdownItem(id: $0.rawValue, title: $0.title) },
                selectedID: store.location.rawValue
            ) { store.location = OutputLocation(rawValue: $0) ?? .sameFolder }
            HStack {
                Text("In a folder for each PDF")
                    .font(Theme.body)
                    .foregroundStyle(Theme.text)
                Spacer()
                Toggle("In a folder for each PDF", isOn: $store.folderPerPDF)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Theme.outline)
                    .labelsHidden()
            }
            .frame(height: 16)
            .padding(.top, 14)
            OptionCaption(saveToCaption)
        }
    }

    private var saveToCaption: String {
        let ext = store.format.fileExtension
        let names = "“name p01.\(ext)”, “name p02.\(ext)”…"
        let place: String
        switch (store.location, store.folderPerPDF) {
        case (.sameFolder, true): place = "Each PDF's images go into a new folder next to it, “name (images)”, as \(names)"
        case (.sameFolder, false): place = "Images are saved next to each PDF, as \(names)"
        case (.chooseFolder, true): place = "Each PDF's images go into a new folder, “name (images)”, inside the folder you choose, as \(names)"
        case (.chooseFolder, false): place = "Images are saved straight into the folder you choose, as \(names)"
        }
        return place + " Originals are never changed, and existing files are never overwritten."
    }

    private var format: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading("Format")
                Spacer()
                HStack(spacing: 5) {
                    ForEach(PDFImageFormat.allCases, id: \.self) { format in
                        OptionPill(title: format.title, selected: store.format == format) { store.format = format }
                    }
                }
            }
            .frame(height: 24)
            OptionCaption(store.format == .png
                ? "Lossless: sharp text and line art, larger files."
                : "Much smaller files, best for scans and photos. Encoded with the app's own jpegli encoder.")
        }
    }

    private var quality: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading("JPEG Quality")
                Spacer()
                Text("\(Int((store.jpegQuality * 100).rounded()))%")
                    .font(Theme.body.monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(height: 16)
            .padding(.bottom, 14)
            Slider(value: $store.jpegQuality, in: 0.5...1, step: 0.05)
                .tint(Theme.outline)
                .controlSize(.small)
            OptionCaption("Higher quality keeps more detail but makes larger files.")
        }
    }

    private var resolution: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading("Resolution")
                Spacer()
                Text("\(Int(store.dpi.rounded())) DPI")
                    .font(Theme.body.monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(height: 16)
            .padding(.bottom, 12)
            HStack(spacing: 12) {
                Slider(value: $store.dpi, in: PDFImagesStore.dpiRange, step: 1)
                    .tint(Theme.outline)
                    .controlSize(.small)
                HStack(spacing: 5) {
                    ForEach(PDFImagesStore.dpiPresets, id: \.self) { preset in
                        OptionPill(title: "\(Int(preset))", selected: store.dpi.rounded() == preset) { store.dpi = preset }
                    }
                }
            }
            OptionCaption(resolutionCaption)
        }
    }

    /// The size the first page will come out at, or a Letter page's before any PDF is added.
    private var resolutionCaption: String {
        let dpi = store.dpi.rounded()
        let use = dpi <= 96 ? "72 DPI shows pages at their actual size on screen." : dpi >= 250 ? "300 DPI suits printing." : "150 DPI suits screens and sharing."
        if let file = store.files.first, let index = store.pages(for: file)?.first, let page = file.document.page(at: index) {
            let size = PDFImageJob.pixelSize(of: page, dpi: dpi)
            return "Page \(index + 1) of “\(file.name)” becomes \(size.width) × \(size.height) pixels. \(use)"
        }
        let letter = (Int((8.5 * dpi).rounded()), Int((11 * dpi).rounded()))
        return "A Letter page becomes \(letter.0) × \(letter.1) pixels. \(use)"
    }

    private var pages: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionHeading("Pages").frame(height: 16).padding(.bottom, 16)
            // Rows flag ranges that don't fit their PDF; here only text that isn't a range at all.
            PlainField(placeholder: "All pages", text: $store.sharedRange,
                       invalid: PageRangeParser.parse(store.sharedRange, pageCount: 1_000_000) == nil)
            OptionCaption(store.sharedRange.trimmingCharacters(in: .whitespaces).isEmpty
                ? "Every page is converted, unless a PDF has a range of its own in its row."
                : "Used for every PDF without a range of its own. Pages count from 1; “8-” runs to the last page.")
        }
    }
}

/// A page turning into a picture: a neutral page with a graphite photo badge.
struct PDFImagesToolIcon: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3.5)
                .fill(Color(hex: 0xFBFBFC))
                .frame(width: 27, height: 34)
                .overlay(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color(hex: 0xC9CAD0))
                            .frame(width: 17, height: 10)
                        ForEach(Array([16.0, 11].enumerated()), id: \.offset) { _, width in
                            Capsule().fill(Color(hex: 0xB9BAC1)).frame(width: width, height: 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                    .padding(.leading, 5)
                }
                .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                .offset(x: -2, y: -1)
            Circle()
                .fill(LinearGradient(colors: [Color(hex: 0x7A7D86), Color(hex: 0x4A4C54)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: "photo")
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
