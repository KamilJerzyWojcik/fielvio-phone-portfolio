import Foundation
#if canImport(CaptionVoxMobileCore)
import CaptionVoxMobileCore
#endif
#if canImport(CaptionVoxRuntime)
import CaptionVoxRuntime
#endif

/// Only in-memory JSON crosses the Rust ABI. Credentials are never logged.
actor RuntimeClient {
    static var isAvailable: Bool {
        #if canImport(CaptionVoxRuntime)
        cvx_runtime_abi_version() == 1
        #else
        false
        #endif
    }
    private var handle: UnsafeMutableRawPointer?
    private var poller: Task<Void, Never>?
    private var pending: [String: CheckedContinuation<[String: JSONValue], Error>] = [:]
    let events: AsyncStream<[String: JSONValue]>
    private let emitter: AsyncStream<[String: JSONValue]>.Continuation
    init() {
        var continuation: AsyncStream<[String: JSONValue]>.Continuation!
        events = AsyncStream(bufferingPolicy: .bufferingOldest(256)) { continuation = $0 }
        emitter = continuation
        #if canImport(CaptionVoxRuntime)
        if cvx_runtime_abi_version() == 1 { handle = cvx_runtime_create() }
        #endif
    }
    func request(_ op: String, _ params: [String: JSONValue] = [:], timeout: UInt64 = 30) async throws -> [String: JSONValue] {
        #if canImport(CaptionVoxRuntime)
        guard let handle else { throw RuntimeFailure(code: "RUNTIME_UNAVAILABLE") }
        let id = UUID().uuidString
        let request: [String: JSONValue] = ["id": .string(id), "op": .string(op), "params": .object(params)]
        let data = try JSONEncoder().encode(request)
        guard let text = String(data: data, encoding: .utf8) else { throw RuntimeFailure(code: "INVALID_REQUEST") }
        if poller == nil { poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }; await self.drain()
                try? await Task.sleep(for: .milliseconds(15))
            }
        } }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                let accepted = text.withCString { cvx_runtime_submit(handle, $0) }
                if accepted != 0 { pending.removeValue(forKey: id)?.resume(throwing: RuntimeFailure(code: "REQUEST_REJECTED")); return }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    await self?.cancelRequest(id, code: "REQUEST_TIMEOUT")
                }
            }
        } onCancel: { Task { await self.cancelRequest(id, code: "CANCELLED") } }
        #else
        throw RuntimeFailure(code: "RUNTIME_UNAVAILABLE")
        #endif
    }
    private func cancelRequest(_ id: String, code: String) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        #if canImport(CaptionVoxRuntime)
        if let handle, let data = try? JSONEncoder().encode(["id": JSONValue.string(UUID().uuidString), "op": .string("cancel"), "params": .object(["id": .string(id)])]), let value = String(data: data, encoding: .utf8) {
            _ = value.withCString { cvx_runtime_submit(handle, $0) }
        }
        #endif
        continuation.resume(throwing: RuntimeFailure(code: code))
    }
    private func drain() {
        #if canImport(CaptionVoxRuntime)
        guard let handle else { return }
        for _ in 0..<128 {
            guard let pointer = cvx_runtime_poll(handle) else { break }
            let text = String(cString: pointer); cvx_runtime_string_free(pointer)
            guard let reply = try? JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)) else { continue }
            if let id = reply["id"]?.string {
                guard let waiter = pending.removeValue(forKey: id) else { continue }
                if reply["ok"]?.boolean == true { waiter.resume(returning: reply["result"]?.object ?? [:]) }
                else { waiter.resume(throwing: RuntimeFailure(code: reply["error"]?.object?["code"]?.string ?? "RUNTIME_ERROR")) }
            } else {
                if case .dropped = emitter.yield(reply) {
                    // Termination, unlike a further yield into a full buffer, cannot be lost.
                    emitter.finish()
                    break
                }
            }
        }
        #endif
    }
    func shutdown() {
        poller?.cancel(); poller = nil
        for waiter in pending.values { waiter.resume(throwing: CancellationError()) }; pending.removeAll()
        #if canImport(CaptionVoxRuntime)
        if let handle { cvx_runtime_destroy(handle) }; handle = nil
        #endif
        emitter.finish()
    }
}
