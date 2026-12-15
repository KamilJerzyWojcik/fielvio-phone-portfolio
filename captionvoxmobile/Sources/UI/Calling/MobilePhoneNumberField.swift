import SwiftUI
import UIKit

struct MobilePhoneNumberField: View {
    @Binding var text: String
    let id: String
    var showsLabel = true
    var compactEditing = false
    var onFocusChange: (Bool) -> Void = { _ in }
    @FocusState private var focused: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsLabel && !(focused && compactEditing) {
                MobileText(.callsPhoneNumber).font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if focused && compactEditing { addPrefix }
                TextField(text: $text) { MobileText(.callsNumberPlaceholder) }
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .font(.title3)
                    .monospacedDigit()
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .focused($focused)
                    .mobileAccessibilityLabel(.callsPhoneNumber)
                    .accessibilityIdentifier(id)
                MobilePhonePasteControl(label: MobileLocalization.text(.callsPasteNumber, locale: locale), id: id + ".paste") { value in
                    text = CallPhoneNumber.normalized(value) ?? value.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                .frame(width: 44, height: 44)
                .accessibilityIdentifier(id + ".paste")
                if focused && compactEditing {
                    Button { focused = false } label: { MobileIconLabel("checkmark") }
                        .buttonStyle(.plain)
                        .foregroundStyle(MobilePalette.accent)
                        .mobileAccessibilityLabel(.callsDone)
                        .accessibilityIdentifier(id + ".keyboardDone")
                }
            }
            if focused && !compactEditing {
                HStack {
                    addPrefix
                    Spacer(minLength: 0)
                    MobileHeaderAction(.callsDone) { focused = false }
                        .accessibilityIdentifier(id + ".keyboardDone")
                }
            }
            if !focused && !text.isEmpty && CallPhoneNumber.normalized(text) == nil {
                MobileText(.callsInvalidNumber).font(.footnote).foregroundStyle(.secondary)
            } else if showsLabel && text.isEmpty && !focused {
                MobileText(.callsInternationalNumberHint).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id + ".container")
        .onChange(of: focused) { _, value in onFocusChange(value) }
    }

    @ViewBuilder private var addPrefix: some View {
        if !text.hasPrefix("+") && !text.hasPrefix("00") {
            Button { text = "+" + text } label: { MobileIconLabel("plus") }
                .buttonStyle(.plain)
                .foregroundStyle(MobilePalette.accent)
                .mobileAccessibilityLabel(.callsPhoneAddPlus)
        }
    }
}

private struct MobilePhonePasteControl: UIViewRepresentable {
    let label: String
    let id: String
    let onPaste: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPaste: onPaste) }

    func makeUIView(context: Context) -> UIPasteControl {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .capsule
        let control = UIPasteControl(configuration: configuration)
        control.target = context.coordinator
        control.accessibilityIdentifier = id
        return control
    }

    func updateUIView(_ control: UIPasteControl, context: Context) {
        context.coordinator.onPaste = onPaste
        control.accessibilityLabel = label
    }

    @MainActor
    final class Coordinator: UIResponder {
        var onPaste: (String) -> Void

        init(onPaste: @escaping (String) -> Void) {
            self.onPaste = onPaste
            super.init()
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
            _ = provider.loadObject(ofClass: NSString.self) { [weak self] value, _ in
                guard let string = value as? String else { return }
                Task { @MainActor in self?.onPaste(string) }
            }
        }
    }
}
