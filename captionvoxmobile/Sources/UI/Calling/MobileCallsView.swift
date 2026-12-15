import SwiftUI
import UIKit

/// A presentation boundary; services, credentials and call lifecycle remain in the model.
@MainActor
protocol CallingScreenModel: ObservableObject {
    var phoneNumber: String { get }
    var devicePhoneNumber: String? { get }
    var contactName: String? { get }
    var sourceLanguage: String { get }
    var targetLanguage: String { get }
    var isConfigured: Bool { get }
    var serviceURL: String { get }
    var hasSavedAccessCode: Bool { get }
    var serviceBusy: Bool { get }
    var canConnectTelnyx: Bool { get }
    var outgoingPhoneNumber: String? { get }
    var telnyxPhoneNumbers: [String]? { get }
    var telnyxError: MobileStringKey? { get }
    var active: Bool { get }
    var blocksDialing: Bool { get }
    var canRetryCallCleanup: Bool { get }
    var canRetryCallStatus: Bool { get }
    var translationStatus: CallTranslationStatus { get }
    var audioInterrupted: Bool { get }
    var isMuted: Bool { get }
    var volume: CallVolume { get }
    var selectedContextID: UUID? { get }
    var contexts: CallContextStore { get }
    var elapsedSeconds: Int { get }
    var phaseKey: MobileStringKey { get }
    var errorKey: MobileStringKey? { get }
    func setDestination(number: String, displayName: String?)
    func setDevicePhoneNumber(_ number: String?)
    func selectSourceLanguage(_ value: String)
    func selectTargetLanguage(_ value: String)
    func configureService(url: String, accessCode: String)
    func cancelServiceSetup()
    func dismissCallError()
    func connectTelnyx()
    func selectTelnyxNumber(_ number: String)
    func disconnectTelnyx()
    func startCall()
    func endCall()
    func retryCallStatus()
    func retryTranslation()
    func retryAudio()
    func toggleMute()
    func setVolume(_ value: CallVolume)
    func selectContext(_ id: UUID?)
}

extension CallingScreenModel {
    var canRetryCallStatus: Bool { false }
    var translationStatus: CallTranslationStatus { .ready }
    var audioInterrupted: Bool { false }
    func retryCallStatus() {}
    func retryTranslation() {}
    func retryAudio() {}
}

struct MobileCallsView<Model: CallingScreenModel>: View {
    @ObservedObject var model: Model
    let languages: [LanguageRegistry.Language]
    var accountBusy: Bool
    var accountCheckBusy: Bool
    var accountError: MobileStringKey?
    var renewOpenAI: () -> Void
    @StateObject private var contacts: CallContactStore
    @ObservedObject private var contexts: CallContextStore
    @State private var showContacts = false
    @State private var showConnection = false
    @State private var startTelnyxOnOpen = false
    @State private var showConsent = false
    @State private var showCallNotice = false
    @State private var showVolume = false
    @State private var showContexts = false
    @State private var editingNumber = false
    @Environment(\.openURL) private var openURL
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(model: Model, languages: [LanguageRegistry.Language], contacts: CallContactStore? = nil,
         accountBusy: Bool, accountCheckBusy: Bool, accountError: MobileStringKey?, renewOpenAI: @escaping () -> Void) {
        self.model = model; self.languages = languages
        self.accountBusy = accountBusy; self.accountCheckBusy = accountCheckBusy
        self.accountError = accountError; self.renewOpenAI = renewOpenAI
        self.contexts = model.contexts
        _contacts = StateObject(wrappedValue: contacts ?? CallContactStore(allowedLanguageCodes: Set(languages.map(\.code))))
    }

    private var validDestination: Bool {
        CallPhoneNumber.normalized(model.phoneNumber) != nil && model.sourceLanguage != model.targetLanguage
            && languages.contains(where: { $0.code == model.sourceLanguage })
            && languages.contains(where: { $0.code == model.targetLanguage })
    }

    private var usesCallNoticeButton: Bool { textSize.isAccessibilitySize }

    private var dialError: MobileStringKey? {
        if model.blocksDialing { return model.errorKey ?? .callsClosureUnconfirmed }
        return accountError ?? model.errorKey
    }

    private var recovery: CallRecoveryAction? {
        dialError.flatMap(CallRecoveryAction.forMessage)
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = verticalSizeClass == .compact
            let compact = wide || geometry.size.height < 580 || textSize.isAccessibilitySize
            let onlyPhone = !model.active && editingNumber && (wide || geometry.size.height < 420)
            VStack(spacing: compact ? 8 : 16) {
                if model.active {
                    activeCall(wide: wide)
                        .frame(maxHeight: .infinity)
                } else {
                    dialForm(wide: wide, compact: compact, onlyPhone: onlyPhone)
                    Spacer(minLength: 0)
                }
                if !onlyPhone { bottomControls(compact: compact) }
            }
            .padding(.horizontal, compact ? 16 : 20)
            .padding(.top, compact ? 4 : 16)
            .padding(.bottom, compact ? 4 : 16)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .onChange(of: model.active) { _, active in
            if active { editingNumber = false }
        }
        .mobileTitle(.callsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showVolume = true } label: {
                    MobileIconLabel("speaker.wave.2")
                }
                .mobileAccessibilityLabel(.callsVolume)
                .accessibilityIdentifier("calls.volume.open")

            }
        }
        .fullScreenCover(isPresented: $showContacts) {
            MobileCallContactsView(store: contacts, languages: languages,
                                   sourceLanguage: model.sourceLanguage, targetLanguage: model.targetLanguage) { contact in
                model.setDestination(number: contact.phoneNumber, displayName: contact.displayName)
                // Select the pair without transient equality forcing the final target away.
                model.selectSourceLanguage(contact.sourceLanguage)
                model.selectTargetLanguage(contact.targetLanguage)
            }
        }
        .sheet(isPresented: $showContexts) {
            MobileCallContextsView(store: contexts, selectedID: model.selectedContextID, select: model.selectContext)
        }
        .fullScreenCover(isPresented: $showConnection) {
            MobileCallConnectionView(model: model)
                .onAppear {
                    if startTelnyxOnOpen && model.telnyxPhoneNumbers?.isEmpty != false { model.connectTelnyx() }
                    startTelnyxOnOpen = false
                }
        }
        .sheet(isPresented: $showVolume) { MobileCallVolumeView(model: model) }
        .alert(MobileLocalization.text(.callsConsentTitle, locale: locale), isPresented: $showConsent) {
            Button(role: .cancel) {} label: { MobileText(.cancel) }
            Button { if validDestination { model.startCall() } } label: { MobileText(.callsDial) }
                .disabled(accountCheckBusy || model.serviceBusy)
        } message: {
            let disclosure = MobileLocalization.text(.callsConsentBody, locale: locale)
            if contexts.context(with: model.selectedContextID) != nil {
                Text(verbatim: disclosure + "\n\n" + MobileLocalization.text(.callsContextSharing, locale: locale))
            } else { Text(verbatim: disclosure) }
        }
        .alert(MobileLocalization.text(.callsTitle, locale: locale), isPresented: $showCallNotice) {
            if let recovery, !accountBusy {
                Button { recover(recovery) } label: { MobileText(recovery.title) }
            }
            Button(role: .cancel) {} label: { MobileText(.callsDone) }
        } message: {
            if let dialError { MobileText(dialError) }
        }
    }

    private func bottomControls(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 8) {
            if !model.active && !usesCallNoticeButton { dialStatus(compact: compact) }
            HStack(spacing: 12) {
                if model.active {
                    callControls
                } else {
                    if usesCallNoticeButton, let dialError {
                        Button { showCallNotice = true } label: {
                            MobileIconLabel("exclamationmark.circle")
                        }
                        .buttonStyle(MobileActionStyle(prominent: false))
                        .frame(width: 68)
                        .mobileAccessibilityLabel(dialError)
                        .accessibilityIdentifier("calls.notice.open")
                    }
                    dialAction
                }
            }
        }
    }

    @ViewBuilder private var dialAction: some View {
        if accountBusy {
            MobileStatusView(key: .signingOut, busy: true)
        } else if model.canRetryCallCleanup {
            Button { model.endCall() } label: {
                if textSize.isAccessibilitySize { MobileIconLabel("arrow.clockwise") }
                else { MobileLabel(.callsRetryCleanup, systemImage: "arrow.clockwise") }
            }
            .buttonStyle(MobileActionStyle(prominent: false))
            .mobileAccessibilityLabel(.callsRetryCleanup)
            .accessibilityIdentifier("calls.retryCleanup")
        } else if model.canRetryCallStatus {
            Button(action: model.retryCallStatus) { callActionLabel(.callsCheckEnd, symbol: "arrow.clockwise") }
                .buttonStyle(MobileActionStyle(prominent: false))
                .mobileAccessibilityLabel(.callsCheckEnd)
                .accessibilityIdentifier("calls.checkEnd")
        } else if let recovery, !model.blocksDialing {
            Button { recover(recovery) } label: {
                if textSize.isAccessibilitySize { MobileIconLabel(recovery.symbol) }
                else { MobileLabel(recovery.title, systemImage: recovery.symbol) }
            }
            .buttonStyle(MobileActionStyle())
            .disabled(model.serviceBusy)
            .mobileAccessibilityLabel(recovery.title)
            .accessibilityIdentifier("calls.recover")
        } else {
            let title: MobileStringKey = model.isConfigured ? .callsDial : (model.canConnectTelnyx ? .callsConnectTelnyx : .callsSetUp)
            let symbol = model.isConfigured ? "phone.fill" : "phone.connection"
            Button {
                if !model.isConfigured {
                    startTelnyxOnOpen = model.canConnectTelnyx
                    showConnection = true
                } else {
                    showConsent = true
                }
            } label: {
                if textSize.isAccessibilitySize && model.isConfigured {
                    MobileIconLabel(symbol)
                } else {
                    MobileLabel(title, systemImage: symbol)
                }
            }
            .buttonStyle(MobileActionStyle())
            .disabled(accountCheckBusy || model.serviceBusy || (model.isConfigured && (model.blocksDialing || !validDestination)))
            .mobileAccessibilityLabel(title)
            .accessibilityIdentifier("calls.dial")
        }
    }

    private func recover(_ action: CallRecoveryAction) {
        switch action {
        case .microphoneSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) {
                openURL(url) { accepted in if accepted { model.dismissCallError() } }
            }
        case .openAI:
            renewOpenAI()
        case .callingService:
            startTelnyxOnOpen = false
            showConnection = true
        }
    }

    private func dialForm(wide: Bool, compact: Bool, onlyPhone: Bool) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: compact ? 8 : 16))
        return layout {
            VStack(spacing: compact ? 6 : 12) {
                destination(compact: compact, onlyPhone: onlyPhone)
                if wide && !onlyPhone { contextChoice(compact: compact) }
            }
            .frame(maxWidth: .infinity)
            if !onlyPhone {
                languagePair(compact: compact)
                    .frame(maxWidth: .infinity)
                if !wide { contextChoice(compact: compact) }
            }
        }
    }

    @ViewBuilder private func dialStatus(compact: Bool) -> some View {
        if let key = dialError {
            if model.blocksDialing && !model.canRetryCallCleanup {
                Button { showCallNotice = true } label: {
                    MobileLabel(key, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .mobileAccessibilityHint(.callsConnection)
                .accessibilityIdentifier("calls.error")
            } else {
                MobileText(key).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("calls.error")
            }
        } else if !model.isConfigured && !compact && !model.canConnectTelnyx {
            MobileText(.callsSetupHint).font(.footnote).foregroundStyle(.secondary)
        } else if [.callsEnded, .callsRemoteEnded, .callsCarrierLimit, .callsOfflineEnded, .callsReceiptExpired].contains(model.phaseKey) {
            MobileText(model.phaseKey).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("calls.phase")
        }
    }

    private func destination(compact: Bool, onlyPhone: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 16) {
            if !onlyPhone {
                Button { showContacts = true } label: {
                    HStack {
                        if compact, let name = model.contactName {
                            Label { Text(verbatim: name).font(.subheadline.weight(.semibold)).lineLimit(1) } icon: {
                                Image(systemName: "person.crop.circle")
                            }
                        } else {
                            MobileLabel(.callsChooseContact, systemImage: "person.crop.circle")
                                .font(compact ? .subheadline : .body)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("calls.contacts")
                Divider()
                if !compact, let name = model.contactName {
                    Text(verbatim: name).font(.headline).lineLimit(1).accessibilityIdentifier("calls.contactName")
                }
            }
            MobilePhoneNumberField(
                text: Binding(get: { model.phoneNumber }, set: { model.setDestination(number: $0, displayName: nil) }),
                id: "calls.number", showsLabel: !compact, compactEditing: compact,
                onFocusChange: { editingNumber = $0 }
            )
        }
        .padding(.horizontal, compact ? 12 : 18)
        .padding(.vertical, compact ? 4 : 12)
        .mobileCardSurface()
    }

    private func contextChoice(compact: Bool) -> some View {
        Button { showContexts = true } label: {
            MobileRow(title: .callsContext, value: contexts.context(with: model.selectedContextID)?.name
                ?? MobileLocalization.text(.callsContextUnset, locale: locale), symbol: "text.bubble",
                      horizontalValue: compact, compact: compact)
                .lineLimit(2)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("calls.context")
    }

    private func languagePair(compact: Bool) -> some View {
        VStack(spacing: compact ? 6 : 10) {
            NavigationLink {
                MobileChoiceList(title: .callsMyLanguage, listID: "calls.sourceList",
                    entries: languages.map { .init(id: $0.code, title: $0.nativeName) },
                    selected: model.sourceLanguage) { model.selectSourceLanguage($0) }
                    .background(MobilePalette.background.ignoresSafeArea())
            } label: {
                MobileRow(title: .callsMyLanguage, value: languageName(model.sourceLanguage),
                          symbol: compact ? nil : "person", compact: compact)
            }
            .buttonStyle(.plain).accessibilityIdentifier("calls.source")
            NavigationLink {
                MobileChoiceList(title: .callsTheirLanguage, listID: "calls.targetList",
                    entries: languages.filter { $0.code != model.sourceLanguage }.map { .init(id: $0.code, title: $0.nativeName) },
                    selected: model.targetLanguage) { model.selectTargetLanguage($0) }
                    .background(MobilePalette.background.ignoresSafeArea())
            } label: {
                MobileRow(title: .callsTheirLanguage, value: languageName(model.targetLanguage),
                          symbol: compact ? nil : "person.wave.2", compact: compact)
            }
            .buttonStyle(.plain).accessibilityIdentifier("calls.target")
        }
    }

    private func activeCall(wide: Bool) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 16))
        return layout {
            if !textSize.isAccessibilitySize {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: wide ? 44 : 64)).foregroundStyle(MobilePalette.accent).accessibilityHidden(true)
            }
            VStack(spacing: 4) {
                Text(verbatim: model.contactName ?? model.phoneNumber).font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center).lineLimit(2).accessibilityIdentifier("calls.activeContact")
                if model.contactName != nil { Text(verbatim: model.phoneNumber).foregroundStyle(.secondary).lineLimit(1) }
                Text(verbatim: "\(languageName(model.sourceLanguage)) ↔ \(languageName(model.targetLanguage))")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2).accessibilityIdentifier("calls.activeLanguages")
            }
            VStack(spacing: 4) {
                MobileText(model.phaseKey).font(.headline).accessibilityIdentifier("calls.phase")
                Text(verbatim: MobileLocalization.clock(model.elapsedSeconds))
                    .font(.title.monospacedDigit()).foregroundStyle(.secondary)
                    .mobileAccessibilityLabel(.callsElapsed)
                    .accessibilityValue(Text(verbatim: MobileLocalization.clock(model.elapsedSeconds)))
                    .accessibilityIdentifier("calls.elapsed")
                if let key = model.errorKey { MobileText(key).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("calls.error") }
                if model.phaseKey == .callsConnected {
                    if model.audioInterrupted {
                        callInterruption(.callsAudioInterrupted, action: .callsRetryAudio, perform: model.retryAudio)
                    } else {
                        switch model.translationStatus {
                        case .ready: EmptyView()
                        case .recovering:
                            MobileStatusView(key: .callsRecoveringTranslation, busy: true, accessibilityID: "calls.translationRecovery")
                        case .interrupted:
                            callInterruption(.callsTranslationInterrupted, action: .callsRetryTranslation, perform: model.retryTranslation)
                        }
                    }
                }
            }
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    private func callInterruption(_ title: MobileStringKey, action: MobileStringKey, perform: @escaping () -> Void) -> some View {
        VStack(spacing: 2) {
            MobileText(title).font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("calls.interruption")
            MobileHeaderAction(action, action: perform)
                .accessibilityIdentifier("calls.retryInterruption")
        }
    }

    @ViewBuilder private var callControls: some View {
        Button { model.toggleMute() } label: {
            callActionLabel(model.isMuted ? .callsUnmute : .callsMute, symbol: model.isMuted ? "mic.slash.fill" : "mic.fill")
        }.buttonStyle(MobileActionStyle(prominent: false))
            .mobileAccessibilityLabel(model.isMuted ? .callsUnmute : .callsMute)
            .accessibilityIdentifier("calls.mute")
            .accessibilityAddTraits(model.isMuted ? .isSelected : [])
        Button(role: .destructive) { model.endCall() } label: { callActionLabel(.callsHangUp, symbol: "phone.down.fill") }
            .buttonStyle(MobileActionStyle(prominent: false, destructive: true))
            .mobileAccessibilityLabel(.callsHangUp)
            .accessibilityIdentifier("calls.hangUp")
            .disabled(model.phaseKey == .callsEnding)
    }

    @ViewBuilder private func callActionLabel(_ title: MobileStringKey, symbol: String) -> some View {
        if textSize.isAccessibilitySize { MobileIconLabel(symbol) }
        else { MobileLabel(title, systemImage: symbol) }
    }

    private func languageName(_ code: String) -> String { languages.first(where: { $0.code == code })?.nativeName ?? code }
}
