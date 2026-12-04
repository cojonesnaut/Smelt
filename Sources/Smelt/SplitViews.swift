import SwiftUI
import PDFKit

@MainActor
final class SplitStore: ObservableObject {
    @Published var files: [PDFListFile] = [] {
        // A row's range was edited: earlier results no longer describe what the tool would write.
        didSet {
            if files.map(\.id) == oldValue.map(\.id), files.map(\.pageRange) != oldValue.map(\.pageRange) { clearOutcomes() }
        }
    }
    @Published var mode: SplitMode = .extract { didSet { clearOutcomes() } }
    /// The range for every PDF whose own range is empty.
    @Published var sharedRange = "" { didSet { clearOutcomes() } }
    @Published var everyN = 2 { didSet { clearOutcomes() } }
    @Published var location: OutputLocation = .sameFolder
    @Published var showInFinder = true
    @Published var isSplitting = false
    @Published var progress: Double = 0
    @Published var errorMessage: String?

    /// The range a PDF uses: its own, or the shared one.
    func range(for file: PDFListFile) -> String {
        let own = file.pageRange.trimmingCharacters(in: .whitespaces)
        return own.isEmpty ? sharedRange : own
    }

    /// The PDFs `file` will be split into; nil when its range is empty or invalid.
    func parts(for file: PDFListFile) -> [SplitPart]? {
        SplitPlanner.parts(mode: mode, range: range(for: file), everyN: everyN, pageCount: file.pageCount)
    }

    var fileCount: Int { files.reduce(0) { $0 + (parts(for: $1)?.count ?? 0) } }

    var canSplit: Bool { !files.isEmpty && !isSplitting && files.allSatisfy { parts(for: $0) != nil } }

    func add(urls: [URL]) {
        let (added, problem) = PDFListLoader.load(urls, existing: files, purpose: "split it")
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

    func split() {
        guard canSplit else { return }
        var folder: URL?
        if location == .chooseFolder {
            guard let chosen = PDFListLoader.chooseOutputFolder(
                prompt: mode == .extract ? "Extract Here" : "Split Here",
                message: "Choose where to save the new PDFs.", near: files.first?.url) else { return }
            folder = chosen
        }
        let sources = files.map { (url: $0.url, parts: parts(for: $0) ?? []) }
        let destinations = PDFSplitJob.plan(sources, into: folder)
        let items = zip(files, zip(sources, destinations)).map { file, planned in
            PDFSplitJob.Item(document: file.document, outputs: zip(planned.0.parts, planned.1).map {
                PDFSplitJob.Output(pages: $0.pages, destination: $1)
            })
        }
        let ids = files.map(\.id)
        let job = PDFSplitJob(items: items)
        let reveal = showInFinder
        isSplitting = true
        progress = 0
        for i in files.indices { files[i].outcome = nil }
        Task {
            let outcomes = await job.run { value in
                Task { @MainActor in self.progress = value }
            }
            isSplitting = false
            var written: [URL] = [], failed: [String] = []
            for (i, outcome) in outcomes.enumerated() {
                if let index = files.firstIndex(where: { $0.id == ids[i] }) { files[index].outcome = outcome }
                let saved = job.items[i].outputs.map(\.destination)
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                written += saved
                if case .failed = outcome { failed.append(sources[i].url.lastPathComponent) }
            }
            if reveal, !written.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(written) }
            if !failed.isEmpty { errorMessage = "Couldn't save every part of: " + failed.joined(separator: ", ") }
        }
    }
}

// MARK: - Left panel

struct SplitPanel: View {
    @EnvironmentObject private var store: SplitStore

    var body: some View {
        PDFListPanel(
            title: AppTool.splitPDF.title,
            files: $store.files,
            summary: summary,
            rangeHeading: store.mode.usesRange ? (store.mode == .extract ? "Pages" : "Ranges") : nil,
            rangePlaceholder: store.sharedRange.isEmpty
                ? (store.mode == .extract ? "e.g. 1-3, 5, 8-" : "e.g. 1-3, 4-6, 7-") : store.sharedRange,
            rangeHelp: store.mode == .extract
                ? "Pages to extract, in order. Examples: 1-3, 5, 8-  ·  Leave empty to use the range in the options."
                : "Each comma-separated range becomes its own PDF. Example: 1-3, 4-6, 7-  ·  Leave empty to use the range in the options.",
            // An empty range isn't a mistake yet, so only typed ranges that don't fit are outlined.
            rangeInvalid: { file in
                store.mode.usesRange && store.parts(for: file) == nil
                    && !store.range(for: file).trimmingCharacters(in: .whitespaces).isEmpty
            },
            trailing: trailing,
            onAdd: { store.presentOpenPanel() },
            onDropURLs: { store.add(urls: $0) },
            onClear: { store.clear() }
        ) {
            SplitToolIcon()
        }
    }

    /// "3 PDFs · 14 files"; after splitting, how many were saved.
    private var summary: String {
        let saved = store.files.reduce(0) { total, file in
            switch file.outcome {
            case .written(let n), .failed(let n): total + n
            case nil: total
            }
        }
        if store.files.contains(where: { $0.outcome != nil }) {
            return "\(pdfCount(store.files.count)) · \(saved) file\(saved == 1 ? "" : "s") saved"
        }
        let count = store.fileCount
        return "\(pdfCount(store.files.count)) · \(count) file\(count == 1 ? "" : "s") to write"
    }

    private func trailing(_ file: PDFListFile) -> String? {
        switch file.outcome {
        case .written(let n): return "\(n) saved"
        case .failed(let n): return "\(n) saved"
        case nil: break
        }
        guard let parts = store.parts(for: file) else {
            return store.range(for: file).trimmingCharacters(in: .whitespaces).isEmpty ? "No pages" : "Invalid"
        }
        if store.mode == .extract { return "→ \(pageCountText(parts[0].pages.count))" }
        return "→ \(parts.count) file\(parts.count == 1 ? "" : "s")"
    }
}

// MARK: - Options

struct SplitOptionsPanel: View {
    @EnvironmentObject private var store: SplitStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    splitMode
                    if store.mode.usesRange {
                        OptionDivider()
                        sharedRange
                    } else if store.mode == .everyN {
                        OptionDivider()
                        partSize
                    }
                    OptionDivider()
                    SaveToOption(id: "splitSaveTo", location: $store.location, caption: saveCaption)
                    OptionDivider()
                    OptionToggle(title: "Show Files in Finder", isOn: $store.showInFinder,
                                 on: "The new PDFs are selected in Finder when \(store.mode == .extract ? "extracting" : "splitting") finishes.",
                                 off: "Finder isn't opened after \(store.mode == .extract ? "extracting" : "splitting").")
                }
                .padding(.horizontal, 16)
                .padding(.top, 15)
            }
            .scrollIndicators(.never)

            OptionsActionButton(title: store.mode == .extract ? "Extract" : "Split",
                                busyTitle: store.mode == .extract ? "Extracting…" : "Splitting…",
                                busy: store.isSplitting, progress: store.progress,
                                enabled: store.canSplit) { store.split() }
        }
    }

    private var splitMode: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionHeading("Split").frame(height: 16).padding(.bottom, 16)
            PopupField(
                id: "splitMode",
                items: SplitMode.allCases.map { DropdownItem(id: $0.rawValue, title: $0.title) },
                selectedID: store.mode.rawValue
            ) { store.mode = SplitMode(rawValue: $0) ?? .extract }
            OptionCaption(modeCaption)
        }
    }

    private var modeCaption: String {
        switch store.mode {
        case .extract: "The pages you list are copied, in that order, into one new PDF for each file."
        case .ranges: "Each comma-separated range becomes its own PDF: “1-3, 4-6, 7-” makes three."
        case .everyN: "Each PDF is cut into parts of \(pageCountText(store.everyN)); the last part holds what's left."
        case .perPage: "Every page becomes a PDF of its own."
        }
    }

    private var sharedRange: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionHeading(store.mode == .extract ? "Pages" : "Ranges").frame(height: 16).padding(.bottom, 16)
            PlainField(placeholder: store.mode == .extract ? "e.g. 1-3, 5, 8-" : "e.g. 1-3, 4-6, 7-",
                       text: $store.sharedRange)
            OptionCaption(store.sharedRange.trimmingCharacters(in: .whitespaces).isEmpty
                ? "Type a range here for every PDF, or one in each row. Pages count from 1; “8-” runs to the last page, and “5-1” reverses."
                : "Used for every PDF without a range of its own. Pages count from 1; “8-” runs to the last page, and “5-1” reverses.")
        }
    }

    private var partSize: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading("Pages per File")
                Spacer()
                CountField(value: store.everyN, range: 1...9999) { store.everyN = $0 }
                    .frame(width: 96)
            }
            .frame(height: 32)
            OptionCaption(partSizeCaption)
        }
    }

    /// "“Report.pdf” (24 pages) becomes 5 files.", or a 12-page example before any PDF is added.
    private var partSizeCaption: String {
        let pages = store.files.first?.pageCount ?? 12
        let parts = (pages + store.everyN - 1) / store.everyN
        let subject = store.files.first.map { "“\($0.name)” (\(pageCountText(pages)))" } ?? "A 12-page PDF"
        return "\(subject) becomes \(parts) file\(parts == 1 ? "" : "s")."
    }

    private var saveCaption: String {
        let example = switch store.mode {
        case .extract, .ranges: "name (pages 1-3).pdf"
        case .everyN: "name (part 1).pdf"
        case .perPage: "name (page 1).pdf"
        }
        return "Saved as “\(example)”. Pages are copied as they are, so text, links and annotations are kept. Originals are never changed, and existing files are never overwritten."
    }
}

/// A page being cut in two: a neutral page with a graphite scissors badge.
struct SplitToolIcon: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3.5)
                .fill(Color(hex: 0xD6D7DC))
                .frame(width: 25, height: 32)
                .rotationEffect(.degrees(-8))
                .offset(x: -8, y: -3)
            RoundedRectangle(cornerRadius: 3.5)
                .fill(Color(hex: 0xFBFBFC))
                .frame(width: 25, height: 32)
                .overlay(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array([15.0, 12, 15, 9].enumerated()), id: \.offset) { _, width in
                            Capsule().fill(Color(hex: 0xB9BAC1)).frame(width: width, height: 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 7)
                    .padding(.leading, 5)
                }
                .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                .offset(x: 1, y: 0)
            Circle()
                .fill(LinearGradient(colors: [Color(hex: 0x7A7D86), Color(hex: 0x4A4C54)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: "scissors")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                )
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .offset(x: 13, y: 13)
        }
        .frame(width: 48, height: 48)
    }
}
