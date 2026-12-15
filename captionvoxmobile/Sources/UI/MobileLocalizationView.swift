import SwiftUI

/// The product name is shared by every language.
enum MobileBrand {
    static let name = "FielvioPhone"
}

/// SwiftUI and measured UIKit text use the same selected-language resolver.
struct MobileText: View {
    let key: MobileStringKey
    @Environment(\.locale) private var locale

    init(_ key: MobileStringKey) { self.key = key }
    var body: some View { Text(verbatim: MobileLocalization.text(key, locale: locale)) }
}

struct MobileLabel: View {
    let key: MobileStringKey
    let systemImage: String

    init(_ key: MobileStringKey, systemImage: String) {
        self.key = key; self.systemImage = systemImage
    }
    var body: some View {
        Label { MobileText(key) } icon: { Image(systemName: systemImage) }
    }
}

private struct MobileLocalizedTitle: ViewModifier {
    let key: MobileStringKey
    @Environment(\.locale) private var locale
    func body(content: Content) -> some View {
        content.navigationTitle(Text(verbatim: MobileLocalization.text(key, locale: locale)))
    }
}

private struct MobileLocalizedAccessibility: ViewModifier {
    let key: MobileStringKey
    var hint = false
    @Environment(\.locale) private var locale
    func body(content: Content) -> some View {
        let text = Text(verbatim: MobileLocalization.text(key, locale: locale))
        if hint { content.accessibilityHint(text) }
        else { content.accessibilityLabel(text) }
    }
}

extension View {
    func mobileTitle(_ key: MobileStringKey) -> some View {
        modifier(MobileLocalizedTitle(key: key))
    }
    func mobileBrandTitle() -> some View {
        navigationTitle(Text(verbatim: MobileBrand.name))
    }
    func mobileAccessibilityLabel(_ key: MobileStringKey) -> some View {
        modifier(MobileLocalizedAccessibility(key: key))
    }
    func mobileAccessibilityHint(_ key: MobileStringKey) -> some View {
        modifier(MobileLocalizedAccessibility(key: key, hint: true))
    }
}
