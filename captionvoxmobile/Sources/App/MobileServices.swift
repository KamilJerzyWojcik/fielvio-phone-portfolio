import Foundation
import AuthenticationServices
import UIKit

enum MobileAuthBrowserOutcome { case dismissed, failed }

@MainActor
protocol MobileAuthBrowser: AnyObject {
    func open(_ url: URL, completion: @escaping @MainActor (MobileAuthBrowserOutcome) -> Void) -> Bool
    func close()
}

@MainActor
private final class SystemAuthBrowser: NSObject, MobileAuthBrowser, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    func open(_ url: URL, completion: @escaping @MainActor (MobileAuthBrowserOutcome) -> Void) -> Bool {
        close()
        let browser = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { _, error in
            let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
            Task { @MainActor in completion(error == nil || cancelled ? .dismissed : .failed) }
        }
        browser.presentationContextProvider = self
        session = browser
        return browser.start()
    }
    func close() { let browser = session; session = nil; browser?.cancel() }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return ASPresentationAnchor() }
        return scene.windows.first(where: \.isKeyWindow) ?? ASPresentationAnchor(windowScene: scene)
    }
}

protocol MobileRuntime: AnyObject, Sendable {
    var events: AsyncStream<[String: JSONValue]> { get }
    func request(_ op: String, _ params: [String: JSONValue], timeout: UInt64) async throws -> [String: JSONValue]
}
extension MobileRuntime {
    func request(_ op: String, _ params: [String: JSONValue] = [:]) async throws -> [String: JSONValue] {
        try await request(op, params, timeout: 30)
    }
}
extension RuntimeClient: MobileRuntime {}

protocol MobileMedia: AnyObject, Sendable {
    var lastInputRejectionDetails: String? { get }
    func create(capacity: UInt32, maximumAge: Double, event: @escaping @Sendable ([String: JSONValue]) -> Void) async throws
    func command(_ values: [String: JSONValue]) async
    @MainActor func setOutputGain(_ value: Double) async
    func append(_ samples: [Float], captureTimestampSeconds: Double?) -> Bool
    func muteNow()
    func close() async
    func drainedInput() async -> Bool
}
extension NativeMedia: MobileMedia {}

protocol MobileCredentials {
    func load() throws -> ChatGPTCredentials?
    func save(_ credentials: ChatGPTCredentials) throws
    func clear() throws
}
extension CredentialStore: MobileCredentials {}

@MainActor
struct MobileServices {
    let runtime: any MobileRuntime
    let credentials: any MobileCredentials
    let runtimeAvailable: Bool
    let mediaAvailable: Bool
    let resources: () throws -> (LanguageRegistry, PromptCatalog)
    var authBrowser: any MobileAuthBrowser = SystemAuthBrowser()
    var waitForAuthConfirmation: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(30)) }

    static var calling: Self {
        Self(runtime: RuntimeClient(), credentials: CredentialStore(),
             runtimeAvailable: RuntimeClient.isAvailable, mediaAvailable: NativeMedia.isAvailable,
             resources: {
                 (try MobileResources.read("languages", as: LanguageRegistry.self),
                  try MobileResources.read("prompts", as: PromptCatalog.self))
             })
    }
}
