import SwiftUI
import PDFKit
import UniformTypeIdentifiers

// The PDF list shared by the tools that turn each PDF into new files (Split PDF, PDF to Images):
// loading and unlocking PDFs, and the left panel with one row per PDF and its page range.

struct PDFListFile: Identifiable {
    let id = UUID()
    let url: URL
    let document: PDFDocument
    /// The password that unlocked it, for PDFs that needed one.
    let password: String?
    let fileSize: Int64
    let thumbnail: NSImage?
    /// This PDF's own page range; empty uses the tool's shared one.
    var pageRange = ""
    var outcome: PDFOutputOutcome?

    var name: String { url.lastPathComponent }
    var pageCount: Int { document.pageCount }

    init(url: URL, document: PDFDocument, password: String?) {
        self.url = url
        self.document = document
        self.password = password
        fileSize = PDFCompressionJob.fileSize(url)
        thumbnail = document.page(at: 0)?.thumbnail(of: CGSize(width: 96, height: 128), for: .cropBox)
    }
}

@MainActor
enum PDFListLoader {
    /// PDFs from `urls` (folders are searched one level deep, sorted by name), skipping any already in
    /// `existing`. Locked PDFs ask for their password; `purpose` finishes "Enter the password to …".
    /// Also returns an error message naming what couldn't be added.
    static func load(_ urls: [URL], existing: [PDFListFile], purpose: String) -> ([PDFListFile], String?) {
        var added: [PDFListFile] = [], skipped: [String] = [], locked: [String] = []
        func addFile(_ url: URL) {
            guard !existing.contains(where: { $0.url == url }), !added.contains(where: { $0.url == url }) else { return }
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true,
                  let doc = PDFDocument(url: url), doc.pageCount > 0 || doc.isLocked else {
                skipped.append(url.lastPathComponent)
                return
            }
            var password: String?
            if doc.isLocked {
                guard let unlocked = unlockPDF(doc, name: url.lastPathComponent, purpose: purpose) else {
                    locked.append(url.lastPathComponent)
                    return
                }
                password = unlocked
            }
            guard doc.pageCount > 0 else { skipped.append(url.lastPathComponent); return }
            added.append(PDFListFile(url: url, document: doc, password: password))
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
        if !skipped.isEmpty { problems.append("Only PDFs can be added. Skipped: " + skipped.joined(separator: ", ")) }
        if !locked.isEmpty { problems.append("Skipped without a password: " + locked.joined(separator: ", ")) }
        return (added, problems.isEmpty ? nil : problems.joined(separator: "\n"))
    }

    /// The Add Files panel: PDFs, or folders that contain them.
    static func chooseFiles() -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.pdf]
        panel.prompt = "Add"
        panel.message = "Choose PDFs, or folders that contain them."
        return panel.runModal() == .OK ? panel.urls : nil
    }

    /// The folder panel for "Choose a folder…"; nil when cancelled.
    static func chooseOutputFolder(prompt: String, message: String, near file: URL?) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = prompt
        panel.message = message
        panel.directoryURL = file?.deletingLastPathComponent()
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// "1 PDF", "3 PDFs".
func pdfCount(_ n: Int) -> String { "\(n) PDF\(n == 1 ? "" : "s")" }

// MARK: - Left panel

/// Header, drop zone and the list of PDFs, each with an optional page range field and a count on the right.
struct PDFListPanel<Icon: View>: View {
    let title: String
    @Binding var files: [PDFListFile]
    /// Shown above the list: "3 PDFs · 14 files".
    let summary: String
    /// Heading over the page range fields; nil hides them.
    let rangeHeading: String?
    /// Placeholder of an empty range field (usually the shared range).
    let rangePlaceholder: String
    let rangeHelp: String
    /// Whether a row's range is unusable, to outline it in red.
    let rangeInvalid: (PDFListFile) -> Bool
    /// The count on the right of a row: "→ 3 files", "12 images saved".
    let trailing: (PDFListFile) -> String?
    let onAdd: () -> Void
    let onDropURLs: ([URL]) -> Void
    let onClear: () -> Void
    @ViewBuilder let icon: () -> Icon
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(title: title, canClear: !files.isEmpty, onAdd: onAdd, onClear: onClear)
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
            if files.isEmpty {
                emptyState
            } else {
                fileList.padding(8)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(from: providers) { onDropURLs($0) }
            return true
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            icon()
                .scaleEffect(2.2)
                .frame(width: 110, height: 104)
            Text("Drag and drop PDFs here.")
                .font(Theme.body)
                .foregroundStyle(Theme.secondaryText)
                .padding(.top, 14)
            Button(action: onAdd) {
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
            HStack(spacing: 12) {
                Text(summary)
                Spacer()
                if let rangeHeading {
                    Text(rangeHeading).frame(width: PDFListRow.rangeWidth, alignment: .leading)
                }
                Color.clear.frame(width: PDFListRow.trailingWidth + 12 + 22, height: 1)
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach($files) { $file in
                        PDFListRow(file: $file, showsRange: rangeHeading != nil, rangePlaceholder: rangePlaceholder,
                                   rangeHelp: rangeHelp, rangeInvalid: rangeInvalid(file), trailing: trailing(file)) {
                            let id = file.id
                            withAnimation(.easeOut(duration: 0.15)) { files.removeAll { $0.id == id } }
                        }
                    }
                }
                .padding(.bottom, 4)
            }
        }
    }
}

private struct PDFListRow: View {
    static let rangeWidth: CGFloat = 150
    static let trailingWidth: CGFloat = 92

    @Binding var file: PDFListFile
    let showsRange: Bool
    let rangePlaceholder: String
    let rangeHelp: String
    let rangeInvalid: Bool
    let trailing: String?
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
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            if showsRange {
                PlainField(placeholder: rangePlaceholder, text: $file.pageRange, height: 28, invalid: rangeInvalid)
                    .frame(width: Self.rangeWidth)
                    .help(rangeHelp)
            }
            Text(trailing ?? "")
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(rangeInvalid ? Theme.danger : Theme.text)
                .lineLimit(1)
                .frame(width: Self.trailingWidth, alignment: .trailing)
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
        var text = "\(pageCountText(file.pageCount)) · \(size)"
        if file.password != nil { text += " · unlocked" }
        switch file.outcome {
        case .failed(let written) where written > 0: text += " · only \(written) saved"
        case .failed: text += " · couldn't be saved"
        default: break
        }
        return text
    }
}

// MARK: - Options

/// "[ 2 ⇕ ]": a whole-number field with stepper arrows, kept within `range`.
struct CountField: View {
    let value: Int
    let range: ClosedRange<Int>
    var suffix: String? = nil
    let onChange: (Int) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(Theme.body.monospacedDigit())
                .foregroundStyle(Theme.text)
                .focused($focused)
                .onSubmit(commit)
            if let suffix {
                Text(suffix).font(.system(size: 11)).foregroundStyle(Theme.mutedText)
            }
            VStack(spacing: 3) {
                stepButton("arrowtriangle.up.fill", +1)
                stepButton("arrowtriangle.down.fill", -1)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(height: 32)
        .background(FieldBackground(focused: focused))
        .onAppear(perform: refresh)
        .onChange(of: value) { refresh() }
        .onChange(of: focused) { if !focused { commit() } }
    }

    private func stepButton(_ symbol: String, _ direction: Int) -> some View {
        Button {
            onChange(min(max(range.lowerBound, value + direction), range.upperBound))
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 5.5))
                .foregroundStyle(Theme.mutedText)
                .frame(width: 12, height: 9)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func refresh() { text = String(value) }

    private func commit() {
        if let typed = Int(text.filter(\.isNumber)) {
            let clamped = min(max(range.lowerBound, typed), range.upperBound)
            if clamped != value { onChange(clamped) }
        }
        refresh()
    }
}
