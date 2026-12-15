import Foundation
import CryptoKit
import Security

final class CallRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

protocol CallGateway: AnyObject, Sendable {
    func connect(configuration: CallServiceConfiguration, destination: String, source: String, target: String,
                 onEvent: @escaping @Sendable (CallGatewayMessage) -> Void) async throws
    func sendMixedPCM(_ data: Data) async
    func stop() async -> Bool
    func restore(onEvent: @escaping @Sendable (CallGatewayMessage) -> Void) async throws -> Bool
    func release() async
    func audioDiagnosticSnapshot() async -> CallGatewayAudioStatistics?
}
extension CallGateway {
    func restore(onEvent: @escaping @Sendable (CallGatewayMessage) -> Void) async throws -> Bool { false }
    func release() async {}
    func audioDiagnosticSnapshot() async -> CallGatewayAudioStatistics? { nil }
}

struct CallRecoveryReceipt: Codable, Equatable, Sendable {
    let id: UUID
    let origin: URL
    let proof: String
    let startedAt: Date
    var negotiated = false
    var endRequested = false

    var identifier: String { id.uuidString.lowercased() }
    var hash: String {
        SHA256.hash(data: Data(proof.utf8)).map { byte in
            let digits = String(byte, radix: 16)
            return byte < 16 ? "0" + digits : digits
        }.joined()
    }

    static func create(origin: URL) throws -> Self {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let address = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, address)
        }
        guard status == errSecSuccess else { throw RuntimeFailure(code: "CALLS_RECOVERY_STORAGE_FAILED") }
        let proof = "fpc_" + Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return .init(id: UUID(), origin: origin, proof: proof, startedAt: .now)
    }

    var valid: Bool {
        CallServiceEndpoint.validate(origin.absoluteString) != nil
            && proof.range(of: "\\Afpc_[A-Za-z0-9_-]{43}\\z", options: .regularExpression) != nil
            && startedAt.timeIntervalSinceReferenceDate.isFinite
    }

    func request(ending: Bool = false, socket: Bool = false) -> URLRequest {
        var url = origin.appendingPathComponent("v1/calls/sessions/\(identifier)")
        if socket {
            url = url.appendingPathComponent("socket")
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            parts.scheme = "wss"
            url = parts.url!
        } else if ending {
            url = url.appendingPathComponent("end")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: socket ? 10 : 5)
        request.httpMethod = ending ? "POST" : "GET"
        request.setValue("Bearer " + proof, forHTTPHeaderField: "Authorization")
        return request
    }
}

protocol CallRecoveryStorage: Sendable {
    func load() throws -> CallRecoveryReceipt?
    func save(_ receipt: CallRecoveryReceipt) throws
    func clear(id: UUID) throws
}

struct CallRecoveryKeychain: CallRecoveryStorage {
    let account: String

    init(account: String = "active-call-recovery") { self.account = account }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "pl.fielvio.phone.calling",
         kSecAttrAccount as String: account]
    }

    func load() throws -> CallRecoveryReceipt? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let receipt = try? JSONDecoder().decode(CallRecoveryReceipt.self, from: data), receipt.valid else {
            throw RuntimeFailure(code: "CALLS_RECOVERY_STORAGE_FAILED")
        }
        return receipt
    }

    func save(_ receipt: CallRecoveryReceipt) throws {
        let data = try JSONEncoder().encode(receipt)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw RuntimeFailure(code: "CALLS_RECOVERY_STORAGE_FAILED") }
    }

    func clear(id: UUID) throws {
        guard let receipt = try load(), receipt.id == id else { return }
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw RuntimeFailure(code: "CALLS_RECOVERY_STORAGE_FAILED")
        }
    }
}

/// A single writer per wire connection. A replacement socket attaches to the original call ID.
actor CallGatewayTransport: CallGateway {
    private struct VerifiedConfiguration: Decodable {
        let configured: Bool
        let fromNumber: String?
    }

    private let session = URLSession(configuration: .ephemeral, delegate: CallRedirectPolicy(), delegateQueue: nil)
    private let statusSession: URLSession = {
        let policy = URLSessionConfiguration.ephemeral
        policy.timeoutIntervalForResource = 7
        return URLSession(configuration: policy, delegate: CallRedirectPolicy(), delegateQueue: nil)
    }()
    private let store: any CallRecoveryStorage
    private let sendHTTP: (@Sendable (URLRequest) async throws -> (Data, URLResponse))?
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var pongDeadline: Task<Void, Never>?
    private var monitoring: Task<Void, Never>?
    private var pending: [Data] = []
    private var pendingBytes = 0
    private var callback: (@Sendable (CallGatewayMessage) -> Void)?
    private var epoch = UUID()
    private var writerEpoch = UUID()
    private var connected = false
    private var answered = false
    private var attaching = false
    private var attachStartedAt: ContinuousClock.Instant?
    private var announcedRecovery = false
    private var waitingForGateway = false
    private var closing = false
    private var terminal = false
    private var startAttempted = false
    private var recovery: CallRecoveryReceipt?
    private var submittedEnd = false
    private var checkBeforeRetryingEnd = false
    private var lastEnd: CallGatewayEnd?
    private var termination: Bool?
    private var stopWaiters: [CheckedContinuation<Bool, Never>] = []
    private var stopDeadline: Task<Void, Never>?
    private var audioStatistics = CallGatewayAudioStatistics()

    init(store: any CallRecoveryStorage = CallRecoveryKeychain(),
         sendHTTP: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil) {
        self.store = store
        self.sendHTTP = sendHTTP
    }

    static func verify(_ configuration: CallServiceConfiguration) async throws {
        guard configuration.selectionExpiresAt == nil else { throw RuntimeFailure(code: "CALLS_ACCESS_REJECTED") }
        let policy = URLSessionConfiguration.ephemeral
        policy.timeoutIntervalForResource = 15
        let session = URLSession(configuration: policy, delegate: CallRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: configuration.baseURL.appendingPathComponent("v1/calls/config"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("Bearer " + configuration.accessCode, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        try validateConfiguration(data, status: (response as? HTTPURLResponse)?.statusCode, expectedNumber: configuration.fromNumber)
    }

    static func validateConfiguration(_ data: Data, status: Int?, expectedNumber: String?) throws {
        if status == 401 || status == 403 { throw RuntimeFailure(code: "CALLS_ACCESS_REJECTED") }
        guard status == 200,
              data.count <= 32_768,
              let configuration = try? JSONDecoder().decode(VerifiedConfiguration.self, from: data),
              configuration.configured else { throw RuntimeFailure(code: "CALLS_CONFIGURATION_REJECTED") }
        if let expectedNumber {
            guard let returnedNumber = configuration.fromNumber,
                  CallPhoneNumber.normalized(returnedNumber) == returnedNumber else {
                throw RuntimeFailure(code: "CALLS_CONFIGURATION_REJECTED")
            }
            guard returnedNumber == expectedNumber else { throw RuntimeFailure(code: "TELNYX_REAUTH_REQUIRED") }
        }
    }

    func connect(configuration: CallServiceConfiguration, destination: String, source: String, target: String,
                 onEvent: @escaping @Sendable (CallGatewayMessage) -> Void) async throws {
        guard !terminal else { throw RuntimeFailure(code: "CALLS_TRANSPORT_CLOSED") }
        guard configuration.isCurrent else { throw RuntimeFailure(code: "CALLS_ACCESS_REJECTED") }
        try Task.checkCancellation()
        guard socket == nil, try store.load() == nil else { throw RuntimeFailure(code: "CALLS_ALREADY_ACTIVE") }
        let receipt = try CallRecoveryReceipt.create(origin: configuration.baseURL)
        try store.save(receipt)
        recovery = receipt
        callback = onEvent
        termination = nil
        var url = URLComponents(url: configuration.baseURL.appendingPathComponent("v1/calls/socket"), resolvingAgainstBaseURL: false)!
        url.scheme = "wss"
        var request = URLRequest(url: url.url!)
        request.setValue("Bearer " + configuration.accessCode, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        let (ws, id) = openSocket(request)
        let start = try JSONSerialization.data(withJSONObject: ["type": "start", "requestID": receipt.identifier,
            "to": destination, "sourceLanguage": source, "targetLanguage": target, "recoveryTokenHash": receipt.hash])
        startAttempted = true
        do { try await ws.send(.string(String(decoding: start, as: UTF8.self))) }
        catch {
            if rejectUpgradeIfUnauthorized(ws, epoch: id) {
                throw RuntimeFailure(code: "CALLS_ACCESS_REJECTED")
            }
            socketLost(epoch: id)
        }
        guard !closing, !terminal else { throw CancellationError() }
    }

    func restore(onEvent: @escaping @Sendable (CallGatewayMessage) -> Void) async throws -> Bool {
        guard !terminal, socket == nil, recovery == nil, let receipt = try store.load() else { return false }
        recovery = receipt
        startAttempted = true
        closing = receipt.endRequested
        callback = onEvent
        announceRecovery()
        monitorRecovery()
        return true
    }

    func release() async {
        finishTransport(termination ?? !startAttempted)
    }

    private func openSocket(_ request: URLRequest) -> (URLSessionWebSocketTask, UUID) {
        let id = UUID()
        let ws = session.webSocketTask(with: request)
        ws.maximumMessageSize = 16_384
        epoch = id
        socket = ws
        ws.resume()
        reader = Task { [weak self] in await self?.read(ws, epoch: id) }
        return (ws, id)
    }

    private func read(_ ws: URLSessionWebSocketTask, epoch id: UUID) async {
        do {
            while !Task.isCancelled && epoch == id {
                let message = try await ws.receive()
                guard epoch == id else { return }
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: throw RuntimeFailure(code: "CALLS_PROTOCOL_INVALID")
                }
                var mediaCounters: CallGatewayMediaCounters?
                guard let event = CallGatewayMessage.decode(data, mediaCounters: &mediaCounters) else {
                    throw RuntimeFailure(code: "CALLS_PROTOCOL_INVALID")
                }
                if let mediaCounters { audioStatistics.media = mediaCounters }
                if receiveSocketEvent(event) { return }
            }
        } catch {
            if epoch == id && !Task.isCancelled {
                if rejectUpgradeIfUnauthorized(ws, epoch: id) { return }
                socketLost(epoch: id)
            }
        }
    }

    private func receiveSocketEvent(_ event: CallGatewayMessage) -> Bool {
        switch event {
        case .progress(let progress):
            if progress.recoverable { recordNegotiated() }
            attaching = false
            attachStartedAt = nil
            announcedRecovery = false
            waitingForGateway = false
            if recovery?.negotiated == true { startHeartbeat() }
            if progress.ending {
                closing = true
                if recovery?.endRequested == true { submittedEnd = true }
                monitorRecovery()
            }
            let safeState: CallGatewayState = answered && progress.state == .ringing ? .preparing : progress.state
            answered = answered || progress.answered
            connected = !closing && progress.mediaAvailable
            if !connected { clearPendingAudio() }
            if !closing || progress.ending {
                callback?(.progress(.init(state: safeState, answered: answered, mediaAvailable: connected,
                                          recoverable: progress.recoverable, ending: progress.ending)))
            }
            return false
        case .state(let state):
            if state == .preparing || state == .ringing || state == .connected { forgetUnnegotiatedRecovery() }
            if answered, state == .ringing || state == .preparing { return false }
            answered = answered || state == .connected
            connected = state == .connected && !closing
            if !closing { callback?(event) }
            return false
        case .ended(let end):
            receiveEnd(end)
            return true
        case .termination(let confirmed):
            if recovery?.negotiated == true {
                receiveEnd(.init(confirmed: confirmed))
                return true
            }
            forgetUnnegotiatedRecovery()
            callback?(event)
            finishTransport(confirmed)
            return true
        case .failure:
            if !closing { callback?(event) }
            if recovery?.negotiated == true {
                waitingForGateway = true
                connected = false
                clearPendingAudio()
                announceRecovery()
                monitorRecovery()
            }
            return false
        case .audio:
            if connected && !closing { callback?(event) }
            return false
        case .reconnecting:
            return false
        }
    }

    private func rejectUpgradeIfUnauthorized(_ ws: URLSessionWebSocketTask, epoch id: UUID) -> Bool {
        guard !attaching, recovery?.negotiated != true, Self.accessRejected(by: ws.response) else { return false }
        if epoch == id {
            let notify = callback
            // A rejected HTTP upgrade cannot have delivered the start frame.
            forgetUnnegotiatedRecovery()
            finishTransport(true)
            notify?(.failure("CALLS_ACCESS_REJECTED"))
        }
        return true
    }

    private static func accessRejected(by response: URLResponse?) -> Bool {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { return false }
        return status == 401 || status == 403
    }

    private func recordNegotiated() {
        guard var receipt = recovery, !receipt.negotiated else { return }
        receipt.negotiated = true
        recovery = receipt
        try? store.save(receipt)
    }

    private func forgetUnnegotiatedRecovery() {
        if recovery?.negotiated == false { forgetRecovery() }
    }

    private func forgetRecovery() {
        guard let receipt = recovery else { return }
        try? store.clear(id: receipt.id)
        recovery = nil
    }

    private func clearPendingAudio() {
        writerEpoch = UUID(); writer?.cancel(); writer = nil
        pending.removeAll(); pendingBytes = 0
    }

    private func detachSocket(code: URLSessionWebSocketTask.CloseCode) {
        let ws = socket
        socket = nil; epoch = UUID()
        connected = false; attaching = false; attachStartedAt = nil
        reader?.cancel(); reader = nil; heartbeat?.cancel(); heartbeat = nil
        pongDeadline?.cancel(); pongDeadline = nil
        clearPendingAudio()
        ws?.cancel(with: code, reason: nil)
    }

    private func socketLost(epoch id: UUID) {
        guard epoch == id, !terminal else { return }
        detachSocket(code: .goingAway)
        if recovery != nil {
            announceRecovery()
            monitorRecovery()
        } else if closing {
            finishTransport(false)
        } else {
            callback?(.failure("CALLS_CONNECTION_LOST"))
        }
    }

    private func announceRecovery() {
        guard !announcedRecovery, !closing else { return }
        announcedRecovery = true
        callback?(.reconnecting)
    }

    private func startHeartbeat() {
        guard heartbeat == nil, let ws = socket else { return }
        let id = epoch
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(10))
                    try Task.checkCancellation()
                    await self?.expectPong(ws, epoch: id)
                    try await ws.send(.string("{\"type\":\"heartbeat\"}"))
                } catch {
                    if !Task.isCancelled { await self?.socketLost(epoch: id) }
                    return
                }
            }
        }
    }

    private func expectPong(_ ws: URLSessionWebSocketTask, epoch id: UUID) {
        guard epoch == id, pongDeadline == nil else { return }
        pongDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            await self?.socketLost(epoch: id)
        }
        ws.sendPing { [weak self] error in
            Task { await self?.receivePong(failed: error != nil, epoch: id) }
        }
    }

    private func receivePong(failed: Bool, epoch id: UUID) {
        guard epoch == id else { return }
        pongDeadline?.cancel(); pongDeadline = nil
        if failed { socketLost(epoch: id) }
    }

    private func monitorRecovery() {
        guard monitoring == nil, recovery != nil, !terminal else { return }
        monitoring = Task { [weak self] in
            let started = ContinuousClock.now
            while !Task.isCancelled {
                guard await self?.refreshRecovery() == true else { return }
                let delay = started.duration(to: .now) < .seconds(60) ? 1 : 10
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    private func refreshRecovery() async -> Bool {
        guard let receipt = recovery, !terminal else { monitoring = nil; return false }
        if socket != nil, !attaching, !closing, !waitingForGateway {
            monitoring = nil
            return false
        }
        if let since = attachStartedAt, since.duration(to: .now) >= .seconds(10) {
            detachSocket(code: .goingAway)
        }
        let sendingEnd = receipt.endRequested && !submittedEnd && !checkBeforeRetryingEnd
            && (receipt.negotiated || socket == nil)
        checkBeforeRetryingEnd = sendingEnd
        do {
            let request = receipt.request(ending: sendingEnd)
            let (data, response): (Data, URLResponse)
            if let sendHTTP { (data, response) = try await sendHTTP(request) }
            else { (data, response) = try await statusSession.data(for: request) }
            guard !Task.isCancelled, !terminal, recovery?.id == receipt.id else { return false }
            guard data.count <= 16_384, let response = response as? HTTPURLResponse else { return true }
            if response.statusCode == 404 {
                handleMissingRecovery(data, receipt: receipt)
                return !terminal
            }
            guard response.statusCode == 200 else { return true }
            var mediaCounters: CallGatewayMediaCounters?
            switch CallGatewayMessage.decode(data, mediaCounters: &mediaCounters) {
            case .ended(let end):
                recordNegotiated()
                if let mediaCounters { audioStatistics.media = mediaCounters }
                if sendingEnd { submittedEnd = true }
                receiveEnd(end)
            case .progress(let progress) where progress.recoverable:
                recordNegotiated()
                if progress.ending {
                    _ = receiveSocketEvent(.progress(progress))
                } else if closing {
                    // A pending user End must be delivered before any audio can resume.
                    return true
                } else if socket == nil {
                    attaching = true
                    attachStartedAt = .now
                    _ = openSocket(receipt.request(socket: true))
                } else if waitingForGateway && !attaching {
                    waitingForGateway = false
                    _ = receiveSocketEvent(.progress(progress))
                }
            default: break
            }
        } catch {
            // GET and the addressed, idempotent End can be retried. Start never is.
        }
        return !terminal && recovery != nil
    }

    private func handleMissingRecovery(_ data: Data, receipt: CallRecoveryReceipt) {
        guard !receipt.negotiated,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return }
        if json["error"] == "NOT_FOUND" {
            // An old gateway has no recovery endpoint. Unknown setup was possible on that socket.
            forgetRecovery()
            callback?(.ended(.init(confirmed: false, failureCode: "CALLS_CONNECTION_LOST")))
            finishTransport(false)
        } else if json["error"] == "SESSION_NOT_FOUND", Date.now.timeIntervalSince(receipt.startedAt) >= 30 {
            // The initial socket's upgrade and start windows have both elapsed.
            receiveEnd(.init(confirmed: false, reason: "SETUP_FAILED", failureCode: "CALLS_CONNECTION_LOST", canRelease: true))
        }
    }

    private func receiveEnd(_ end: CallGatewayEnd, wireTerminal: Bool = true) {
        connected = false; closing = true
        if wireTerminal, recovery?.endRequested == true { submittedEnd = true }
        clearPendingAudio()
        let notify = end == lastEnd ? nil : callback
        lastEnd = end
        if end.confirmed || end.canRelease {
            forgetRecovery()
            finishTransport(end.confirmed)
            notify?(.ended(end))
        } else {
            notify?(.ended(end))
            if wireTerminal { detachSocket(code: .normalClosure) }
            resolveStop(false)
            monitorRecovery()
        }
    }

    func sendMixedPCM(_ data: Data) async {
        guard connected, !closing, socket != nil else { audioStatistics.rejectedFrames += 1; return }
        guard !data.isEmpty, data.count <= 9_600, data.count.isMultiple(of: 2) else {
            audioStatistics.rejectedFrames += 1
            return
        }
        while pendingBytes + data.count > 24_000, !pending.isEmpty {
            pendingBytes -= pending.removeFirst().count
            audioStatistics.rejectedFrames += 1
        }
        audioStatistics.queuedFrames += 1
        pending.append(data); pendingBytes += data.count
        if writer == nil {
            let id = writerEpoch
            writer = Task { [weak self] in await self?.drain(writerEpoch: id) }
        }
    }

    private func drain(writerEpoch id: UUID) async {
        defer { if writerEpoch == id { writer = nil } }
        while writerEpoch == id, !Task.isCancelled, connected, !pending.isEmpty, let ws = socket {
            let next = pending.removeFirst(); pendingBytes -= next.count
            do {
                let message = try JSONSerialization.data(withJSONObject: ["type": "audio", "payload": next.base64EncodedString()])
                try await ws.send(.string(String(decoding: message, as: UTF8.self)))
                if writerEpoch == id { audioStatistics.writtenFrames += 1 }
            } catch {
                if writerEpoch == id, !Task.isCancelled, !closing {
                    audioStatistics.failedWrites += 1
                    socketLost(epoch: epoch)
                }
                return
            }
        }
    }

    func audioDiagnosticSnapshot() async -> CallGatewayAudioStatistics? { audioStatistics }

    func stop() async -> Bool {
        if terminal { return termination ?? !startAttempted }
        if recovery == nil && socket == nil {
            finishTransport(!startAttempted)
            return !startAttempted
        }
        if let termination { return termination }
        if var receipt = recovery {
            receipt.endRequested = true
            recovery = receipt
            try? store.save(receipt)
        }
        connected = false
        clearPendingAudio()
        return await withCheckedContinuation { continuation in
            stopWaiters.append(continuation)
            guard stopDeadline == nil else { return }
            closing = true
            if recovery?.negotiated == true || socket == nil {
                monitorRecovery()
            } else if let ws = socket {
                let id = epoch
                Task { [weak self] in
                    do { try await ws.send(.string("{\"type\":\"stop\"}")) }
                    catch { await self?.socketLost(epoch: id) }
                }
            }
            stopDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                await self?.confirmationTimedOut()
            }
        }
    }

    private func confirmationTimedOut() {
        if recovery != nil {
            receiveEnd(.init(confirmed: false, reason: lastEnd?.reason, failureCode: lastEnd?.failureCode,
                             releaseAfterMs: lastEnd?.releaseAfterMs), wireTerminal: false)
        } else {
            finishTransport(false)
        }
    }

    private func finishTransport(_ confirmed: Bool) {
        terminal = true
        termination = confirmed
        callback = nil
        monitoring?.cancel(); monitoring = nil
        detachSocket(code: .normalClosure)
        session.invalidateAndCancel()
        statusSession.invalidateAndCancel()
        resolveStop(confirmed)
    }

    private func resolveStop(_ confirmed: Bool) {
        stopDeadline?.cancel(); stopDeadline = nil
        let waiters = stopWaiters; stopWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: confirmed) }
    }

    deinit {
        monitoring?.cancel(); heartbeat?.cancel(); pongDeadline?.cancel()
        session.invalidateAndCancel(); statusSession.invalidateAndCancel()
    }
}
