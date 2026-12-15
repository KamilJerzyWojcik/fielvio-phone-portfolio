import SwiftUI

struct MobileLoginView<Model: MobileScreenModel>: View {
    @ObservedObject var model: Model
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var codeCopied = false

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > geometry.size.height
            let compact = geometry.size.height < 600 || typeSize.isAccessibilitySize
            let stagedCode = typeSize.isAccessibilitySize
            let activeCodeStage = stagedCode && model.deviceCode != nil && !model.loginBusy
            Group {
                if wide {
                    HStack(spacing: 32) {
                        VStack(alignment: .leading, spacing: 18) {
                            if !activeCodeStage { introduction(compact: compact) }
                            if model.deviceCode != nil && !model.loginBusy {
                                if stagedCode && codeCopied { codeInstructions }
                                else { codeCard }
                            }
                        }
                        authentication(includesCode: false, stagedCode: stagedCode, includesInstructions: !stagedCode)
                    }
                } else if activeCodeStage {
                    authentication(includesCode: true, stagedCode: true)
                } else {
                    VStack(spacing: typeSize.isAccessibilitySize ? 8 : (compact ? 18 : 32)) {
                        Spacer(minLength: 0)
                        introduction(compact: compact)
                        Spacer(minLength: 0)
                        authentication(includesCode: true, stagedCode: stagedCode)
                    }
                }
            }
            .padding(.horizontal, 26).padding(.vertical, compact ? 18 : 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .onChange(of: model.deviceCode) { _, _ in codeCopied = false }
    }

    private func introduction(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: typeSize.isAccessibilitySize ? 8 : (compact ? 12 : 20)) {
            if !typeSize.isAccessibilitySize && model.deviceCode == nil && !model.loginBusy {
                Image("BrandIcon").resizable().scaledToFit()
                    .frame(width: compact ? 62 : 84, height: compact ? 62 : 84)
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 16 : 22))
                    .accessibilityHidden(true)
            }
            if model.deviceCode == nil && !model.loginBusy && !typeSize.isAccessibilitySize {
                MobileOnboardingStepLabel(key: .onboardingChatGPTStep)
            }
            Text(verbatim: MobileBrand.name)
                .font(typeSize.isAccessibilitySize ? .headline : .largeTitle.bold()).accessibilityAddTraits(.isHeader)
            if model.deviceCode == nil && !model.loginBusy && model.errorCode == nil {
                MobileText(.welcomeDescription).font(.title3).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("welcomeDescription")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func authentication(includesCode: Bool, stagedCode: Bool, includesInstructions: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: typeSize.isAccessibilitySize ? 8 : 14) {
            if model.loginBusy {
                MobileStatusView(key: model.deviceCode == nil ? .loginPreparing : model.statusKey, busy: true)
            } else if model.deviceCode != nil {
                if includesCode && (!stagedCode || !codeCopied) { codeCard }
                if !stagedCode || codeCopied {
                    if includesInstructions { codeInstructions }
                    Button { model.completeLogin() } label: {
                        MobileText(.continueLogin).fixedSize(horizontal: false, vertical: true)
                    }
                        .buttonStyle(MobileActionStyle())
                        .accessibilityIdentifier("continueLoginButton")
                    if stagedCode {
                        Button { codeCopied = false } label: { MobileText(.previous) }
                            .font(.body).frame(minHeight: 44)
                            .accessibilityIdentifier("codeBackButton")
                    }
                }
            } else {
                Button { model.signIn() } label: {
                    MobileText(.signIn).fixedSize(horizontal: false, vertical: true)
                }
                    .buttonStyle(MobileActionStyle()).disabled(model.loginBusy)
                    .accessibilityIdentifier("loginButton")
            }
            if !model.loginBusy && model.errorCode != nil {
                MobileStatusView(key: model.statusKey, failed: true)
            }
            if model.loginBusy || model.deviceCode != nil {
                Button { model.cancelLogin() } label: { MobileText(.cancel) }
                    .font(.body).frame(minHeight: 44)
                    .accessibilityIdentifier("cancelLoginButton")
            } else {
                MobileText(.loginPrivacy).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("loginPrivacy")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var codeInstructions: some View {
        MobileText(.loginCodeInstructions).font(.body).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("loginCodeInstructions")
    }

    private var codeCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: model.deviceCode ?? "").font(.title2.monospaced().bold()).textSelection(.enabled)
                .accessibilityIdentifier("deviceCode")
            Button {
                UIPasteboard.general.string = model.deviceCode
                codeCopied = true
            } label: {
                MobileText(codeCopied ? .codeCopied : .copyCode)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(MobileActionStyle(prominent: false))
            .accessibilityIdentifier("copyCodeButton")
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
