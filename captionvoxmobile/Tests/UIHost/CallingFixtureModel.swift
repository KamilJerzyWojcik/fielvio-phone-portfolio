import SwiftUI

/// Test-only state. No production authentication, telephony or audio is linked here.
@MainActor
final class FixtureCallingModel: CallingScreenModel {
    @Published var phoneNumber = "+48600123456"
    @Published private(set) var devicePhoneNumber: String?
    @Published var contactName: String?
    @Published var sourceLanguage = "en"
    @Published var targetLanguage = "pl"
    @Published var isConfigured: Bool
    @Published var serviceURL = ""
    @Published var hasSavedAccessCode = false
    @Published var serviceBusy = false
    @Published private(set) var outgoingPhoneNumber: String?
    @Published private(set) var telnyxPhoneNumbers: [String]?
    @Published private(set) var telnyxError: MobileStringKey?
    var canConnectTelnyx: Bool { arguments.contains("--fixture-telnyx") }
    @Published var active = false
    @Published var blocksDialing = false
    var canRetryCallCleanup: Bool { false }
    @Published var isMuted = false
    @Published var volume: CallVolume = .standard
    @Published var selectedContextID: UUID?
    let contexts = CallContextStore(url: FileManager.default.temporaryDirectory
        .appendingPathComponent("calls-context-fixture-\(UUID().uuidString).json"))
    @Published var elapsedSeconds = 0
    @Published var phaseKey: MobileStringKey = .callsReady
    @Published var errorKey: MobileStringKey?
    @Published var translationStatus: CallTranslationStatus = .ready
    private let arguments = ProcessInfo.processInfo.arguments
    private var didFailSelection = false

    init() {
        isConfigured = arguments.contains("--fixture-calls-configured") || arguments.contains("--fixture-calls-active")
        if isConfigured {
            serviceURL = "https://calling.invalid"; hasSavedAccessCode = true
            if canConnectTelnyx { outgoingPhoneNumber = "+12025550110" }
        }
        if arguments.contains("--fixture-calls-active") { active = true; phaseKey = .callsConnected; elapsedSeconds = 83 }
        if arguments.contains("--fixture-translation-interrupted") { translationStatus = .interrupted }
        if arguments.contains("--fixture-translation-recovering") { translationStatus = .recovering }
        if arguments.contains("--fixture-calls-error") { errorKey = .callsConnectionFailed }
        if let index = arguments.firstIndex(of: "--fixture-call-failure"), arguments.indices.contains(index + 1) {
            errorKey = MobileErrorMessage.callKey(for: arguments[index + 1], fromGateway: false)
        }
        if arguments.contains("--fixture-calls-contact") { contactName = "Anna Kowalska" }
    }
    func setDestination(number: String, displayName: String?) {
        guard !active else { return }
        if number != phoneNumber && errorKey == .callsSameDeviceNotice { errorKey = nil }
        phoneNumber = number
        contactName = displayName
    }
    func setDevicePhoneNumber(_ number: String?) {
        if number != devicePhoneNumber && errorKey == .callsSameDeviceNotice { errorKey = nil }
        devicePhoneNumber = number
    }
    func selectSourceLanguage(_ value: String) {
        guard !active else { return }
        let old = sourceLanguage; sourceLanguage = value
        if targetLanguage == value { targetLanguage = old }
    }
    func selectTargetLanguage(_ value: String) { guard !active && value != sourceLanguage else { return }; targetLanguage = value }
    func configureService(url: String, accessCode: String) {
        guard CallServiceEndpoint.validate(url) != nil else { errorKey = .callsConnectionFailed; return }
        if arguments.contains("--fixture-calls-error") { errorKey = .callsConnectionFailed; return }
        serviceURL = url; hasSavedAccessCode = true; isConfigured = true; errorKey = nil
    }
    func cancelServiceSetup() {
        serviceBusy = false
        telnyxPhoneNumbers = nil
        telnyxError = nil
    }
    func dismissCallError() { if !active && !blocksDialing { errorKey = nil } }
    func connectTelnyx() {
        guard canConnectTelnyx, !active else { return }
        if arguments.contains("--fixture-telnyx-pending") {
            serviceBusy = true
            return
        }
        if arguments.contains("--fixture-telnyx-error") {
            telnyxError = .callsTelnyxConnectionFailed
            telnyxPhoneNumbers = nil
            return
        }
        telnyxError = nil
        if arguments.contains("--fixture-telnyx-empty") {
            telnyxPhoneNumbers = []
        } else if arguments.contains("--fixture-onboarding") {
            telnyxPhoneNumbers = ["+12025550110"]
        } else {
            telnyxPhoneNumbers = ["+12025550110", "+12025550111"]
        }
    }
    func selectTelnyxNumber(_ number: String) {
        guard !active, telnyxPhoneNumbers?.contains(number) == true else { return }
        if arguments.contains("--fixture-telnyx-confirm-error"), !didFailSelection {
            didFailSelection = true
            telnyxError = .networkError
            return
        }
        outgoingPhoneNumber = number
        telnyxPhoneNumbers = nil
        telnyxError = nil
        isConfigured = true
        errorKey = nil
    }
    func disconnectTelnyx() {
        guard !active else { return }
        outgoingPhoneNumber = nil
        telnyxPhoneNumbers = nil
        telnyxError = nil
        isConfigured = hasSavedAccessCode
    }
    func startCall() {
        guard isConfigured, !blocksDialing, let destination = CallPhoneNumber.normalized(phoneNumber) else { return }
        if destination == devicePhoneNumber {
            errorKey = .callsSameDeviceNotice
            return
        }
        selectedContextID = nil
        active = true
        elapsedSeconds = 83
        phaseKey = .callsConnected
    }
    func endCall() {
        active = false; isMuted = false
        blocksDialing = arguments.contains("--fixture-calls-unconfirmed")
        phaseKey = blocksDialing ? .callsFailed : .callsEnded
    }
    func toggleMute() { if active { isMuted.toggle() } }
    func retryTranslation() { if active { translationStatus = .ready } }
    func setVolume(_ value: CallVolume) { volume = value }
    func selectContext(_ id: UUID?) { if !active { selectedContextID = id } }

    static func contacts(languages: [LanguageRegistry.Language]) -> CallContactStore {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("calls-fixture-\(UUID().uuidString).json")
        let store = CallContactStore(allowedLanguageCodes: Set(languages.map(\.code)), url: path)
        if ProcessInfo.processInfo.arguments.contains("--fixture-many-contacts") {
            for index in 10..<30 {
                let contact = CallContact(firstName: "Contact \(index)", company: "Example Company",
                                          phoneNumber: "+120255501\(index)")
                precondition(store.save(contact), "Could not seed contact fixture")
            }
        }
        return store
    }
}
