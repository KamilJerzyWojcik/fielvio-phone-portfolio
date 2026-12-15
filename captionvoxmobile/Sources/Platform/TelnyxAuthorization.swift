import AuthenticationServices
import CryptoKit
import Security
import UIKit

@MainActor
final class TelnyxAuthorization: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static let scheme = "fielvio-phone-telnyx"
    private var browser: ASWebAuthenticationSession?
    private var deadline: Task<Void, Never>?
    private var callback: (id: UUID, continuation: CheckedContinuation<URL, Error>)?

    nonisolated static func configuredEndpoint(in bundle: Bundle = .main) -> URL? {
        guard let value = bundle.object(forInfoDictionaryKey: "FielvioPhoneCallingURL") as? String else { return nil }
        return CallServiceEndpoint.validate(value)
    }

    func connect(to endpoint: URL) async throws -> [CallServiceConfiguration] {
        guard CallServiceEndpoint.validate(endpoint.absoluteString) != nil else {
            throw RuntimeFailure(code: "CALLS_CONFIGURATION_INVALID")
        }
        // The gateway uses the tag to select one of two fixed app callbacks.
        // The remaining 32 random bytes are still compared on return.
        let state = "fp_" + (try Self.randomToken())
        let verifier = try Self.randomToken()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var start = URLComponents(url: endpoint.appendingPathComponent("v1/calls/telnyx/authorize"), resolvingAgainstBaseURL: false)!
        start.queryItems = [.init(name: "state", value: state), .init(name: "code_challenge", value: challenge)]
        let callback = try await authenticate(at: start.url!)
        try Task.checkCancellation()
        let code = try Self.authorizationCode(in: callback, matching: state)
        return try await TelnyxSetupTransport().exchange(code: code, verifier: verifier, endpoint: endpoint)
    }

    nonisolated static func confirm(_ configuration: CallServiceConfiguration) async throws -> CallServiceConfiguration {
        try await TelnyxSetupTransport().confirm(configuration)
    }

    nonisolated static func renew(_ configuration: CallServiceConfiguration) async throws -> CallServiceConfiguration {
        try await TelnyxSetupTransport().renew(configuration)
    }

    nonisolated static func disconnect(_ configuration: CallServiceConfiguration) async throws {
        try await TelnyxSetupTransport().disconnect(configuration)
    }

    private func authenticate(at url: URL) async throws -> URL {
        let id = UUID()
        defer { browser = nil }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                callback = (id, continuation)
                let session = ASWebAuthenticationSession(url: url, callback: .customScheme(Self.scheme)) { [weak self] url, error in
                    Task { @MainActor in
                        if let url { self?.finish(.success(url), id: id) }
                        else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                            self?.finish(.failure(CancellationError()), id: id)
                        } else { self?.finish(.failure(RuntimeFailure(code: "CALLS_TELNYX_AUTH_FAILED")), id: id) }
                    }
                }
                session.presentationContextProvider = self
                browser = session
                guard session.start() else {
                    finish(.failure(RuntimeFailure(code: "CALLS_TELNYX_AUTH_START_FAILED")), id: id)
                    return
                }
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(120)) } catch { return }
                    self?.finish(.failure(RuntimeFailure(code: "CALLS_TELNYX_AUTH_TIMEOUT")), id: id, cancelBrowser: true)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(.failure(CancellationError()), id: id, cancelBrowser: true)
            }
        }
    }

    private func finish(_ result: Result<URL, Error>, id: UUID, cancelBrowser: Bool = false) {
        guard let pending = callback, pending.id == id else { return }
        callback = nil
        deadline?.cancel()
        deadline = nil
        if cancelBrowser { browser?.cancel() }
        pending.continuation.resume(with: result)
    }

    private static func authorizationCode(in callback: URL, matching state: String) throws -> String {
        guard let result = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              result.scheme == scheme, result.host == "oauth", result.path == "/callback",
              result.user == nil, result.password == nil, result.port == nil, result.fragment == nil,
              let items = result.queryItems,
              items.filter({ $0.name == "state" }).map(\.value) == [state] else {
            throw RuntimeFailure(code: "CALLS_TELNYX_CALLBACK_INVALID")
        }
        if items.filter({ $0.name == "error" }).map(\.value) == ["access_denied"],
           !items.contains(where: { $0.name == "code" }) { throw CancellationError() }
        guard !items.contains(where: { $0.name == "error" }),
              items.filter({ $0.name == "code" }).count == 1,
              let code = items.first(where: { $0.name == "code" })?.value,
              !code.isEmpty, code.utf8.count <= 2048 else {
            throw RuntimeFailure(code: "CALLS_TELNYX_CALLBACK_INVALID")
        }
        return code
    }

    private static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw RuntimeFailure(code: "CALLS_TELNYX_RANDOM_FAILED")
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) { return window }
        if let scene = scenes.first { return ASPresentationAnchor(windowScene: scene) }
        return ASPresentationAnchor()
    }
}

struct TelnyxSetupTransport {
    private struct Selection: Decodable {
        struct Number: Decodable {
            let number: String
            let accessCode: String?
            let expiresAt: Int64?
        }
        let numbers: [Number]
        let connectionToken: String?
        let selectionExpiresAt: Int64?
    }

    private struct ExchangeRequest: Encodable {
        let code: String
        let codeVerifier: String
        let version = 2
    }

    private struct SelectionRequest: Encodable { let number: String }

    private struct Connection: Decodable {
        let fromNumber: String
        let expiresAt: Int64
    }

    private struct ErrorResponse: Decodable { let error: String }

    private let send: (URLRequest) async throws -> (Data, URLResponse)

    init(send: @escaping (URLRequest) async throws -> (Data, URLResponse) = Self.sendRequest) {
        self.send = send
    }

    func exchange(code: String, verifier: String, endpoint: URL) async throws -> [CallServiceConfiguration] {
        let body = try JSONEncoder().encode(ExchangeRequest(code: code, codeVerifier: verifier))
        let data = try await request("exchange", method: "POST", endpoint: endpoint, body: body)
        let selection = try decode(Selection.self, from: data)
        let numbers = selection.numbers.map(\.number)
        guard !numbers.isEmpty else { return [] }
        guard numbers.count <= 50, Set(numbers).count == numbers.count,
              numbers.allSatisfy({ CallPhoneNumber.normalized($0) == $0 }) else {
            throw RuntimeFailure(code: "CALLS_TELNYX_RESPONSE_INVALID")
        }

        // The deployed gateway consumes the OAuth code once and replies with a signed v1 grant.
        if selection.connectionToken == nil, selection.selectionExpiresAt == nil {
            return try selection.numbers.map { try legacyChoice($0, endpoint: endpoint) }
        }
        guard selection.numbers.allSatisfy({ $0.accessCode == nil && $0.expiresAt == nil }),
              let token = selection.connectionToken, CallServiceConfiguration.isRenewableToken(token),
              let deadline = selection.selectionExpiresAt else {
            throw RuntimeFailure(code: "CALLS_TELNYX_RESPONSE_INVALID")
        }
        let expiry = try futureDate(deadline)
        return numbers.map {
            CallServiceConfiguration(baseURL: endpoint, accessCode: token, fromNumber: $0, selectionExpiresAt: expiry)
        }
    }

    private func legacyChoice(_ entry: Selection.Number, endpoint: URL) throws -> CallServiceConfiguration {
        guard let accessCode = entry.accessCode, let deadline = entry.expiresAt, (1...999_999_999_999).contains(deadline),
              accessCode.range(of: "\\Acvx1\\.\(deadline)\\.[A-Za-z0-9_-]{22}\\.[A-Za-z0-9_-]{43}\\z",
                               options: .regularExpression) != nil else {
            throw RuntimeFailure(code: "CALLS_TELNYX_RESPONSE_INVALID")
        }
        return CallServiceConfiguration(baseURL: endpoint, accessCode: accessCode, fromNumber: entry.number,
                                        expiresAt: try futureDate(deadline))
    }

    func confirm(_ configuration: CallServiceConfiguration) async throws -> CallServiceConfiguration {
        guard configuration.selectionExpiresAt != nil, let number = configuration.fromNumber else {
            throw RuntimeFailure(code: "CALLS_TELNYX_SELECTION_REJECTED")
        }
        let data = try await request("confirm", method: "POST", endpoint: configuration.baseURL,
                                     token: configuration.accessCode, body: JSONEncoder().encode(SelectionRequest(number: number)))
        return try activeConfiguration(from: data, matching: configuration)
    }

    func renew(_ configuration: CallServiceConfiguration) async throws -> CallServiceConfiguration {
        guard configuration.selectionExpiresAt == nil else {
            throw RuntimeFailure(code: "CALLS_TELNYX_SELECTION_REJECTED")
        }
        let data = try await request("renew", method: "POST", endpoint: configuration.baseURL,
                                     token: configuration.accessCode)
        return try activeConfiguration(from: data, matching: configuration)
    }

    func disconnect(_ configuration: CallServiceConfiguration) async throws {
        _ = try await request("connection", method: "DELETE", endpoint: configuration.baseURL,
                              token: configuration.accessCode, expectedStatus: 204)
    }

    private func activeConfiguration(from data: Data, matching configuration: CallServiceConfiguration) throws -> CallServiceConfiguration {
        let connection = try decode(Connection.self, from: data)
        guard connection.fromNumber == configuration.fromNumber,
              CallPhoneNumber.normalized(connection.fromNumber) == connection.fromNumber else {
            throw RuntimeFailure(code: "TELNYX_REAUTH_REQUIRED")
        }
        let expiry = try futureDate(connection.expiresAt)
        return CallServiceConfiguration(baseURL: configuration.baseURL, accessCode: configuration.accessCode,
                                        fromNumber: connection.fromNumber, expiresAt: expiry)
    }

    private func futureDate(_ timestamp: Int64) throws -> Date {
        let expiry = Date(timeIntervalSince1970: TimeInterval(timestamp))
        guard expiry > Date() else { throw RuntimeFailure(code: "TELNYX_REAUTH_REQUIRED") }
        return expiry
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard let decoded = try? JSONDecoder().decode(type, from: data) else {
            throw RuntimeFailure(code: "CALLS_TELNYX_RESPONSE_INVALID")
        }
        return decoded
    }

    private func request(_ action: String, method: String, endpoint: URL, token: String? = nil,
                         body: Data? = nil, expectedStatus: Int = 200) async throws -> Data {
        guard CallServiceEndpoint.validate(endpoint.absoluteString) != nil else {
            throw RuntimeFailure(code: "CALLS_CONFIGURATION_INVALID")
        }
        var request = URLRequest(url: endpoint.appendingPathComponent("v1/calls/telnyx/\(action)"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        if let token {
            guard CallServiceConfiguration.isRenewableToken(token) else {
                throw RuntimeFailure(code: "CALLS_ACCESS_REJECTED")
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await send(request)
        try Task.checkCancellation()
        guard let status = (response as? HTTPURLResponse)?.statusCode, data.count <= 32_768 else {
            throw RuntimeFailure(code: "CALLS_TELNYX_RESPONSE_INVALID")
        }
        switch status {
        case expectedStatus: return data
        case 401, 403: throw RuntimeFailure(code: "CALLS_ACCESS_REJECTED")
        case 409 where (try? decode(ErrorResponse.self, from: data).error) == "TELNYX_REAUTH_REQUIRED":
            throw RuntimeFailure(code: "TELNYX_REAUTH_REQUIRED")
        case 400 where action == "confirm":
            throw RuntimeFailure(code: "CALLS_TELNYX_SELECTION_REJECTED")
        case 400 where action == "exchange":
            throw RuntimeFailure(code: "CALLS_TELNYX_EXCHANGE_FAILED")
        default:
            throw RuntimeFailure(code: "CALLS_TELNYX_SERVICE_UNAVAILABLE")
        }
    }

    private static func sendRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let policy = URLSessionConfiguration.ephemeral
        policy.timeoutIntervalForResource = 25
        let session = URLSession(configuration: policy, delegate: CallRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await session.data(for: request)
    }
}
