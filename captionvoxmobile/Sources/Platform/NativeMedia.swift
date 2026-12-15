import Foundation
#if canImport(CaptionVoxMobileCore)
import CaptionVoxMobileCore
#endif
#if canImport(CaptionVoxMedia)
import CaptionVoxMedia
#endif

private final class NativePCMOutputSink: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private let consume: @Sendable (Data) -> Void
    init(_ consume: @escaping @Sendable (Data) -> Void) { self.consume = consume }
    func receive(_ samples: UnsafePointer<Int16>?, count: UInt32) {
        guard let samples, count > 0, count <= 240 else { return }
        lock.withLock {
            guard active else { return }
            consume(Data(bytes: samples, count: Int(count) * MemoryLayout<Int16>.size))
        }
    }
    func stop() { lock.withLock { active = false } }
}

/// All PeerConnection operations run off the main thread. The Stop mute is atomic.
final class NativeMedia: @unchecked Sendable {
    static var isAvailable: Bool {
        #if canImport(CaptionVoxMedia)
        cv_media_abi_version() == 1
        #else
        false
        #endif
    }
    private let queue = DispatchQueue(label: "CaptionVoxMobile.media", qos: .userInitiated)
    private let lock = NSLock()
    private var handle: UnsafeMutableRawPointer?
    private let pcmOutput: NativePCMOutputSink?
    /// A non-nil sink selects a paced decoder with no AudioUnit/device output.
    /// Each call direction owns one instance; the existing default is unchanged.
    init(outputPCM: (@Sendable (Data) -> Void)? = nil) {
        pcmOutput = outputPCM.map(NativePCMOutputSink.init)
    }
    private var outputGate = MediaOutputGate()
    private var stopped: Bool { outputGate.isStopped }
    private var poller: DispatchSourceTimer?
    private var inputCapacity: UInt64 = 0
    private var maximumInputAgeMilliseconds: Double = 0
    private var startCommandNanoseconds: UInt64?
    private var lastCallbackNanoseconds: UInt64?
    private var inputStartedEventReceived = false
    private var inputRejection: InputRejectionDiagnostics?
    private let audioDiagnosticsEnabled = ProcessInfo.processInfo.arguments.contains("--cvx-audio-diagnostics")
    private var createdNanoseconds: UInt64?
    private var lastStatsNanoseconds: UInt64?
    private var lastOutputObservationNanoseconds: UInt64?
    private var outputActivity = OutputActivity()
    private var outputActivitySequence: UInt64 = 0
    private var totalCallbackCount: UInt64 = 0
    private var totalSampleCount: UInt64 = 0
    private var latestCallbackSampleCount: UInt64 = 0
    private var latestCallbackGapMilliseconds: Double?
    private var sourceTimeline = InputSourceTimeline()
    private var latestSourceTiming: InputSourceTiming?
    /// The first failure is preserved through Stop; reset only by a new peer.
    var lastInputRejection: InputRejectionDiagnostics? { lock.withLock { inputRejection } }
    var lastInputRejectionDetails: String? { lastInputRejection?.structuredString }
    func create(capacity: UInt32, maximumAge: Double, event: @escaping @Sendable ([String: JSONValue]) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in queue.async { [self] in
            #if canImport(CaptionVoxMedia)
            guard lock.withLock({ handle == nil }) else { continuation.resume(throwing: RuntimeFailure(code: "MEDIA_CREATE_FAILED")); return }
            let created: UnsafeMutableRawPointer?
            if let pcmOutput {
                created = cv_media_create_headless(capacity, maximumAge, { context, samples, count in
                    guard let context else { return }
                    Unmanaged<NativePCMOutputSink>.fromOpaque(context).takeUnretainedValue().receive(samples, count: count)
                }, Unmanaged.passUnretained(pcmOutput).toOpaque())
            } else { created = cv_media_create(capacity, maximumAge) }
            guard let made = created else { continuation.resume(throwing: RuntimeFailure(code: "MEDIA_CREATE_FAILED")); return }
            // A fresh ADM has gain zero. mute() is the irreversible Stop fence.
            lock.withLock {
                handle = made; outputGate.begin()
                inputCapacity = UInt64(capacity)
                maximumInputAgeMilliseconds = maximumAge * 1_000
                startCommandNanoseconds = nil; lastCallbackNanoseconds = nil
                inputStartedEventReceived = false; inputRejection = nil
                createdNanoseconds = DispatchTime.now().uptimeNanoseconds
                lastStatsNanoseconds = createdNanoseconds
                lastOutputObservationNanoseconds = nil
                outputActivity = OutputActivity(); outputActivitySequence = 0
                totalCallbackCount = 0; totalSampleCount = 0; latestCallbackSampleCount = 0
                latestCallbackGapMilliseconds = nil
                sourceTimeline = InputSourceTimeline(); latestSourceTiming = nil
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(15))
            timer.setEventHandler { [weak self] in
                guard let self, let h = self.lock.withLock({ self.handle }) else { return }
                for _ in 0..<128 {
                    guard let raw = cv_media_poll(h) else { break }
                    let text = String(cString: raw); cv_media_free(raw)
                    self.deliverNativeEvent(text, event: event)
                }
                if let observation = self.periodicInputStats() { event(observation) }
                if let activity = self.periodicOutputActivity() { event(activity) }
            }
            poller = timer; timer.resume(); continuation.resume()
            #else
            continuation.resume(throwing: RuntimeFailure(code: "MEDIA_UNAVAILABLE"))
            #endif
        } }
    }
    /// Poll delivery stays independent of native handle creation and audio I/O.
    func deliverNativeEvent(_ raw: String, event: @Sendable ([String: JSONValue]) -> Void) {
        let value: [String: JSONValue]
        do { value = try LiveControlEventDecoder.decode(raw, source: .nativeEnvelope) }
        catch {
            event(["type": .string("error"), "code": .string("RTC_NATIVE_EVENT_INVALID")])
            return
        }
        if value["type"]?.string == "input_started" {
            lock.withLock { inputStartedEventReceived = true }
        }
        event(value)
    }
    func command(_ values: [String: JSONValue]) async {
        await withCheckedContinuation { continuation in queue.async { [self] in
            #if canImport(CaptionVoxMedia)
            if let h = lock.withLock({ handle }), let data = try? JSONEncoder().encode(values), let text = String(data: data, encoding: .utf8) {
                text.withCString { cv_media_command(h, $0) }
                if values["command"]?.string == "start" {
                    lock.withLock { startCommandNanoseconds = DispatchTime.now().uptimeNanoseconds }
                }
            }
            #endif
            continuation.resume()
        } }
    }
    func append(_ samples: [Float], captureTimestampSeconds: Double? = nil) -> Bool {
        return lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            let gap = lastCallbackNanoseconds.map { Double(now - $0) / 1_000_000 }
            lastCallbackNanoseconds = now
            totalCallbackCount += 1; totalSampleCount += UInt64(samples.count)
            latestCallbackSampleCount = UInt64(samples.count); latestCallbackGapMilliseconds = gap
            let timing = sourceTimeline.observe(count: UInt64(samples.count), captureTimestampSeconds: captureTimestampSeconds)
            latestSourceTiming = timing
            #if canImport(CaptionVoxMedia)
            if !stopped, let handle,
               samples.withUnsafeBufferPointer({ cv_media_append(handle, $0.baseAddress, UInt32($0.count)) == 1 }) { return true }
            #endif
            // Only failed admission serializes a whitelisted numeric snapshot.
            // No PCM, provider events, transcripts or credentials are retained.
            if inputRejection == nil {
                inputRejection = InputRejectionDiagnostics(
                    countRequested: UInt64(samples.count), capacitySamples: inputCapacity,
                    maximumInputAgeMilliseconds: maximumInputAgeMilliseconds,
                    callbackGapMilliseconds: gap,
                    sinceStartCommandMilliseconds: startCommandNanoseconds.map { Double(now - $0) / 1_000_000 },
                    wrapperStopped: stopped, hasNativeHandle: handle != nil,
                    startCommandSent: startCommandNanoseconds != nil,
                    inputStartedEventReceived: inputStartedEventReceived,
                    containsNonFiniteSamples: !samples.allSatisfy(\.isFinite),
                    snapshot: inputSnapshotLocked(), sourceTiming: timing)
            }
            return false
        }
    }
    @MainActor func setOutputGain(_ value: Double) async {
        guard let request = lock.withLock({ outputGate.request(value) }) else { return }
        await withCheckedContinuation { continuation in queue.async { [self] in
            lock.withLock {
                #if canImport(CaptionVoxMedia)
                guard outputGate.accepts(request), let handle,
                      let data = try? JSONEncoder().encode(["command": JSONValue.string("gain"), "value": .number(request.value)]),
                      let text = String(data: data, encoding: .utf8) else { return }
                text.withCString { cv_media_command(handle, $0) }
                #endif
            }
            continuation.resume()
        } }
    }
    /// Runs off the realtime audio callback and independently of diagnostics.
    /// A native snapshot measures decoded output; provider turn completion does not.
    private func periodicOutputActivity() -> [String: JSONValue]? {
        lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            guard handle != nil,
                  lastOutputObservationNanoseconds.map({ now - $0 >= 100_000_000 }) ?? true else { return nil }
            lastOutputObservationNanoseconds = now
            var snapshot: NativeOutputActivitySnapshot?
            #if canImport(CaptionVoxMedia)
            if let handle, let raw = cv_media_snapshot(handle) {
                defer { cv_media_free(raw) }
                snapshot = try? JSONDecoder().decode(NativeOutputActivitySnapshot.self, from: Data(String(cString: raw).utf8))
            }
            #endif
            guard let active = outputActivity.observe(snapshot, stopped: stopped) else { return nil }
            outputActivitySequence &+= 1
            return ["type": .string("output.activity"), "active": .bool(active),
                    "sequence": .number(Double(outputActivitySequence))]
        }
    }
    /// Existing poller calls this on media.queue. Sampling is optional and
    /// opportunistic; no audio pacing or true queue-peak claim depends on it.
    private func periodicInputStats() -> [String: JSONValue]? {
        guard audioDiagnosticsEnabled else { return nil }
        let observation: InputStatsDiagnostics? = lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            guard handle != nil, let createdNanoseconds,
                  let lastStatsNanoseconds, now - lastStatsNanoseconds >= 500_000_000 else { return nil }
            self.lastStatsNanoseconds = now
            return InputStatsDiagnostics(totalCallbackCount: totalCallbackCount,
                totalSampleCount: totalSampleCount, latestCallbackSampleCount: latestCallbackSampleCount,
                capacitySamples: inputCapacity,
                elapsedSinceCreateMilliseconds: Double(now - createdNanoseconds) / 1_000_000,
                callbackGapMilliseconds: latestCallbackGapMilliseconds,
                lastCallbackAgeMilliseconds: lastCallbackNanoseconds.map { Double(now - $0) / 1_000_000 },
                wrapperStopped: stopped, startCommandSent: startCommandNanoseconds != nil,
                inputStartedEventReceived: inputStartedEventReceived,
                sourceTiming: latestSourceTiming, snapshot: inputSnapshotLocked())
        }
        return observation?.eventValues
    }
    /// Caller holds lock, preventing destruction of the native handle.
    private func inputSnapshotLocked() -> NativeInputSnapshot? {
        #if canImport(CaptionVoxMedia)
        guard let handle, let raw = cv_media_snapshot(handle) else { return nil }
        defer { cv_media_free(raw) }
        return try? JSONDecoder().decode(NativeInputSnapshot.self, from: Data(String(cString: raw).utf8))
        #else
        return nil
        #endif
    }
    func muteNow() {
        pcmOutput?.stop()
        lock.withLock {
            outputGate.stop()
            #if canImport(CaptionVoxMedia)
            if let handle { cv_media_mute(handle) }
            #endif
        }
    }
    func close() async {
        muteNow()
        await withCheckedContinuation { continuation in queue.async { [self] in
            poller?.cancel(); poller = nil
            #if canImport(CaptionVoxMedia)
            let old = lock.withLock { let x = handle; handle = nil; return x }
            if let old { cv_media_destroy(old) }
            #endif
            continuation.resume()
        } }
    }
    func drainedInput() async -> Bool {
        for _ in 0..<100 {
            let result: Bool? = await withCheckedContinuation { continuation in queue.async { [self] in
                #if canImport(CaptionVoxMedia)
                guard let h = lock.withLock({ handle }), let raw = cv_media_snapshot(h) else { continuation.resume(returning: nil); return }
                let data = Data(String(cString: raw).utf8); cv_media_free(raw)
                guard let value = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { continuation.resume(returning: nil); return }
                if value["input_stale"]?.boolean == true { continuation.resume(returning: nil); return }
                continuation.resume(returning: value["pending_input_samples"]?.integer == 0 && value["acceptedInputSamples"]?.integer == value["sentInputSamples"]?.integer)
                #else
                continuation.resume(returning: nil)
                #endif
            } }
            guard let result else { return false }
            if result { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
