import SwiftUI

enum MobilePalette {
    static let accent = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.34, green: 0.84, blue: 0.84, alpha: 1)
            : UIColor(red: 0, green: 0.40, blue: 0.44, alpha: 1)
    })
    static let action = Color(red: 0, green: 0.40, blue: 0.44)
    static let background = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let outline = Color.primary.opacity(0.06)
    static let selectedSurface = accent.opacity(0.09)
}

struct MobileActionStyle: ButtonStyle {
    var prominent = true
    var destructive = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 54)
            .padding(.horizontal, 12)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(prominent ? Color.white : destructive ? Color.red : MobilePalette.accent)
            .background(prominent ? MobilePalette.action : MobilePalette.surface,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(prominent ? Color.clear : MobilePalette.outline))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.42)
            .contentShape(Rectangle())
    }
}

struct MobileHeaderAction: View {
    let title: MobileStringKey
    let action: () -> Void

    init(_ title: MobileStringKey, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) { MobileText(title) }
            .buttonStyle(MobileHeaderActionStyle())
    }
}

private struct MobileHeaderActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(MobilePalette.accent)
            .background(MobilePalette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(MobilePalette.outline))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.42)
            .contentShape(Rectangle())
    }
}

struct MobileIconLabel: View {
    let systemName: String

    init(_ systemName: String) { self.systemName = systemName }

    var body: some View {
        Image(systemName: systemName)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

struct MobileSheetHeader<Actions: View>: View {
    let title: MobileStringKey
    let actions: Actions

    init(title: MobileStringKey, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.actions = actions()
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                heading.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                actions
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Spacer(minLength: 0)
                    actions
                }
                heading
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heading: some View {
        MobileText(title)
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    func mobileCardSurface(selected: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return background(selected ? MobilePalette.selectedSurface : MobilePalette.surface, in: shape)
            .overlay(shape.strokeBorder(selected ? MobilePalette.accent.opacity(0.35) : MobilePalette.outline))
    }
}

struct MobileRow: View {
    let title: MobileStringKey
    var value: String? = nil
    var symbol: String? = nil
    var selected = false
    var chevron = true
    var horizontalValue = false
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 8 : 14) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 20, weight: .medium))
                    .foregroundStyle(MobilePalette.accent)
                    .frame(width: 28, height: 28)
                    .background(MobilePalette.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }
            if horizontalValue, let value {
                MobileText(title).font(.body.weight(.medium)).layoutPriority(1)
                Text(verbatim: value).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    MobileText(title).font(value == nil ? .body.weight(.medium) : .caption)
                        .foregroundStyle(value == nil ? .primary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let value { Text(verbatim: value).font(.headline).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true) }
                }
            }
            Spacer(minLength: 2)
            if selected {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(MobilePalette.accent).accessibilityHidden(true)
            } else if chevron {
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, compact ? 12 : 16).padding(.vertical, compact ? 6 : 13)
        .frame(maxWidth: .infinity, minHeight: compact ? 44 : 52, alignment: .leading)
        .mobileCardSurface(selected: selected)
        .contentShape(Rectangle())
    }
}

/// Compact settings links keep their full text height, including the card padding.
struct MobileCompactRow: View {
    let title: MobileStringKey
    var value: String? = nil
    let symbol: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 10) {
            if typeSize.isAccessibilitySize {
                MobileText(title).font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Image(systemName: symbol).font(.system(size: 22, weight: .medium))
                    .foregroundStyle(MobilePalette.accent).accessibilityHidden(true)
                if let value { Text(verbatim: value).font(.subheadline.weight(.medium)) }
                else { MobileText(title).font(.subheadline.weight(.medium)) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 52)
        // Preserve the card's intrinsic height, not only the text drawn inside it.
        .fixedSize(horizontal: false, vertical: true)
        .mobileCardSurface()
        .contentShape(Rectangle())
    }
}

struct MobileStatusView: View {
    let key: MobileStringKey
    var failed = false
    var busy = false
    var accessibilityID: String?

    var body: some View {
        HStack(spacing: 8) {
            if busy { ProgressView().controlSize(.small).accessibilityHidden(true) }
            else { Circle().fill(failed ? Color.orange : MobilePalette.accent).frame(width: 7, height: 7) }
            MobileText(key).font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(accessibilityID ?? "authStatus")
    }
}

/// A selection requires a tap, not a touch-up after a drag within a wide row.
/// This leaves vertical scrolling to ScrollView and keeps the native Button action.
struct MobileSelectionButtonStyle: PrimitiveButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.45)
            .onTapGesture { if isEnabled { configuration.trigger() } }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if isEnabled { configuration.trigger() } }
    }
}
