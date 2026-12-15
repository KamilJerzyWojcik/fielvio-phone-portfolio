import SwiftUI
import UIKit

struct MobileCallVolumeView<Model: CallingScreenModel>: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        VStack(spacing: 0) {
            MobileSheetHeader(title: .callsVolume) {
                MobileHeaderAction(.callsDone) { dismiss() }
                    .accessibilityIdentifier("calls.volume.done")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    MobileText(.callsVolumeScope).font(.footnote).foregroundStyle(.secondary)
                    VStack(spacing: 4) {
                        control(.lectorCompact, id: "calls.volume.lector", value: Binding(
                            get: { model.volume.lector },
                            set: { model.setVolume(CallVolume(lector: $0, original: model.volume.original)) }
                        ))
                        Divider()
                        control(.original, id: "calls.volume.original", value: Binding(
                            get: { model.volume.original },
                            set: { model.setVolume(CallVolume(lector: model.volume.lector, original: $0)) }
                        ))
                    }
                    .padding(16)
                    .mobileCardSurface()
                    Button { model.setVolume(.standard) } label: {
                        MobileText(.callsVolumeReset).frame(minHeight: 48)
                    }
                    .disabled(model.volume == .standard)
                    .accessibilityIdentifier("calls.volume.reset")
                }
                .padding(20)
                .frame(maxWidth: 540)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .tint(MobilePalette.accent)
        .presentationDetents(textSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func control(_ title: MobileStringKey, id: String, value: Binding<Double>) -> some View {
        let percentage = MobileLocalization.percent(value.wrappedValue, locale: locale)
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                MobileText(title).font(.body.weight(.medium))
                Spacer(minLength: 8)
                Text(verbatim: percentage).font(.body.monospacedDigit()).foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
            CallVolumeSlider(value: value, label: MobileLocalization.text(title, locale: locale), percentage: percentage, id: id)
                .frame(height: CallVolumeSlider.height)
        }
    }
}

/// A native control with room for the sheet's inset sizing and a 44 pt hit target.
private struct CallVolumeSlider: UIViewRepresentable {
    static let height: CGFloat = 48
    @Binding var value: Double
    let label: String
    let percentage: String
    let id: String

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    func makeUIView(context: Context) -> Control {
        let slider = Control()
        slider.tintColor = UIColor(MobilePalette.accent)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return slider
    }

    func updateUIView(_ slider: Control, context: Context) {
        context.coordinator.value = $value
        if !slider.isTracking { slider.value = Float(value) }
        slider.accessibilityLabel = label
        slider.accessibilityValue = percentage
        slider.accessibilityIdentifier = id
    }

    final class Control: UISlider {
        override var intrinsicContentSize: CGSize { CGSize(width: super.intrinsicContentSize.width, height: CallVolumeSlider.height) }
        override var accessibilityFrame: CGRect {
            get { UIAccessibility.convertToScreenCoordinates(bounds, in: self) }
            set { super.accessibilityFrame = newValue }
        }
    }

    final class Coordinator: NSObject {
        var value: Binding<Double>
        init(value: Binding<Double>) { self.value = value }

        @objc func changed(_ slider: UISlider) {
            value.wrappedValue = (Double(slider.value) * 20).rounded() / 20
        }
    }
}
