import SwiftUI
import ImageIO

// MARK: - Geometry

/// Editing maths for the crop rectangle, in display pixels of one image (origin top-left).
enum CropGeometry {
    /// A grab point on the rectangle: -1 for its left/top edge, 1 for its right/bottom edge, 0 for the middle.
    struct Handle: Hashable {
        let x: Int
        let y: Int

        static let all: [Handle] = [Handle(x: -1, y: -1), Handle(x: 0, y: -1), Handle(x: 1, y: -1),
                                    Handle(x: -1, y: 0), Handle(x: 1, y: 0),
                                    Handle(x: -1, y: 1), Handle(x: 0, y: 1), Handle(x: 1, y: 1)]

        var isCorner: Bool { x != 0 && y != 0 }

        func point(in r: CGRect) -> CGPoint {
            CGPoint(x: x < 0 ? r.minX : x > 0 ? r.maxX : r.midX, y: y < 0 ? r.minY : y > 0 ? r.maxY : r.midY)
        }
    }

    /// A rectangle drawn from `start` to `point`, held to `ratio` (width ÷ height) when given.
    static func create(from start: CGPoint, to point: CGPoint, ratio: CGFloat?, in bounds: CGSize) -> CGRect {
        let a = clamp(start, bounds), p = clamp(point, bounds)
        var w = abs(p.x - a.x), h = abs(p.y - a.y)
        if let ratio, ratio > 0 {
            // Grow to the pointer along whichever side reaches further.
            if w >= h * ratio { h = w / ratio } else { w = h * ratio }
        }
        return sized(anchor: a, width: w, height: h, dx: p.x >= a.x ? 1 : -1, dy: p.y >= a.y ? 1 : -1,
                     ratio: ratio, in: bounds)
    }

    /// `rect` with `handle` dragged to `point`; the opposite corner or edge stays put. With a ratio, an
    /// edge handle grows the other side evenly about its middle.
    static func resize(_ rect: CGRect, _ handle: Handle, to point: CGPoint, ratio: CGFloat?, in bounds: CGSize) -> CGRect {
        let opposite = Handle(x: -handle.x, y: -handle.y).point(in: rect)
        if handle.isCorner { return create(from: opposite, to: point, ratio: ratio, in: bounds) }
        let p = clamp(point, bounds)
        if handle.x != 0 {
            let w = abs(p.x - opposite.x), dx = p.x >= opposite.x ? 1 : -1
            if let ratio, ratio > 0 {
                return sized(anchor: CGPoint(x: opposite.x, y: rect.midY), width: w, height: w / ratio,
                             dx: dx, dy: 0, ratio: ratio, in: bounds)
            }
            return sized(anchor: CGPoint(x: opposite.x, y: rect.minY), width: w, height: rect.height,
                         dx: dx, dy: 1, ratio: nil, in: bounds)
        }
        let h = abs(p.y - opposite.y), dy = p.y >= opposite.y ? 1 : -1
        if let ratio, ratio > 0 {
            return sized(anchor: CGPoint(x: rect.midX, y: opposite.y), width: h * ratio, height: h,
                         dx: 0, dy: dy, ratio: ratio, in: bounds)
        }
        return sized(anchor: CGPoint(x: rect.minX, y: opposite.y), width: rect.width, height: h,
                     dx: 1, dy: dy, ratio: nil, in: bounds)
    }

    /// `rect` moved by `delta`, kept inside the image.
    static func move(_ rect: CGRect, by delta: CGSize, in bounds: CGSize) -> CGRect {
        let x = min(max(0, rect.minX + delta.width), max(0, bounds.width - rect.width))
        let y = min(max(0, rect.minY + delta.height), max(0, bounds.height - rect.height))
        return CGRect(x: x, y: y, width: min(rect.width, bounds.width), height: min(rect.height, bounds.height))
    }

    /// `rect` on whole pixels, at least 1 × 1.
    static func rounded(_ rect: CGRect) -> CGRect {
        let x = rect.minX.rounded(), y = rect.minY.rounded()
        return CGRect(x: x, y: y, width: max(1, rect.maxX.rounded() - x), height: max(1, rect.maxY.rounded() - y))
    }

    /// A `width` × `height` rectangle growing from `anchor` (dx/dy: 1 right/down, -1 left/up, 0 centred
    /// on it), shrunk to fit the image; with a ratio both sides shrink together.
    static func sized(anchor a: CGPoint, width: CGFloat, height: CGFloat, dx: Int, dy: Int,
                      ratio: CGFloat?, in bounds: CGSize) -> CGRect {
        func room(_ c: CGFloat, _ d: Int, _ limit: CGFloat) -> CGFloat {
            d > 0 ? limit - c : d < 0 ? c : 2 * min(c, limit - c)
        }
        var w = max(width, 1), h = max(height, 1)
        let roomW = max(room(a.x, dx, bounds.width), 1), roomH = max(room(a.y, dy, bounds.height), 1)
        if let ratio, ratio > 0 {
            let scale = min(1, roomW / w, roomH / h)
            w *= scale
            h *= scale
        } else {
            w = min(w, roomW)
            h = min(h, roomH)
        }
        let x = dx > 0 ? a.x : dx < 0 ? a.x - w : a.x - w / 2
        let y = dy > 0 ? a.y : dy < 0 ? a.y - h : a.y - h / 2
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func clamp(_ p: CGPoint, _ bounds: CGSize) -> CGPoint {
        CGPoint(x: min(max(0, p.x), bounds.width), y: min(max(0, p.y), bounds.height))
    }
}

// MARK: - Preview images

/// Screen-sized previews (orientation applied), loaded off the main thread and kept for a few images.
enum CropPreview {
    private static let cache: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        cache.countLimit = 16
        return cache
    }()

    static func cached(_ url: URL) -> CGImage? { cache.object(forKey: url as NSURL) }

    static func load(_ url: URL) async -> CGImage? {
        if let hit = cached(url) { return hit }
        let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                           kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceShouldCacheImmediately: true,
                           kCGImageSourceThumbnailMaxPixelSize: 2048] as CFDictionary
            return CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options)
        }.value
        if let image { cache.setObject(image, forKey: url as NSURL) }
        return image
    }
}

// MARK: - Canvas

/// The selected image, fitted to the panel, with the crop rectangle over it. Drag outside the
/// rectangle to draw a new one, inside it to move it, and on a handle to resize it. Editing on an
/// image makes it the one the crop is measured on.
struct CropCanvas: View {
    @EnvironmentObject private var store: CropStore
    let file: CropFile
    @State private var preview: CGImage?
    @State private var drag: DragState?

    private enum DragState {
        case create(start: CGPoint)
        case move(from: CGRect, start: CGPoint)
        case resize(from: CGRect, handle: CropGeometry.Handle)
    }

    /// How close (points) the pointer must be to a handle to grab it.
    private static let grab: CGFloat = 9

    var body: some View {
        GeometryReader { geo in
            let frame = Self.fitted(file.pixelSize, in: geo.size)
            let scale = frame.width / file.pixelSize.width
            let shown = store.spec?.rect(for: file.pixelSize)?.rect
            let viewRect = shown.map { Self.toView($0, frame: frame, scale: scale) }
            ZStack(alignment: .topLeading) {
                image
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                if let viewRect, let shown {
                    CropOverlay(image: frame, crop: viewRect, editing: drag != nil,
                                label: "\(Int(shown.width)) × \(Int(shown.height))")
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in dragged(value, frame: frame, scale: scale, shown: shown, viewRect: viewRect) }
                    .onEnded { _ in drag = nil }
            )
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): cursor(at: location, viewRect: viewRect).set()
                case .ended: NSCursor.arrow.set()
                }
            }
        }
        .task(id: file.url) {
            preview = CropPreview.cached(file.url)
            if preview == nil { preview = await CropPreview.load(file.url) }
            // Have the next image ready for → .
            if let i = store.files.firstIndex(where: { $0.id == file.id }), i + 1 < store.files.count {
                _ = await CropPreview.load(store.files[i + 1].url)
            }
        }
    }

    @ViewBuilder private var image: some View {
        if let preview {
            Image(decorative: preview, scale: 1, orientation: .up)
                .resizable()
                .interpolation(.high)
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
        } else {
            RoundedRectangle(cornerRadius: 2).fill(Theme.field)
                .overlay(ProgressView().controlSize(.small))
        }
    }

    private func dragged(_ value: DragGesture.Value, frame: CGRect, scale: CGFloat, shown: CGRect?, viewRect: CGRect?) {
        let bounds = file.pixelSize
        let point = Self.toImage(value.location, frame: frame, scale: scale)
        if drag == nil {
            let start = Self.toImage(value.startLocation, frame: frame, scale: scale)
            if let shown, let viewRect, let handle = Self.handle(at: value.startLocation, in: viewRect) {
                drag = .resize(from: shown, handle: handle)
            } else if let shown, let viewRect, viewRect.contains(value.startLocation) {
                drag = .move(from: shown, start: start)
            } else {
                drag = .create(start: start)
            }
        }
        let rect: CGRect
        switch drag! {
        case .create(let start):
            rect = CropGeometry.create(from: start, to: point, ratio: store.aspectRatio, in: bounds)
        case .move(let from, let start):
            rect = CropGeometry.move(from, by: CGSize(width: point.x - start.x, height: point.y - start.y), in: bounds)
        case .resize(let from, let handle):
            rect = CropGeometry.resize(from, handle, to: point, ratio: store.aspectRatio, in: bounds)
        }
        store.setCrop(CropGeometry.rounded(rect), on: file)
    }

    private func cursor(at location: CGPoint, viewRect: CGRect?) -> NSCursor {
        guard let viewRect else { return .crosshair }
        if let handle = Self.handle(at: location, in: viewRect) {
            if handle.isCorner {
                if #available(macOS 15.0, *) {
                    let position: NSCursor.FrameResizePosition = switch (handle.x, handle.y) {
                    case (-1, -1): .topLeft
                    case (1, -1): .topRight
                    case (-1, _): .bottomLeft
                    default: .bottomRight
                    }
                    return .frameResize(position: position, directions: .all)
                }
                return .crosshair
            }
            return handle.x != 0 ? .resizeLeftRight : .resizeUpDown
        }
        return viewRect.contains(location) ? .openHand : .crosshair
    }

    // MARK: Coordinates

    /// The image's frame, fitted inside `size` with a small margin.
    static func fitted(_ image: CGSize, in size: CGSize) -> CGRect {
        let inset: CGFloat = 14
        let room = CGSize(width: max(1, size.width - 2 * inset), height: max(1, size.height - 2 * inset))
        let scale = min(room.width / max(image.width, 1), room.height / max(image.height, 1))
        let w = image.width * scale, h = image.height * scale
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    static func toView(_ r: CGRect, frame: CGRect, scale: CGFloat) -> CGRect {
        CGRect(x: frame.minX + r.minX * scale, y: frame.minY + r.minY * scale, width: r.width * scale, height: r.height * scale)
    }

    static func toImage(_ p: CGPoint, frame: CGRect, scale: CGFloat) -> CGPoint {
        CGPoint(x: (p.x - frame.minX) / scale, y: (p.y - frame.minY) / scale)
    }

    /// The handle within reach of `point`; corners win over edges.
    static func handle(at point: CGPoint, in rect: CGRect) -> CropGeometry.Handle? {
        let near = CropGeometry.Handle.all.filter { h in
            let p = h.point(in: rect)
            return abs(p.x - point.x) <= grab && abs(p.y - point.y) <= grab
        }
        if let corner = near.first(where: \.isCorner) { return corner }
        if let edge = near.first { return edge }
        // Anywhere along an edge, not only at its middle handle.
        let alongX = point.x > rect.minX + grab && point.x < rect.maxX - grab
        let alongY = point.y > rect.minY + grab && point.y < rect.maxY - grab
        if alongY && abs(point.x - rect.minX) <= grab / 2 { return .init(x: -1, y: 0) }
        if alongY && abs(point.x - rect.maxX) <= grab / 2 { return .init(x: 1, y: 0) }
        if alongX && abs(point.y - rect.minY) <= grab / 2 { return .init(x: 0, y: -1) }
        if alongX && abs(point.y - rect.maxY) <= grab / 2 { return .init(x: 0, y: 1) }
        return nil
    }
}

/// Dims the image outside the crop, outlines the crop and draws its handles; while editing, a
/// rule-of-thirds grid and the crop's size in pixels.
private struct CropOverlay: View {
    let image: CGRect
    let crop: CGRect
    let editing: Bool
    let label: String

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                var shade = Path(image)
                shade.addRect(crop)
                context.fill(shade, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
                if editing {
                    var grid = Path()
                    for i in 1...2 {
                        let x = crop.minX + crop.width * CGFloat(i) / 3, y = crop.minY + crop.height * CGFloat(i) / 3
                        grid.move(to: CGPoint(x: x, y: crop.minY)); grid.addLine(to: CGPoint(x: x, y: crop.maxY))
                        grid.move(to: CGPoint(x: crop.minX, y: y)); grid.addLine(to: CGPoint(x: crop.maxX, y: y))
                    }
                    context.stroke(grid, with: .color(.white.opacity(0.45)), lineWidth: 0.5)
                }
                context.stroke(Path(crop.insetBy(dx: -0.5, dy: -0.5)), with: .color(.black.opacity(0.35)), lineWidth: 1)
                context.stroke(Path(crop), with: .color(.white), lineWidth: 1)
                for handle in CropGeometry.Handle.all {
                    let p = handle.point(in: crop)
                    let size: CGSize = handle.isCorner ? CGSize(width: 9, height: 9)
                        : handle.x != 0 ? CGSize(width: 5, height: 14) : CGSize(width: 14, height: 5)
                    let box = CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height)
                    let shape = Path(roundedRect: box, cornerRadius: 1.5)
                    context.fill(shape, with: .color(.white))
                    context.stroke(shape, with: .color(.black.opacity(0.35)), lineWidth: 0.5)
                }
            }
            .allowsHitTesting(false)

            if editing {
                Text(label)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(Capsule().fill(.black.opacity(0.6)))
                    .fixedSize()
                    .offset(x: crop.minX + 6, y: max(image.minY + 4, crop.minY - 24))
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Filmstrip

/// Thumbnails of every image below the canvas. A badge warns when the crop doesn't fit an image
/// (trimmed) or misses it (skipped), and shows each result after cropping.
struct CropFilmstrip: View {
    @EnvironmentObject private var store: CropStore

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(store.files) { file in
                        FilmstripThumb(file: file, selected: file.id == store.selectedID,
                                       fit: store.spec.map { $0.rect(for: file.pixelSize) },
                                       onSelect: { store.select(file) },
                                       onRemove: { withAnimation(.easeOut(duration: 0.15)) { store.remove(file) } })
                            .id(file.id)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.automatic)
            .onChange(of: store.selectedID) { _, id in
                guard let id else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .frame(height: 74)
    }
}

private struct FilmstripThumb: View {
    let file: CropFile
    let selected: Bool
    /// How the crop lands on this image: nil when no crop is drawn; `.some(nil)` when it misses the image.
    let fit: (rect: CGRect, clipped: Bool)??
    let onSelect: () -> Void
    let onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        Group {
            if let thumbnail = file.thumbnail {
                Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo").foregroundStyle(Theme.mutedText)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .strokeBorder(selected ? Theme.text.opacity(0.9) : Theme.fieldBorder, lineWidth: selected ? 2 : 0.5))
        .overlay(alignment: .bottomTrailing) { badge.offset(x: 4, y: 4) }
        .overlay(alignment: .topTrailing) {
            if hovering {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(.black.opacity(0.65)))
                }
                .buttonStyle(.plain)
                .help("Remove")
                .offset(x: 4, y: -4)
            }
        }
        .padding(4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .help(file.name)
    }

    @ViewBuilder private var badge: some View {
        switch status {
        case .none: EmptyView()
        case .some(let (symbol, color)):
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, color)
                .background(Circle().fill(.white).padding(2))
        }
    }

    private var status: (String, Color)? {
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

enum CropStatus {
    static let warning = Color(hex: 0xE8A33D)
    static let done = Color(hex: 0x4BA35B)
}
