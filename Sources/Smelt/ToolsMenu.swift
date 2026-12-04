import SwiftUI

enum AppTool: String {
    case merge, compress, splitPDF, pdfToImages, heicToJPG, compressImages, cropImages, resizeImages

    var title: String {
        switch self {
        case .merge: "Merge PDFs"
        case .compress: "Compress PDF"
        case .splitPDF: "Split PDF"
        case .pdfToImages: "PDF to Images"
        case .heicToJPG: "HEIC to JPG"
        case .compressImages: "Compress Images"
        case .cropImages: "Crop Images"
        case .resizeImages: "Resize Images"
        }
    }
}

/// Which tool the window shows; remembered between launches.
@MainActor
final class ToolState: ObservableObject {
    private static let key = "currentTool"

    @Published var current: AppTool {
        didSet { UserDefaults.standard.set(current.rawValue, forKey: Self.key) }
    }

    init() {
        current = UserDefaults.standard.string(forKey: Self.key).flatMap(AppTool.init) ?? .merge
    }
}

/// Header row shared by every tool: ☰ ⌄, the tool's title, Add Files and Clear List.
struct ToolHeader: View {
    let title: String
    let canClear: Bool
    let onAdd: () -> Void
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            ToolsMenuButton()

            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Theme.text)
                .padding(.leading, 8)

            Spacer()

            Button(action: onAdd) {
                HStack(spacing: 8) {
                    Image(systemName: "plus").font(.system(size: 13, weight: .regular))
                    Text("Add Files")
                }
            }
            .buttonStyle(GlassRectButtonStyle(prominent: true))
            .frame(width: 144)

            Button("Clear List") { withAnimation(.easeOut(duration: 0.2)) { onClear() } }
                .buttonStyle(GlassRectButtonStyle(enabled: canClear))
                .disabled(!canClear)
                .frame(width: 144)
                .padding(.leading, 8)
        }
        .padding(.leading, 11)
        .padding(.trailing, 6)
        .padding(.top, 8)
        .foregroundStyle(Theme.text)
    }
}

/// The ☰ ⌄ button next to the title; opens `ToolsPanel` below it.
struct ToolsMenuButton: View {
    @EnvironmentObject private var tools: ToolState
    @StateObject private var presenter = DropdownPresenter()
    @State private var hovering = false

    var body: some View {
        Button {
            if presenter.isOpen {
                presenter.close()
            } else {
                // The panel lives in its own window, so it gets plain values rather than environment objects.
                // Four 72 pt tiles per row, plus the panel's 14 pt padding on each side.
                presenter.present(width: 316) {
                    ToolsPanel(current: tools.current) { tool in
                        presenter.close()
                        tools.current = tool
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal").font(.system(size: 15, weight: .light))
                Image(systemName: presenter.isOpen ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 7)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7)
                .fill(Theme.text.opacity(presenter.isOpen ? 0.12 : hovering ? 0.06 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .background(DropdownAnchor(presenter: presenter))
        .help("Tools")
    }
}

/// The panel opened by the ☰ button: tools grouped by kind, each kind in one row of up to four.
/// The current tool's tile is outlined.
struct ToolsPanel: View {
    let current: AppTool
    let select: (AppTool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("PDF Tools") {
                HStack(alignment: .top, spacing: 0) {
                    ToolTile(title: "Merge", selected: current == .merge) { select(.merge) } icon: {
                        MergeToolIcon().scaleEffect(0.92)
                    }
                    ToolTile(title: "Compress", selected: current == .compress) { select(.compress) } icon: {
                        CompressToolIcon().scaleEffect(0.92)
                    }
                    ToolTile(title: "Split", selected: current == .splitPDF) { select(.splitPDF) } icon: {
                        SplitToolIcon().scaleEffect(0.92)
                    }
                    ToolTile(title: "To Images", selected: current == .pdfToImages) { select(.pdfToImages) } icon: {
                        PDFImagesToolIcon().scaleEffect(0.92)
                    }
                }
            }
            section("Image Tools") {
                HStack(alignment: .top, spacing: 0) {
                    ToolTile(title: "HEIC to JPG", selected: current == .heicToJPG) { select(.heicToJPG) } icon: {
                        HEICToolIcon().scaleEffect(0.92)
                    }
                    ToolTile(title: "Compress", selected: current == .compressImages) { select(.compressImages) } icon: {
                        ImageCompressToolIcon().scaleEffect(0.92)
                    }
                    ToolTile(title: "Crop", selected: current == .cropImages) { select(.cropImages) } icon: {
                        CropToolIcon().scaleEffect(0.92)
                    }
                    ToolTile(title: "Resize", selected: current == .resizeImages) { select(.resizeImages) } icon: {
                        ResizeToolIcon().scaleEffect(0.92)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.menuBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.menuBorder, lineWidth: 0.5))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.secondaryText)
            content()
        }
    }
}

private struct ToolTile<Icon: View>: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                icon()
                    .frame(width: 56, height: 56)
                    .background(RoundedRectangle(cornerRadius: 13).fill(hovering ? Theme.fieldHover : Theme.field))
                    .overlay(RoundedRectangle(cornerRadius: 13)
                        .strokeBorder(selected ? Theme.outline : Theme.fieldBorder, lineWidth: selected ? 1.5 : 0.5))
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.center)
                    .frame(width: 72)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// Two pages joining into one: neutral sheets with a graphite merge badge (SF Symbol glyph).
struct MergeToolIcon: View {
    var body: some View {
        ZStack {
            page(fill: Color(hex: 0xD6D7DC), lines: false)
                .rotationEffect(.degrees(-10))
                .offset(x: -7, y: -3)
            page(fill: Color(hex: 0xFBFBFC), lines: true)
                .rotationEffect(.degrees(6))
                .offset(x: 4, y: 1)
            Circle()
                .fill(LinearGradient(colors: [Color(hex: 0x7A7D86), Color(hex: 0x4A4C54)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: "arrow.triangle.merge")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white)
                )
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .offset(x: 13, y: 13)
        }
        .frame(width: 48, height: 48)
    }

    private func page(fill: Color, lines: Bool) -> some View {
        RoundedRectangle(cornerRadius: 3.5)
            .fill(fill)
            .frame(width: 25, height: 32)
            .overlay(alignment: .top) {
                if lines {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array([15.0, 13, 15, 9].enumerated()), id: \.offset) { _, width in
                            Capsule().fill(Color(hex: 0xB9BAC1)).frame(width: width, height: 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 7)
                    .padding(.leading, 5)
                }
            }
            .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
    }
}

/// A photo turning into a JPG: a neutral photo card with a graphite "JPG" badge.
struct HEICToolIcon: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(hex: 0xD6D7DC))
                .frame(width: 30, height: 24)
                .rotationEffect(.degrees(-9))
                .offset(x: -6, y: -5)
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(hex: 0xFBFBFC))
                .frame(width: 32, height: 26)
                .overlay(
                    Image(systemName: "photo")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color(hex: 0x9C9EA6))
                )
                .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                .offset(x: 2, y: 1)
            Text("JPG")
                .font(.system(size: 7.5, weight: .heavy))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(height: 13)
                .background(Capsule().fill(LinearGradient(colors: [Color(hex: 0x7A7D86), Color(hex: 0x4A4C54)],
                                                         startPoint: .top, endPoint: .bottom)))
                .overlay(Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .offset(x: 12, y: 15)
        }
        .frame(width: 48, height: 48)
    }
}

/// A page being squeezed: a neutral page with a graphite compress-arrows badge.
struct CompressToolIcon: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3.5)
                .fill(Color(hex: 0xFBFBFC))
                .frame(width: 27, height: 34)
                .overlay(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array([16.0, 13, 16, 10].enumerated()), id: \.offset) { _, width in
                            Capsule().fill(Color(hex: 0xB9BAC1)).frame(width: width, height: 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 7)
                    .padding(.leading, 5)
                }
                .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                .offset(x: -2, y: -1)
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
