import SwiftUI

enum MobileOnboardingState: Equatable {
    case login, checking, connectTelnyx, chooseNumber, retry, ready
}

@MainActor
protocol MobileScreenModel: ObservableObject {
    var signedIn: Bool { get }
    var onboarding: MobileOnboardingState { get }
    var loginBusy: Bool { get }
    var signOutBusy: Bool { get }
    var accountCheckBusy: Bool { get }
    var deviceCode: String? { get }
    var statusKey: MobileStringKey { get }
    var errorCode: String? { get }
    var languages: [LanguageRegistry.Language] { get }
    var voice: String { get }
    var voiceNames: [String] { get }
    func signIn()
    func completeLogin()
    func cancelLogin()
    func signOut()
    func selectVoice(_ value: String)
    func retryOnboarding()
}

extension MobileScreenModel {
    var onboarding: MobileOnboardingState { signedIn ? .ready : .login }
    var accountCheckBusy: Bool { false }
    func retryOnboarding() {}
}
