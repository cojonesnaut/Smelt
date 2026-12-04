import Foundation
import PDFKit

/// What happened to a PDF the last time Split PDF or PDF to Images ran.
enum PDFOutputOutcome: Sendable {
    case written(Int)
    /// Something couldn't be written; `written` files were.
    case failed(written: Int)
}

/// "1 page", "12 pages".
func pageCountText(_ n: Int) -> String { "\(n) page\(n == 1 ? "" : "s")" }

/// How Split PDF divides each PDF.
enum SplitMode: String, CaseIterable, Sendable {
    case extract, ranges, everyN, perPage

    var title: String {
        switch self {
        case .extract: "Extract pages"
        case .ranges: "Split into ranges"
        case .everyN: "Split every N pages"
        case .perPage: "One PDF per page"
        }
    }

    /// Whether the mode reads a page range.
    var usesRange: Bool { self == .extract || self == .ranges }
}

/// One PDF to write: the source's pages (zero-based, in order) and the name suffix, "pages 1-3".
struct SplitPart: Equatable, Sendable {
    let pages: [Int]
    let label: String
}

enum SplitPlanner {
    /// The PDFs `mode` makes from a PDF of `pageCount` pages; nil when `range` can't be used (empty or
    /// invalid in the range modes). `everyN` is the part size for `.everyN`.
    static func parts(mode: SplitMode, range: String, everyN: Int, pageCount: Int) -> [SplitPart]? {
        guard pageCount > 0 else { return nil }
        switch mode {
        case .extract:
            guard let tokens = tokens(range, pageCount: pageCount) else { return nil }
            let pages = tokens.flatMap(\.pages)
            var label = (pages.count == 1 ? "page " : "pages ") + tokens.map(\.text).joined(separator: ", ")
            if label.count > 40 { label = pageCountText(pages.count) }
            return [SplitPart(pages: pages, label: label)]
        case .ranges:
            guard let tokens = tokens(range, pageCount: pageCount) else { return nil }
            return tokens.map { SplitPart(pages: $0.pages, label: ($0.pages.count == 1 ? "page " : "pages ") + $0.text) }
        case .everyN:
            let size = max(1, everyN)
            return stride(from: 0, to: pageCount, by: size).enumerated().map { k, start in
                SplitPart(pages: Array(start..<min(pageCount, start + size)), label: "part \(k + 1)")
            }
        case .perPage:
            return (0..<pageCount).map { SplitPart(pages: [$0], label: "page \($0 + 1)") }
        }
    }

    /// The comma-separated parts of a range, each with its pages and its text with open ends filled in
    /// ("8-" → "8-12", "all" → "1-12"). Nil when empty or when any part is invalid.
    static func tokens(_ range: String, pageCount: Int) -> [(pages: [Int], text: String)]? {
        var result: [(pages: [Int], text: String)] = []
        for part in range.split(separator: ",") {
            let token = part.trimmingCharacters(in: .whitespaces)
            if token.isEmpty { continue }
            let full = token.lowercased() == "all" ? "1-\(pageCount)" : token
            guard let pages = PageRangeParser.parse(full, pageCount: pageCount), let first = pages.first,
                  let last = pages.last else { return nil }
            result.append((pages, first == last ? "\(first + 1)" : "\(first + 1)-\(last + 1)"))
        }
        return result.isEmpty ? nil : result
    }
}

/// Writes the parts of each PDF as new PDFs by copying pages, so text, links and annotations stay
/// as they are. Runs off the main thread.
struct PDFSplitJob: @unchecked Sendable {
    struct Output {
        let pages: [Int]
        let destination: URL
    }

    struct Item {
        let document: PDFDocument
        let outputs: [Output]
    }

    let items: [Item]

    /// `<name> (<label>).pdf` for each part, numbered when taken, next to the original or in `folder`.
    static func plan(_ sources: [(url: URL, parts: [SplitPart])], into folder: URL?) -> [[URL]] {
        var taken = Set<String>()
        return sources.map { url, parts in
            let dir = folder ?? url.deletingLastPathComponent()
            let name = url.deletingPathExtension().lastPathComponent
            return parts.map { part in
                let base = "\(name) (\(part.label))"
                var candidate = dir.appendingPathComponent(base).appendingPathExtension("pdf")
                var n = 2
                while taken.contains(candidate.path.lowercased()) || FileManager.default.fileExists(atPath: candidate.path) {
                    candidate = dir.appendingPathComponent("\(base) \(n)").appendingPathExtension("pdf")
                    n += 1
                }
                taken.insert(candidate.path.lowercased())
                return candidate
            }
        }
    }

    func run(progress: @escaping @Sendable (Double) -> Void) async -> [PDFOutputOutcome] {
        await Task.detached(priority: .userInitiated) {
            let total = Double(max(1, items.reduce(0) { $0 + $1.outputs.reduce(0) { $0 + $1.pages.count } }))
            var done = 0.0
            return items.map { item in
                var written = 0
                for output in item.outputs {
                    if autoreleasepool(invoking: { write(output, from: item.document) }) { written += 1 }
                    done += Double(output.pages.count)
                    progress(done / total)
                }
                return written == item.outputs.count ? .written(written) : .failed(written: written)
            }
        }.value
    }

    /// Copies `output.pages` into a new PDF, written to a temporary file and then moved into place.
    private func write(_ output: Output, from source: PDFDocument) -> Bool {
        let doc = PDFDocument()
        for index in output.pages {
            guard let page = source.page(at: index)?.copy() as? PDFPage else { return false }
            doc.insert(page, at: doc.pageCount)
        }
        if var attributes = source.documentAttributes {
            attributes.removeValue(forKey: PDFDocumentAttribute.creationDateAttribute)
            attributes.removeValue(forKey: PDFDocumentAttribute.modificationDateAttribute)
            doc.documentAttributes = attributes
        }
        let temp = output.destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).pdf")
        guard doc.write(to: temp) else {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
        do {
            try FileManager.default.moveItem(at: temp, to: output.destination)
            return true
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
    }
}
