import SwiftUI

struct MobileFielvioBanner: View {
    private static let destination = URL(string: "https://fielvio.pl/")!

    var body: some View {
        Link(destination: Self.destination) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    MobileText(.fielvioContactInvitation)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: Self.destination.host() ?? Self.destination.absoluteString)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(MobilePalette.accent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "arrow.up.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(MobilePalette.accent)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .mobileCardSurface()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("fielvio.contact")
    }
}
