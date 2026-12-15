import SwiftUI
import UIKit

@main
struct FielvioPhoneUITestHost: App {
    @StateObject private var model: FixtureScreenModel
    @StateObject private var calls: FixtureCallingModel
    @State private var callingContacts: CallContactStore?
    @State private var language = FixtureScreenModel.initialLanguage
    private let arguments = ProcessInfo.processInfo.arguments
    init() {
        let callingFixture = FixtureCallingModel()
        let fixture = FixtureScreenModel(onboardingCalls: arguments.contains("--fixture-onboarding") ? callingFixture : nil)
        _calls = StateObject(wrappedValue: callingFixture)
        _model = StateObject(wrappedValue: fixture)
        _callingContacts = State(initialValue: FixtureCallingModel.contacts(languages: fixture.languages))
        if let index = arguments.firstIndex(of: "--fixture-paste-phone"), arguments.indices.contains(index + 1) {
            UIPasteboard.general.string = arguments[index + 1]
        }
    }
    private var supportedCodes: Set<String> { Set(model.languages.map(\.code)) }
    private var languageChoice: Binding<String> {
        Binding(get: { MobileLanguagePreference.normalizedChoice(language, supportedCodes: supportedCodes) ?? language },
                set: { language = MobileLanguagePreference.normalizedChoice($0, supportedCodes: supportedCodes) ?? $0 })
    }
    var body: some Scene {
        WindowGroup {
            MobileRootView(model: model, calls: calls, language: languageChoice, callingContacts: callingContacts)
                .environment(\.locale, Locale(identifier: MobileLanguagePreference.localeIdentifier(
                    choice: language, preferredLanguages: FixtureScreenModel.preferredLanguages, supportedCodes: supportedCodes)))
                .onAppear { normalizeLanguage() }
                .onChange(of: language) { _, _ in normalizeLanguage() }
                .environment(\.dynamicTypeSize, fixtureTextSize)
                .environment(\._accessibilityReduceMotion, arguments.contains("--fixture-reduce-motion"))
                .preferredColorScheme(arguments.contains("--fixture-dark") ? .dark : .light)
                .modifier(FixtureBounds(compact: arguments.contains("--fixture-small")))
                .environment(\.openURL, OpenURLAction { url in
                    model.openedURL = url
                    return .handled
                })
                .alert("Opened URL", isPresented: Binding(get: { model.openedURL != nil }, set: { if !$0 { model.openedURL = nil } })) {
                    Button("OK") { model.openedURL = nil }
                } message: { Text(model.openedURL?.absoluteString ?? "") }
        }
    }
    private var fixtureTextSize: DynamicTypeSize {
        if arguments.contains("--fixture-large") { return .accessibility5 }
        guard let index = arguments.firstIndex(of: "--fixture-text-size"), arguments.indices.contains(index + 1) else { return .large }
        return arguments[index + 1] == "xxxLarge" ? .xxxLarge : .accessibility1
    }
    private func normalizeLanguage() {
        if let normalized = MobileLanguagePreference.normalizedChoice(language, supportedCodes: supportedCodes), normalized != language {
            language = normalized
        }
    }
}

private struct FixtureBounds: ViewModifier {
    let compact: Bool
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    func body(content: Content) -> some View {
        if compact {
            content.frame(maxWidth: verticalSizeClass == .compact ? 667 : 375,
                          maxHeight: verticalSizeClass == .compact ? 375 : 667).clipped()
                .accessibilityElement(children: .contain).accessibilityIdentifier("fixtureBounds")
        }
        else { content }
    }
}

// This target does not compile MobileModel, authentication, capture or native media.
@MainActor
final class FixtureScreenModel: MobileScreenModel {
    static var initialLanguage: String {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--fixture-language"), args.indices.contains(index + 1) else { return "pl" }
        return args[index + 1]
    }
    static var preferredLanguages: [String] {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--fixture-system-languages"), args.indices.contains(index + 1) else { return Locale.preferredLanguages }
        return args[index + 1].split(separator: ",").map(String.init)
    }

    @Published var signedIn = !ProcessInfo.processInfo.arguments.contains("--fixture-signed-out")
    @Published var loginBusy = false
    @Published var signOutBusy = false
    @Published var deviceCode: String?
    @Published var statusKey: MobileStringKey = .ready
    @Published var errorCode: String?
    @Published var openedURL: URL?
    @Published var voice = "sol"
    @Published private var onboardingCheckFailed = ProcessInfo.processInfo.arguments.contains("--fixture-onboarding-check-error")
    let voiceNames = ["juniper", "maple", "spruce", "ember", "vale", "breeze", "arbor", "sol", "cove"]
    let languages: [LanguageRegistry.Language]
    let onboardingCalls: FixtureCallingModel?

    init(onboardingCalls: FixtureCallingModel? = nil) {
        self.onboardingCalls = onboardingCalls
        let registry = try! MobileResources.read("languages", as: LanguageRegistry.self)
        languages = registry.languages
    }

    var onboarding: MobileOnboardingState {
        guard signedIn else { return .login }
        guard let calls = onboardingCalls else { return .ready }
        if onboardingCheckFailed { return .retry }
        if calls.isConfigured { return .ready }
        return calls.telnyxPhoneNumbers?.isEmpty == false ? .chooseNumber : .connectTelnyx
    }

    func retryOnboarding() { onboardingCheckFailed = false }
    func signIn() { deviceCode = "ABCD-EFGH"; loginBusy = false; errorCode = nil }
    func completeLogin() {
        if ProcessInfo.processInfo.arguments.contains("--fixture-auth-pending") {
            loginBusy = true; statusKey = .confirmingLogin
        } else { deviceCode = nil; signedIn = true; statusKey = .ready }
    }
    func cancelLogin() { deviceCode = nil; loginBusy = false }
    func signOut() { signedIn = false; deviceCode = nil }
    func selectVoice(_ value: String) { voice = value }
}
