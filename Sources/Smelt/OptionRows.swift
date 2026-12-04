import SwiftUI

// Building blocks for the right-hand options panels, so every tool looks the same.

struct OptionHeading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(Theme.heading).foregroundStyle(Theme.text)
    }
}

struct OptionCaption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(Theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 10)
    }
}

struct OptionDivider: View {
    var body: some View {
        Rectangle().fill(Theme.divider).frame(height: 1).padding(.vertical, 16)
    }
}

/// Heading with a switch on the right and a caption that describes the current state.
struct OptionToggle: View {
    let title: String
    @Binding var isOn: Bool
    let on: String
    let off: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                OptionHeading(title)
                Spacer()
                Toggle(title, isOn: $isOn)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Theme.outline)
                    .labelsHidden()
            }
            .frame(height: 16)
            OptionCaption(isOn ? on : off)
        }
    }
}

/// "Metadata" dropdown shared by the image tools: keep it all, take out the location, or remove it all.
struct MetadataOption: View {
    let id: String
    @Binding var mode: MetadataMode

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionHeading("Metadata").frame(height: 16).padding(.bottom, 16)
            PopupField(
                id: id,
                items: MetadataMode.allCases.map { DropdownItem(id: $0.rawValue, title: $0.title) },
                selectedID: mode.rawValue
            ) { mode = MetadataMode(rawValue: $0) ?? .keepAll }
            OptionCaption(mode.caption)
        }
    }
}

/// "Save To" dropdown shared by the tools that write new files.
struct SaveToOption: View {
    let id: String
    @Binding var location: OutputLocation
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionHeading("Save To").frame(height: 16).padding(.bottom, 16)
            PopupField(
                id: id,
                items: OutputLocation.allCases.map { DropdownItem(id: $0.rawValue, title: $0.title) },
                selectedID: location.rawValue
            ) { location = OutputLocation(rawValue: $0) ?? .sameFolder }
            OptionCaption(caption)
        }
    }
}

/// The main action at the bottom of an options panel, with progress while it runs.
struct OptionsActionButton: View {
    let title: String
    let busyTitle: String
    let busy: Bool
    let progress: Double
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if busy {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(Theme.outline)
            }
            Button(busy ? busyTitle : title, action: action)
                .buttonStyle(GlassRectButtonStyle(prominent: true, enabled: enabled))
                .disabled(!enabled)
                .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .padding(.top, 8)
    }
}

/// A two-state pill shown next to a control, styled like the orientation cards.
struct OptionPill: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: selected ? .medium : .regular))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .contentShape(RoundedRectangle(cornerRadius: 7))
                .liquidGlass(tint: selected ? Theme.text.opacity(0.14) : hovering ? Theme.text.opacity(0.05) : nil,
                             in: RoundedRectangle(cornerRadius: 7),
                             fallback: selected || hovering ? Theme.selection : Theme.field)
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(selected ? Theme.outline.opacity(0.8) : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: selected)
    }
}
