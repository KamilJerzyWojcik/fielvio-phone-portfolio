import Foundation

/// Per-run readiness observations and bounded waiting shared by Live and Calls.
/// Provider identifiers and payload text are never retained in diagnostics.
@MainActor
final class LiveReadiness {
    enum Phase: String { case offer, ready }
    enum Source: String, CaseIterable { case sideband = "Sideband", dataChannel = "DataChannel" }
    enum Signal { case ready, created, closed, providerError, other, invalid }
    private enum Kind: String, CaseIterable {
        case started = "Started", updated = "Updated", created = "Created", closed = "Closed", error = "Error", other = "Other"
    }
    private struct WaitResult {
        let elapsedMilliseconds: Int
        let outcome: String
        let missingMask: Int
    }
    private let now: () -> TimeInterval
    private let sleep: (Duration) async throws -> Void
    private var offerAt: TimeInterval?, rtcAt: TimeInterval?, channelAt: TimeInterval?, providerAt: TimeInterval?
    private var results: [Phase: WaitResult] = [:]
    private var currentPhase: Phase?
    private var before: [Kind: Int] = [:], after: [Kind: Int] = [:]
    private var sourceBefore: [Source: Int] = [:], sourceAfter: [Source: Int] = [:]
    private var malformedBefore = 0, malformedAfter = 0
    private var activeDeadline: TimeInterval?
    private var lateObservations = 0
    private(set) var isClosing = false
    var rtcConnected: Bool { rtcAt != nil }
    var channelOpen: Bool { channelAt != nil }
    var providerStarted: Bool { providerAt != nil }

    init(now: (() -> TimeInterval)? = nil,
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        let clock = ContinuousClock(), origin = ContinuousClock.now
        self.now = now ?? {
            let elapsed = origin.duration(to: clock.now).components
            return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        }
        self.sleep = sleep
    }
    private func acceptedObservation() -> TimeInterval? {
        guard !isClosing else { return nil }
        let observed = now()
        if let activeDeadline, observed > activeDeadline {
            lateObservations = min(1_000_000, lateObservations + 1)
            return nil
        }
        return observed
    }
    func observeOffer() { if let observed = acceptedObservation(), offerAt == nil { offerAt = observed } }
    func observeConnection(_ connected: Bool) {
        guard let observed = acceptedObservation() else { return }
        if connected { if rtcAt == nil { rtcAt = observed } } else { rtcAt = nil }
    }
    func observeChannel(_ open: Bool) {
        guard let observed = acceptedObservation() else { return }
        if open { if channelAt == nil { channelAt = observed } } else { channelAt = nil }
    }
    func beginClosing() { isClosing = true }
    func observeMalformedPayload() {
        if isClosing { malformedAfter = min(1_000_000, malformedAfter + 1) }
        else { malformedBefore = min(1_000_000, malformedBefore + 1) }
    }
    @discardableResult
    func observePayload(_ payload: [String: JSONValue], source: Source) -> Signal {
        let kind: Kind
        switch payload["type"]?.string ?? payload["event"]?.string {
        case "session.started": kind = .started
        case "session.updated": kind = .updated
        case "session.created": kind = .created
        case "session.closed": kind = .closed
        case "error", "unsupported_delegation", "sideband.closed": kind = .error
        default: kind = .other
        }
        if isClosing {
            after[kind] = min(1_000_000, (after[kind] ?? 0) + 1)
            sourceAfter[source] = min(1_000_000, (sourceAfter[source] ?? 0) + 1)
        } else {
            before[kind] = min(1_000_000, (before[kind] ?? 0) + 1)
            sourceBefore[source] = min(1_000_000, (sourceBefore[source] ?? 0) + 1)
        }
        switch kind {
        case .started, .updated:
            // The pinned Codex parser requires session.id to be a string.
            // Nonempty is our defensive identifier check, not an ID comparison.
            guard let id = payload["session"]?.object?["id"]?.string, !id.isEmpty else {
                observeMalformedPayload(); return .invalid
            }
            if let observed = acceptedObservation(), providerAt == nil { providerAt = observed }
            return .ready
        case .created: return .created
        case .closed: return .closed
        case .error: return .providerError
        case .other: return .other
        }
    }
    private func missingMask(_ phase: Phase, by deadline: TimeInterval? = nil) -> Int {
        func missing(_ time: TimeInterval?) -> Bool {
            guard let time else { return true }
            return deadline.map { time > $0 } ?? false
        }
        if phase == .offer { return missing(offerAt) ? 1 : 0 }
        return (missing(rtcAt) ? 1 : 0) | (missing(channelAt) ? 2 : 0) | (missing(providerAt) ? 4 : 0)
    }
    private func readyAt(_ phase: Phase) -> TimeInterval? {
        if phase == .offer { return offerAt }
        guard let rtcAt, let channelAt, let providerAt else { return nil }
        return max(rtcAt, channelAt, providerAt)
    }
    private func timeoutCode(_ phase: Phase, by deadline: TimeInterval) -> String {
        if phase == .offer { return "RTC_OFFER_TIMEOUT" }
        switch missingMask(phase, by: deadline) {
        case 1: return "RTC_CONNECTION_TIMEOUT"
        case 2: return "RTC_CHANNEL_TIMEOUT"
        case 4: return "LIVE_PROVIDER_START_TIMEOUT"
        default: return "RTC_READY_TIMEOUT"
        }
    }
    func wait(for phase: Phase, failure: () -> String? = { nil }) async throws {
        guard results[phase] == nil else { throw RuntimeFailure(code: "LIVE_READINESS_ALREADY_WAITED") }
        currentPhase = phase
        let began = now()
        let deadline = began + 15
        activeDeadline = deadline
        var outcome = "failed", timedOut = false
        defer {
            activeDeadline = nil
            let milliseconds = (now() - began) * 1_000
            results[phase] = WaitResult(elapsedMilliseconds: milliseconds.isFinite ? Int(max(0, min(3_600_000, milliseconds.rounded()))) : 0,
                                       outcome: outcome, missingMask: missingMask(phase, by: timedOut ? deadline : nil))
        }
        do {
            while true {
                try Task.checkCancellation()
                if let code = failure() { throw RuntimeFailure(code: code) }
                guard !isClosing else { throw CancellationError() }
                // Recheck after every suspension, including the final interval.
                // A late callback cannot extend this phase's original deadline.
                if let observed = readyAt(phase), observed <= deadline { outcome = "ready"; return }
                let remaining = deadline - now()
                guard remaining > 0 else {
                    timedOut = true
                    throw RuntimeFailure(code: timeoutCode(phase, by: deadline))
                }
                try await sleep(.seconds(min(0.01, remaining)))
            }
        } catch {
            // The caller may still be unwinding a sibling startup task. Fence
            // observations now rather than wait for its asynchronous cleanup.
            beginClosing()
            outcome = error is CancellationError ? "cancelled" : (timedOut ? "timeout" : "failed")
            throw error
        }
    }
    var diagnosticSnapshot: [String: JSONValue] {
        var result: [String: JSONValue] = ["readinessPhase": .string(currentPhase?.rawValue ?? "not_started"),
            "readinessClosing": .bool(isClosing), "readinessBudgetMilliseconds": .number(15_000),
            "readinessObservationsAfterDeadline": .number(Double(lateObservations)),
            "readinessMalformedBeforeClosing": .number(Double(malformedBefore)),
            "readinessMalformedAfterClosing": .number(Double(malformedAfter))]
        for phase in [Phase.offer, .ready] {
            let prefix = phase == .offer ? "offer" : "ready"
            result[prefix + "WaitOutcome"] = .string(results[phase]?.outcome ?? (currentPhase == phase ? "pending" : "not_started"))
            if let record = results[phase] {
                result[prefix + "WaitElapsedMilliseconds"] = .number(Double(record.elapsedMilliseconds))
                result[prefix + "WaitMissingGateMask"] = .number(Double(record.missingMask))
            }
        }
        for kind in Kind.allCases {
            result["readiness" + kind.rawValue + "BeforeClosing"] = .number(Double(before[kind] ?? 0))
            result["readiness" + kind.rawValue + "AfterClosing"] = .number(Double(after[kind] ?? 0))
        }
        for source in Source.allCases {
            result["readiness" + source.rawValue + "BeforeClosing"] = .number(Double(sourceBefore[source] ?? 0))
            result["readiness" + source.rawValue + "AfterClosing"] = .number(Double(sourceAfter[source] ?? 0))
        }
        return result
    }
}
