import SwiftUI

struct MobilePrivacyView: View {
    @Environment(\.locale) private var locale
    private let sections: [(String, MobileStringKey, MobileStringKey)] = [
        ("calls", .privacyCallsTitle, .privacyCallsBody),
        ("local", .privacyLocalTitle, .privacyLocalBody),
        ("openai", .privacyOpenAITitle, .privacyOpenAIBody),
        ("control", .privacyControlTitle, .privacyControlBody),
        ("contact", .privacyContactTitle, .privacyContactBody),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                MobileText(.privacyUpdated).font(.footnote).foregroundStyle(.secondary)
                MobileText(.privacyIntro).font(.body)
                    .accessibilityIdentifier("privacyIntroduction")
                ForEach(sections, id: \.0) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        MobileText(section.1).font(.headline).accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("privacyHeading.\(section.0)")
                        MobileText(section.2).font(.body)
                            .accessibilityIdentifier("privacyBody.\(section.0)")
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Link(destination: URL(string: "https://fielviophone.fielvio.pl/\(MobileLocalization.languageCode(locale: locale))/privacy/")!) {
                        MobileLabel(.privacyWebsiteLink, systemImage: "arrow.up.right.square")
                            .frame(minHeight: 44, alignment: .leading)
                    }.accessibilityIdentifier("privacyWebsiteLink")
                    Link(destination: URL(string: "https://openai.com/policies/privacy-policy/")!) {
                        MobileLabel(.privacyOpenAILink, systemImage: "arrow.up.right.square")
                            .frame(minHeight: 44, alignment: .leading)
                    }.accessibilityIdentifier("privacyOpenAILink")
                    Link(destination: URL(string: "mailto:kamil.wojcik@fielvio.pl")!) {
                        MobileLabel(.privacyContactLink, systemImage: "envelope")
                            .frame(minHeight: 44, alignment: .leading)
                    }.accessibilityIdentifier("privacyContactLink")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(20)
            .textSelection(.enabled)
        }
        .accessibilityIdentifier("privacyPolicyDocument")
        .mobileTitle(.privacyPolicy)
    }
}
