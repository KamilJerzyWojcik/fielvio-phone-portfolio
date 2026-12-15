import SwiftUI

struct MobileRootView<Model: MobileScreenModel, Calls: CallingScreenModel>: View {
    @ObservedObject var model: Model
    @ObservedObject var calls: Calls
    @Binding var language: String
    var callingContacts: CallContactStore? = nil
    @Environment(\.locale) private var locale

    var body: some View {
        Group {
            switch model.onboarding {
            case .login:
                MobileLoginView(model: model)
            case .checking, .retry:
                MobileOnboardingCheckView(
                    busy: model.onboarding == .checking,
                    error: model.errorCode != nil ? model.statusKey : calls.telnyxError ?? calls.errorKey ?? .networkError,
                    retry: model.retryOnboarding
                )
            case .connectTelnyx, .chooseNumber:
                if calls.canConnectTelnyx {
                    MobileCallingOnboardingView(model: calls, choosingNumber: model.onboarding == .chooseNumber)
                } else {
                    MobileCallConnectionView(model: calls, requiresSetup: true)
                }
            case .ready:
                NavigationStack {
                    MobileCallsView(model: calls, languages: model.languages, contacts: callingContacts,
                                    accountBusy: model.signOutBusy, accountCheckBusy: model.accountCheckBusy,
                                    accountError: model.errorCode.map { _ in model.statusKey },
                                    renewOpenAI: model.signOut)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                NavigationLink {
                                    MobilePhoneOptions(model: model, calls: calls, language: $language)
                                } label: { MobileIconLabel("gearshape") }
                                    .mobileAccessibilityLabel(.settings)
                                    .accessibilityIdentifier("phone.options")
                            }
                        }
                }
            }
        }
        .tint(MobilePalette.accent)
        .background(MobilePalette.background.ignoresSafeArea())
        .onChange(of: model.onboarding) { previous, next in
            if previous == .chooseNumber && next == .ready {
                AccessibilityNotification.Announcement(MobileLocalization.text(.onboardingNumberReady, locale: locale)).post()
            }
        }
    }
}

private struct MobilePhoneOptions<Model: MobileScreenModel, Calls: CallingScreenModel>: View {
    @ObservedObject var model: Model
    @ObservedObject var calls: Calls
    @Binding var language: String
    @State private var connection = false
    @State private var editDevicePhoneNumber = false

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                Button { connection = true } label: {
                    MobileRow(title: .callsConnection, value: calls.outgoingPhoneNumber, symbol: "phone.connection")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("calls.connection")
                .disabled(calls.active)
                Button { editDevicePhoneNumber = true } label: {
                    MobileRow(title: .callsDevicePhoneNumber, value: calls.devicePhoneNumber, symbol: "iphone")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("calls.deviceNumber.settings")
                .disabled(calls.active)
                NavigationLink {
                    MobileChoiceList(title: .voice, listID: "phone.voice.list",
                                     entries: model.voiceNames.map { .init(id: $0, title: $0.capitalized) },
                                     selected: model.voice, choose: model.selectVoice)
                } label: { MobileRow(title: .voice, value: model.voice.capitalized, symbol: "waveform") }
                    .buttonStyle(.plain)
                    .disabled(calls.active)
                NavigationLink {
                    MobileChoiceList(title: .uiLanguage, listID: "phone.language.list",
                                     entries: [.init(id: "", key: .automatic)] + model.languages.map { .init(id: $0.code, title: $0.nativeName) },
                                     selected: language) { language = $0 }
                } label: { MobileRow(title: .uiLanguage, symbol: "globe") }
                    .buttonStyle(.plain)
                NavigationLink {
                    MobilePrivacyView()
                } label: { MobileRow(title: .privacyPolicy, symbol: "hand.raised") }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("phone.privacy")

                MobileFielvioBanner()

                Button(role: .destructive, action: model.signOut) {
                    MobileText(.signOut)
                }
                .buttonStyle(MobileActionStyle(prominent: false, destructive: true))
                .disabled(model.signOutBusy)
                .accessibilityIdentifier("phone.signOut")
                if model.signOutBusy || model.errorCode != nil {
                    MobileStatusView(key: model.statusKey, failed: !model.signOutBusy, busy: model.signOutBusy)
                }
            }
            .frame(maxWidth: 720)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .mobileTitle(.settings)
        .navigationBarTitleDisplayMode(.inline)
        .background(MobilePalette.background.ignoresSafeArea())
        .fullScreenCover(isPresented: $connection) { MobileCallConnectionView(model: calls) }
        .fullScreenCover(isPresented: $editDevicePhoneNumber) {
            MobileDevicePhoneNumberEditor(draft: calls.devicePhoneNumber ?? "", save: calls.setDevicePhoneNumber)
        }
    }
}

private struct MobileDevicePhoneNumberEditor: View {
    @State var draft: String
    let save: (String?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            MobileSheetHeader(title: .callsDevicePhoneNumber) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { cancel; saveNumber }
                    VStack(alignment: .trailing, spacing: 4) { cancel; saveNumber }
                }
            }
            Form {
                Section {
                    MobilePhoneNumberField(text: $draft, id: "calls.deviceNumber.input", showsLabel: false)
                } footer: {
                    MobileText(.callsDevicePhoneNumberHint)
                }
            }
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .tint(MobilePalette.accent)
    }

    private var cancel: some View {
        MobileHeaderAction(.cancel) { dismiss() }
            .accessibilityIdentifier("calls.deviceNumber.cancel")
    }

    private var saveNumber: some View {
        MobileHeaderAction(.callsSave) {
            save(CallPhoneNumber.normalized(draft))
            dismiss()
        }
        .disabled(!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && CallPhoneNumber.normalized(draft) == nil)
        .accessibilityIdentifier("calls.deviceNumber.save")
    }
}
