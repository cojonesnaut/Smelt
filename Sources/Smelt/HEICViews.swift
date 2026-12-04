import SwiftUI

/// Left panel of the HEIC to JPG tool: header, drop zone and the list of photos.
struct HEICPanel: View {
    @EnvironmentObject private var store: HEICStore
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(title: AppTool.heicToJPG.title, canClear: !store.files.isEmpty,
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
                photoList.padding(8)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(from: providers) { store.add(urls: $0) }
            return true
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            HEICToolIcon()
                .scaleEffect(2.2)
                .frame(width: 110, height: 104)
            Text("Drag and drop HEIC photos here.")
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

    private var photoList: some View {
        VStack(spacing: 0) {
            HStack {
                let count = store.files.count
                Text("\(count) photo\(count == 1 ? "" : "s")")
                Spacer()
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(store.files) { file in
                        PhotoRow(file: file) { withAnimation(.easeOut(duration: 0.15)) { store.remove(file) } }
                    }
                }
                .padding(.bottom, 4)
            }
        }
    }
}

private struct PhotoRow: View {
    let file: HEICFile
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
            }
            Spacer(minLength: 12)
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
        return "\(Int(file.pixelSize.width)) × \(Int(file.pixelSize.height)) · \(size)"
    }
}

/// Right panel of the HEIC to JPG tool.
struct HEICOptionsPanel: View {
    @EnvironmentObject private var store: HEICStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    quality
                    divider
                    metadata
                    divider
                    hdr
                    divider
                    dates
                    divider
                    saveTo
                    divider
                    trash
                    divider
                    reveal
                }
                .padding(.horizontal, 16)
                .padding(.top, 15)
            }
            .scrollIndicators(.never)

            convertButton
        }
    }

    private var quality: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading("JPG Quality")
                Spacer()
                Text("\(Int((store.quality * 100).rounded()))%")
                    .font(Theme.body.monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(height: 16)
            .padding(.bottom, 14)
            Slider(value: $store.quality, in: 0.5...1, step: 0.05)
                .tint(Theme.outline)
                .controlSize(.small)
            OptionCaption("Higher quality keeps more detail but makes larger files.")
        }
    }

    private var metadata: some View {
        OptionToggle(title: "Keep Photo Metadata", isOn: $store.keepMetadata,
                     on: "Date, location and camera details are copied to the JPG.",
                     off: "Date, location and camera details are removed.")
    }

    private var hdr: some View {
        OptionToggle(title: "Keep HDR", isOn: $store.keepHDR,
                     on: "HDR photos keep their brighter highlights on HDR displays. Files are a little larger.",
                     off: "HDR photos are saved as standard (SDR) JPGs.")
    }

    private var dates: some View {
        OptionToggle(title: "Preserve Modification Date", isOn: $store.preserveDates,
                     on: "Each JPG gets its original's modification and creation dates.",
                     off: "JPGs are dated when they're converted.")
    }

    private var trash: some View {
        OptionToggle(title: "Trash Originals", isOn: $store.trashOriginals,
                     on: "After a photo converts successfully, its HEIC file is moved to the Trash.",
                     off: "HEIC files are left where they are.")
    }

    private var reveal: some View {
        OptionToggle(title: "Show Photos in Finder", isOn: $store.showInFinder,
                     on: "The new JPGs are selected in Finder when converting finishes.",
                     off: "Finder isn't opened after converting.")
    }

    private var saveTo: some View {
        SaveToOption(id: "heicSaveTo", location: $store.location,
                     caption: "Existing files are never overwritten; a number is added to the name instead.")
    }

    private var convertButton: some View {
        OptionsActionButton(title: "Convert", busyTitle: "Converting…", busy: store.isConverting,
                            progress: store.progress, enabled: store.canConvert) { store.convert() }
    }

    private var divider: some View { OptionDivider() }
}
