import SwiftUI
import AppKit

@main
struct SmeltApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @StateObject private var store = MergeStore()
    @StateObject private var heic = HEICStore()
    @StateObject private var compress = CompressStore()
    @StateObject private var split = SplitStore()
    @StateObject private var pdfImages = PDFImagesStore()
    @StateObject private var images = ImageCompressStore()
    @StateObject private var crop = CropStore()
    @StateObject private var resize = ResizeStore()
    @StateObject private var tools = ToolState()

    /// The list the menu commands act on: whichever tool the window is showing.
    private var active: any FileListTool {
        switch tools.current {
        case .merge: store
        case .compress: compress
        case .splitPDF: split
        case .pdfToImages: pdfImages
        case .heicToJPG: heic
        case .compressImages: images
        case .cropImages: crop
        case .resizeImages: resize
        }
    }

    var body: some Scene {
        Window("Smelt", id: "main") {
            ContentView()
                .environmentObject(store)
                .environmentObject(heic)
                .environmentObject(compress)
                .environmentObject(split)
                .environmentObject(pdfImages)
                .environmentObject(images)
                .environmentObject(crop)
                .environmentObject(resize)
                .environmentObject(tools)
                .frame(minWidth: 940, minHeight: 640)
                .onOpenURL { store.add(urls: [$0]) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 860)
        .commands {
            // These act on whichever tool the window is showing.
            CommandGroup(replacing: .newItem) {
                Button("Add Files…") { active.presentOpenPanel() }
                    .keyboardShortcut("o")
                Button("Add Folder…") {
                    // Merge's panel picks files or folders; the other tools' panels take both.
                    tools.current == .merge ? store.presentOpenPanel(folders: true) : active.presentOpenPanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                Divider()
                Button("Clear List") { active.clear() }
                    .keyboardShortcut(.delete, modifiers: [.command, .shift])
                    .disabled(active.isEmpty)
            }
            CommandMenu("List") {
                Button("Sort by Name (A–Z)") { active.sortByName(ascending: true) }
                Button("Sort by Name (Z–A)") { active.sortByName(ascending: false) }
                Button("Reverse Order") { active.reverse() }
            }
        }
    }
}

/// What the File and List menus need from each tool's list.
@MainActor
protocol FileListTool: AnyObject {
    var isEmpty: Bool { get }
    func presentOpenPanel()
    func clear()
    func sortByName(ascending: Bool)
    func reverse()
}

extension MergeStore: FileListTool {
    var isEmpty: Bool { files.isEmpty }
    func presentOpenPanel() { presentOpenPanel(folders: false) }
}
extension HEICStore: FileListTool { var isEmpty: Bool { files.isEmpty } }
extension CompressStore: FileListTool { var isEmpty: Bool { files.isEmpty } }
extension SplitStore: FileListTool { var isEmpty: Bool { files.isEmpty } }
extension PDFImagesStore: FileListTool { var isEmpty: Bool { files.isEmpty } }
extension ImageCompressStore: FileListTool { var isEmpty: Bool { files.isEmpty } }
extension CropStore: FileListTool { var isEmpty: Bool { files.isEmpty } }
extension ResizeStore: FileListTool { var isEmpty: Bool { files.isEmpty } }

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.migrateSettings()
        AppearanceMode.stored?.apply()
    }

    /// The app was called PDF Merge (bundle ID local.pdfmerge.app) before it became Smelt; bring its
    /// settings across once, without overwriting anything already set.
    private static func migrateSettings() {
        let defaults = UserDefaults.standard
        let flag = "migratedFromPDFMerge"
        guard !defaults.bool(forKey: flag) else { return }
        for (key, value) in defaults.persistentDomain(forName: "local.pdfmerge.app") ?? [:]
            where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: flag)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ContentView: View {
    @EnvironmentObject private var store: MergeStore
    @EnvironmentObject private var heic: HEICStore
    @EnvironmentObject private var compress: CompressStore
    @EnvironmentObject private var split: SplitStore
    @EnvironmentObject private var pdfImages: PDFImagesStore
    @EnvironmentObject private var images: ImageCompressStore
    @EnvironmentObject private var crop: CropStore
    @EnvironmentObject private var resize: ResizeStore
    @EnvironmentObject private var tools: ToolState

    var body: some View {
        VStack(spacing: 0) {
            TitleStrip()
            HStack(spacing: 6) {
                Group {
                    switch tools.current {
                    case .merge: MergePanel()
                    case .compress: CompressPanel()
                    case .splitPDF: SplitPanel()
                    case .pdfToImages: PDFImagesPanel()
                    case .heicToJPG: HEICPanel()
                    case .compressImages: ImageCompressPanel()
                    case .cropImages: CropPanel()
                    case .resizeImages: ResizePanel()
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
                Group {
                    switch tools.current {
                    case .merge: OptionsPanel()
                    case .compress: CompressOptionsPanel()
                    case .splitPDF: SplitOptionsPanel()
                    case .pdfToImages: PDFImagesOptionsPanel()
                    case .heicToJPG: HEICOptionsPanel()
                    case .compressImages: ImageCompressOptionsPanel()
                    case .cropImages: CropOptionsPanel()
                    case .resizeImages: ResizeOptionsPanel()
                    }
                }
                .frame(width: 396)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 4)
        }
        .background(Theme.windowBackground)
        .ignoresSafeArea()
        // The custom controls draw their own states; without this the first button (Add Files)
        // gets a rectangular keyboard focus ring at launch.
        .focusEffectDisabled()
        .alert("Something went wrong", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("OK") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { compress.errorMessage != nil },
            set: { if !$0 { compress.errorMessage = nil } }
        )) {
            Button("OK") { compress.errorMessage = nil }
        } message: {
            Text(compress.errorMessage ?? "")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { split.errorMessage != nil },
            set: { if !$0 { split.errorMessage = nil } }
        )) {
            Button("OK") { split.errorMessage = nil }
        } message: {
            Text(split.errorMessage ?? "")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { pdfImages.errorMessage != nil },
            set: { if !$0 { pdfImages.errorMessage = nil } }
        )) {
            Button("OK") { pdfImages.errorMessage = nil }
        } message: {
            Text(pdfImages.errorMessage ?? "")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { images.errorMessage != nil },
            set: { if !$0 { images.errorMessage = nil } }
        )) {
            Button("OK") { images.errorMessage = nil }
        } message: {
            Text(images.errorMessage ?? "")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { crop.errorMessage != nil },
            set: { if !$0 { crop.errorMessage = nil } }
        )) {
            Button("OK") { crop.errorMessage = nil }
        } message: {
            Text(crop.errorMessage ?? "")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { resize.errorMessage != nil },
            set: { if !$0 { resize.errorMessage = nil } }
        )) {
            Button("OK") { resize.errorMessage = nil }
        } message: {
            Text(resize.errorMessage ?? "")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { heic.errorMessage != nil },
            set: { if !$0 { heic.errorMessage = nil } }
        )) {
            Button("OK") { heic.errorMessage = nil }
        } message: {
            Text(heic.errorMessage ?? "")
        }
    }
}

/// Window top strip: room for the traffic lights, and the light/dark switcher on the right.
private struct TitleStrip: View {
    var body: some View {
        HStack(spacing: 0) {
            Spacer()
            AppearanceSwitcher()
                .padding(.trailing, 10)
        }
        .frame(height: 40)
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).onEnded { NSApp.keyWindow?.performZoom(nil) })
    }
}

enum AppearanceMode: String {
    case light, dark

    private static let key = "appearanceMode"

    /// The user's choice, or nil to follow the system.
    static var stored: AppearanceMode? {
        UserDefaults.standard.string(forKey: key).flatMap(AppearanceMode.init)
    }

    /// The mode currently on screen.
    static var current: AppearanceMode {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }

    func apply() {
        NSApp.appearance = NSAppearance(named: self == .dark ? .darkAqua : .aqua)
    }

    func select() {
        UserDefaults.standard.set(rawValue, forKey: Self.key)
        apply()
    }
}

/// Sun / moon toggle on a glass rounded rectangle; the selected side slides between the two.
private struct AppearanceSwitcher: View {
    @State private var mode = AppearanceMode.current
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 2) {
            option(.light, symbol: "sun.max.fill", help: "Light mode")
            option(.dark, symbol: "moon.fill", help: "Dark mode")
        }
        .padding(3)
        .liquidGlass(in: RoundedRectangle(cornerRadius: 9), fallback: Theme.panel)
        .onAppear { mode = .current }
    }

    private func option(_ value: AppearanceMode, symbol: String, help: String) -> some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { mode = value }
            value.select()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(mode == value ? Theme.text : Theme.secondaryText)
                .frame(width: 30, height: 24)
                .background {
                    if mode == value {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(Theme.text.opacity(0.12))
                            .matchedGeometryEffect(id: "selected", in: selection)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
