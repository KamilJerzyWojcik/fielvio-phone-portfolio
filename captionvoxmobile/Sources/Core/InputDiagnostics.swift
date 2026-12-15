import Foundation

/// Only numeric/boolean fields from ApplicationADM::Snapshot are admitted.
/// Unknown fields are intentionally discarded, never retained as raw JSON.
public struct NativeInputSnapshot: Codable, Equatable, Sendable {
    public let acceptedInputSamples: UInt64?
    public let sentInputSamples: UInt64?
    public let pendingInputSamples: UInt64?
    public let inputStale: Bool?
    public let mediaPTSSamples: UInt64?
    public let inputSampleRate: UInt64?
    public let syntheticPaddingSamples: UInt64?
    public let latePacerFrames: UInt64?
    public let outputMuted: Bool?

    enum CodingKeys: String, CodingKey {
        case acceptedInputSamples, sentInputSamples
        case pendingInputSamples = "pending_input_samples"
        case inputStale = "input_stale"
        case mediaPTSSamples = "media_pts_samples"
        case inputSampleRate = "input_sample_rate"
        case syntheticPaddingSamples = "synthetic_padding_samples"
        case latePacerFrames = "late_pacer_frames"
        case outputMuted = "output_muted"
    }
}

public struct InputSourceTiming: Codable, Equatable, Sendable {
    public let sourcePTSSeconds: Double?
    public let previousSourceEndPTSSeconds: Double?
    public let deltaContinuitySeconds: Double?
    public let sourceDurationSeconds: Double
}

/// Source PTS describes media time, not when the callback happened to execute.
/// An unknown timestamp breaks continuity; do not report a false gap afterward.
public struct InputSourceTimeline: Sendable {
    private var previousEnd: Double?
    public init() {}
    public mutating func observe(count: UInt64, captureTimestampSeconds: Double?) -> InputSourceTiming {
        let pts = captureTimestampSeconds.flatMap { $0.isFinite ? $0 : nil }
        let duration = Double(count) / 24_000
        let previous = previousEnd
        let delta = pts.flatMap { current in previous.flatMap { end in
            let difference = current - end
            return difference.isFinite ? difference : nil
        } }
        previousEnd = pts.flatMap {
            let end = $0 + duration
            return end.isFinite ? end : nil
        }
        return InputSourceTiming(sourcePTSSeconds: pts, previousSourceEndPTSSeconds: previous,
                                 deltaContinuitySeconds: delta, sourceDurationSeconds: duration)
    }
}

/// Opportunistic observations on the media queue, never a realtime deadline or
/// a measurement of the true FIFO peak between observations.
public struct InputStatsDiagnostics: Codable, Equatable, Sendable {
    public let type: String
    public let totalCallbackCount: UInt64
    public let totalSampleCount: UInt64
    public let latestCallbackSampleCount: UInt64
    public let capacitySamples: UInt64
    public let elapsedSinceCreateMilliseconds: Double
    public let callbackGapMilliseconds: Double?
    public let lastCallbackAgeMilliseconds: Double?
    public let wrapperStopped: Bool
    public let startCommandSent: Bool
    public let inputStartedEventReceived: Bool
    public let sourceTiming: InputSourceTiming?
    public let snapshot: NativeInputSnapshot?

    public init(totalCallbackCount: UInt64, totalSampleCount: UInt64,
                latestCallbackSampleCount: UInt64, capacitySamples: UInt64,
                elapsedSinceCreateMilliseconds: Double, callbackGapMilliseconds: Double?,
                lastCallbackAgeMilliseconds: Double?, wrapperStopped: Bool,
                startCommandSent: Bool, inputStartedEventReceived: Bool,
                sourceTiming: InputSourceTiming?, snapshot: NativeInputSnapshot?) {
        type = "input.stats"; self.totalCallbackCount = totalCallbackCount
        self.totalSampleCount = totalSampleCount; self.latestCallbackSampleCount = latestCallbackSampleCount
        self.capacitySamples = capacitySamples
        self.elapsedSinceCreateMilliseconds = elapsedSinceCreateMilliseconds
        self.callbackGapMilliseconds = callbackGapMilliseconds
        self.lastCallbackAgeMilliseconds = lastCallbackAgeMilliseconds
        self.wrapperStopped = wrapperStopped; self.startCommandSent = startCommandSent
        self.inputStartedEventReceived = inputStartedEventReceived
        self.sourceTiming = sourceTiming; self.snapshot = snapshot
    }

    public var eventValues: [String: JSONValue]? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return try? JSONDecoder().decode([String: JSONValue].self, from: data)
    }
}

public enum InputRejectionClassification: String, Codable, Sendable {
    case wrapperStopped = "wrapper_stopped"
    case nativeHandleUnavailable = "native_handle_unavailable"
    case startNotRequested = "start_not_requested"
    case staleInput = "input_stale"
    case emptyCallback = "empty_callback"
    case oversizedCallback = "oversized_callback"
    case queueCapacityExceededObserved = "queue_capacity_exceeded_observed"
    case nonFiniteInput = "non_finite_input"
    case nativeRejectionUnclassified = "native_rejection_unclassified"
}

public enum InputRejectionCondition: String, Codable, Sendable {
    case wrapperStopped = "wrapper_stopped"
    case nativeHandleUnavailable = "native_handle_unavailable"
    case startNotRequested = "start_not_requested"
    case inputStartedEventNotObserved = "input_started_event_not_observed"
    case staleInput = "input_stale"
    case emptyCallback = "empty_callback"
    case oversizedCallback = "oversized_callback"
    case queueCapacityExceededObserved = "queue_capacity_exceeded_observed"
    case nonFiniteInput = "non_finite_input"
    case pacerNotObserved = "pacer_not_observed"
    case latePacerFramesObserved = "late_pacer_frames_observed"
    case callbackGapExceedsMaximumInputAge = "callback_gap_exceeds_maximum_input_age"
    case snapshotUnavailable = "snapshot_unavailable"
}

/// A post-rejection snapshot is concurrent with the native consumer. A queue
/// that has already drained cannot be reconstructed, nor does the snapshot
/// expose native enabled_/recording_. Preserve uncertainty rather than guess.
public struct InputRejectionDiagnostics: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let classification: InputRejectionClassification
    public let observedConditions: [InputRejectionCondition]
    public let countRequested: UInt64
    public let capacitySamples: UInt64
    public let sampleRate: Int
    public let maximumInputAgeMilliseconds: Double
    public let callbackGapMilliseconds: Double?
    public let sinceStartCommandMilliseconds: Double?
    public let wrapperStopped: Bool
    public let hasNativeHandle: Bool
    public let startCommandSent: Bool
    public let inputStartedEventReceived: Bool
    public let containsNonFiniteSamples: Bool
    public let sourcePTSSeconds: Double?
    public let previousSourceEndPTSSeconds: Double?
    public let deltaContinuitySeconds: Double?
    public let sourceDurationSeconds: Double
    public let snapshotTiming: String
    public let snapshot: NativeInputSnapshot?

    public init(countRequested: UInt64, capacitySamples: UInt64,
                maximumInputAgeMilliseconds: Double, callbackGapMilliseconds: Double?,
                sinceStartCommandMilliseconds: Double?, wrapperStopped: Bool,
                hasNativeHandle: Bool, startCommandSent: Bool,
                inputStartedEventReceived: Bool, containsNonFiniteSamples: Bool,
                snapshot: NativeInputSnapshot?, sourceTiming: InputSourceTiming? = nil) {
        schemaVersion = 1; self.countRequested = countRequested
        self.capacitySamples = capacitySamples; sampleRate = 24_000
        self.maximumInputAgeMilliseconds = maximumInputAgeMilliseconds
        self.callbackGapMilliseconds = callbackGapMilliseconds
        self.sinceStartCommandMilliseconds = sinceStartCommandMilliseconds
        self.wrapperStopped = wrapperStopped; self.hasNativeHandle = hasNativeHandle
        self.startCommandSent = startCommandSent
        self.inputStartedEventReceived = inputStartedEventReceived
        self.containsNonFiniteSamples = containsNonFiniteSamples
        sourcePTSSeconds = sourceTiming?.sourcePTSSeconds
        previousSourceEndPTSSeconds = sourceTiming?.previousSourceEndPTSSeconds
        deltaContinuitySeconds = sourceTiming?.deltaContinuitySeconds
        sourceDurationSeconds = Double(countRequested) / 24_000
        snapshotTiming = "after_rejection"; self.snapshot = snapshot

        let exceedsCapacity: Bool
        if let pending = snapshot?.pendingInputSamples {
            exceedsCapacity = pending > capacitySamples || countRequested > capacitySamples - min(pending, capacitySamples)
        } else { exceedsCapacity = false }
        var observations: [InputRejectionCondition] = []
        if wrapperStopped { observations.append(.wrapperStopped) }
        if !hasNativeHandle { observations.append(.nativeHandleUnavailable) }
        if !startCommandSent { observations.append(.startNotRequested) }
        if !inputStartedEventReceived { observations.append(.inputStartedEventNotObserved) }
        if snapshot?.inputStale == true { observations.append(.staleInput) }
        if countRequested == 0 { observations.append(.emptyCallback) }
        if countRequested > capacitySamples { observations.append(.oversizedCallback) }
        if exceedsCapacity { observations.append(.queueCapacityExceededObserved) }
        if containsNonFiniteSamples { observations.append(.nonFiniteInput) }
        if snapshot?.sentInputSamples == 0, snapshot?.mediaPTSSamples == 0,
           let pending = snapshot?.pendingInputSamples, pending > 0 {
            observations.append(.pacerNotObserved)
        }
        if let late = snapshot?.latePacerFrames, late > 0 { observations.append(.latePacerFramesObserved) }
        if let gap = callbackGapMilliseconds, gap > maximumInputAgeMilliseconds {
            observations.append(.callbackGapExceedsMaximumInputAge)
        }
        if snapshot == nil { observations.append(.snapshotUnavailable) }
        observedConditions = observations

        if wrapperStopped { classification = .wrapperStopped }
        else if !hasNativeHandle { classification = .nativeHandleUnavailable }
        else if !startCommandSent && !inputStartedEventReceived { classification = .startNotRequested }
        else if snapshot?.inputStale == true { classification = .staleInput }
        else if countRequested == 0 { classification = .emptyCallback }
        else if countRequested > capacitySamples { classification = .oversizedCallback }
        else if exceedsCapacity { classification = .queueCapacityExceededObserved }
        else if containsNonFiniteSamples { classification = .nonFiniteInput }
        else { classification = .nativeRejectionUnclassified }
    }

    public var structuredString: String? {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
