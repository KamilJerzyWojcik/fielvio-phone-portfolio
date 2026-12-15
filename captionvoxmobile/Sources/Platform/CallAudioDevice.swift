import AVFoundation
import Foundation
import OSLog

@MainActor
protocol CallAudioIO: AnyObject, Sendable {
    func prepare() async throws
    func start(microphone: @escaping @Sendable ([Float]) -> Void,
               failure: @escaping @Sendable (String) -> Void) async throws
    nonisolated func play(_ pcm16LE24k: Data) -> Bool
    func setMuted(_ value: Bool)
    func setRinging(_ value: Bool)
    func setConversationEnabled(_ value: Bool)
    func muteNow()
    func stop() async throws
}
extension CallAudioIO {
    func setRinging(_ value: Bool) {}
    func setConversationEnabled(_ value: Bool) {}
}

/// AVFoundation lifecycle belongs to a separate serial actor. The facade's
/// synchronous gates never wait for hardware initialization or teardown.
@MainActor
final class CallAudioDevice: CallAudioIO {
    private nonisolated let playback = CallPCMPlaybackBuffer()
    private nonisolated let admission = CallAudioDeviceAdmission()
    private let engine: any CallAudioEngineLifecycle
    private var startup: Task<Void, Error>?
    private var closure: Task<Void, Error>?
    private var closureToken: UUID?
    private var muteRevision: UInt64 = 0

    init(engine: any CallAudioEngineLifecycle = SystemCallAudioEngine()) { self.engine = engine }

    func prepare() async throws {
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else { throw RuntimeFailure(code: "CALL_MICROPHONE_PERMISSION_DENIED") }
        try Task.checkCancellation()
    }
    func start(microphone: @escaping @Sendable ([Float]) -> Void,
               failure: @escaping @Sendable (String) -> Void) async throws {
        guard startup == nil, !admission.isStopped else { throw RuntimeFailure(code: "CALL_AUDIO_STATE_INVALID") }
        let engine = self.engine, playback = self.playback, admission = self.admission
        let start = Task {
            try Task.checkCancellation()
            try await engine.start(playback: playback,
                microphone: { samples in admission.perform(microphone: true) { microphone(samples) } },
                failure: { code in admission.perform(microphone: false) { failure(code) } })
            try Task.checkCancellation()
            guard !admission.isStopped else { throw CancellationError() }
        }
        startup = start
        try await withTaskCancellationHandler { try await start.value } onCancel: {
            admission.stop(); playback.stop(); start.cancel()
        }
    }
    nonisolated func play(_ pcm16LE24k: Data) -> Bool { playback.append(pcm16LE24k) }
    func setRinging(_ value: Bool) { playback.setRinging(value) }
    func setConversationEnabled(_ value: Bool) { playback.setConversationEnabled(value) }
    func setMuted(_ value: Bool) {
        admission.setMuted(value)
        muteRevision &+= 1
        let revision = muteRevision
        let engine = self.engine
        Task { await engine.setMuted(value, revision: revision) }
    }
    func muteNow() {
        admission.stop(); playback.stop(); startup?.cancel()
    }
    func stop() async throws {
        muteNow()
        if closure == nil {
            let startup = self.startup, engine = self.engine
            closureToken = UUID()
            closure = Task {
                _ = await startup?.result
                try await engine.stop()
            }
        }
        let token = closureToken
        do { try await closure?.value }
        catch {
            if closureToken == token { closure = nil; closureToken = nil }
            throw error
        }
    }
}

/// The hardware boundary is injectable for lifecycle tests without permission,
/// real microphone samples or a device. Implementations own their executor.
protocol CallAudioEngineLifecycle: Sendable {
    func start(playback: CallPCMPlaybackBuffer, microphone: @escaping @Sendable ([Float]) -> Void,
               failure: @escaping @Sendable (String) -> Void) async throws
    func setMuted(_ value: Bool, revision: UInt64) async
    func stop() async throws
}

private final class CallAudioDeviceAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false, muted = false
    var isStopped: Bool { lock.withLock { stopped } }
    func setMuted(_ value: Bool) { lock.withLock { muted = value } }
    func stop() { lock.withLock { stopped = true } }
    func perform(microphone: Bool, _ body: () -> Void) {
        lock.withLock {
            guard !stopped, !(microphone && muted) else { return }
            body()
        }
    }
}

/// The sole physical input/output owner. Constructing the engine lazily here
/// keeps even inputNode's blocking AudioUnit initialization off MainActor.
/// Both GPT Live peers remain headless; this output is the AEC reference.
private actor SystemCallAudioEngine: CallAudioEngineLifecycle {
    private var engine: AVAudioEngine?
    private var input: AVAudioInputNode?
    private var source: AVAudioSourceNode?
    private var observers: [NSObjectProtocol] = []
    private var tapped = false
    private var activated = false
    private var muted = false
    private var muteRevision: UInt64 = 0
    private var stopped = false

    private let logger = Logger(subsystem: "pl.fielvio.phone", category: "call-audio")

    func start(playback: CallPCMPlaybackBuffer, microphone: @escaping @Sendable ([Float]) -> Void,
               failure: @escaping @Sendable (String) -> Void) async throws {
        guard !stopped, self.engine == nil else { throw RuntimeFailure(code: "CALL_AUDIO_STATE_INVALID") }
        let engine = AVAudioEngine()
        self.engine = engine
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
        activated = true
        let input = engine.inputNode
        self.input = input
        try input.setVoiceProcessingEnabled(true)
        guard input.isVoiceProcessingEnabled else { throw RuntimeFailure(code: "CALL_ECHO_CANCELLATION_UNAVAILABLE") }
        input.isVoiceProcessingBypassed = false
        input.isVoiceProcessingInputMuted = muted

        var canRebuild = true
        while true {
            try Task.checkCancellation()
            let warmup = CallAudioWarmup(failure: failure)
            try startGraph(engine: engine, input: input, session: session, playback: playback,
                           microphone: microphone, failure: { warmup.report($0) })
            // Voice processing can change the I/O format just after start().
            // Keep carrier and model preparation behind the local warmup.
            try await Task.sleep(for: .milliseconds(350))
            do {
                try warmup.finish(isRunning: engine.isRunning)
                return
            } catch let error as RuntimeFailure where canRebuild && error.code == CallAudioWarmup.routeChanged {
                canRebuild = false
                logger.notice("Rebuilding audio graph after a configuration change during startup")
                removeGraph()
                // Keep the session and voice processing active. Rebuilding the
                // tap reads the new device format without toggling voice processing.
            } catch let error as RuntimeFailure {
                logger.error("Audio warmup failed: \(error.code, privacy: .public)")
                throw error
            }
        }
    }

    private func startGraph(engine: AVAudioEngine, input: AVAudioInputNode, session: AVAudioSession,
                            playback: CallPCMPlaybackBuffer, microphone: @escaping @Sendable ([Float]) -> Void,
                            failure: @escaping @Sendable (String) -> Void) throws {
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let mono24k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: mono24k) else {
            throw RuntimeFailure(code: "CALL_AUDIO_FORMAT_UNSUPPORTED")
        }
        let source = AVAudioSourceNode(format: mono24k) { _, _, frameCount, buffers in
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                guard let data = buffer.mData else { continue }
                playback.render(into: data.assumingMemoryBound(to: Float.self), count: Int(frameCount))
            }
            return noErr
        }
        self.source = source
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: mono24k)
        input.installTap(onBus: 0, bufferSize: 480, format: inputFormat) { buffer, _ in
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 24_000 / inputFormat.sampleRate)) + 64
            guard capacity <= 24_000,
                  let output = AVAudioPCMBuffer(pcmFormat: mono24k, frameCapacity: capacity) else {
                failure("CALL_MICROPHONE_BUFFER_FAILED"); return
            }
            var consumed = false
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, state in
                if consumed { state.pointee = .noDataNow; return nil }
                consumed = true; state.pointee = .haveData; return buffer
            }
            guard status != .error, conversionError == nil else { failure("CALL_MICROPHONE_CONVERSION_FAILED"); return }
            guard output.frameLength > 0, let samples = output.floatChannelData?[0] else { return }
            microphone(Array(UnsafeBufferPointer(start: samples, count: Int(output.frameLength))))
        }
        tapped = true
        observers = [
            NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { notification in
                guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      type == AVAudioSession.InterruptionType.began.rawValue else { return }
                failure("CALL_AUDIO_INTERRUPTED")
            },
            NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
                failure(CallAudioWarmup.routeChanged)
            },
            NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { _ in
                failure("CALL_AUDIO_INTERRUPTED")
            }
        ]
        engine.prepare()
        try engine.start()
    }

    func setMuted(_ value: Bool, revision: UInt64) {
        guard !stopped, revision > muteRevision else { return }
        muteRevision = revision
        muted = value
        if tapped { input?.isVoiceProcessingInputMuted = value }
    }
    private func removeGraph() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }; observers.removeAll()
        engine?.stop()
        if tapped { input?.removeTap(onBus: 0); tapped = false }
        if let source { engine?.detach(source); self.source = nil }
    }

    func stop() throws {
        stopped = true
        removeGraph()
        input = nil
        engine = nil
        if activated {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            activated = false
        }
    }
}

/// Separates notifications from the graph being prepared from failures of an
/// accepted graph. Notification callbacks never rebuild or tear down the engine.
final class CallAudioWarmup: @unchecked Sendable {
    static let routeChanged = "CALL_AUDIO_ROUTE_CHANGED"
    private let lock = NSLock()
    private let failure: @Sendable (String) -> Void
    private var ready = false
    private var startupFailure: String?

    init(failure: @escaping @Sendable (String) -> Void) {
        self.failure = failure
    }

    func report(_ code: String) {
        let shouldForward = lock.withLock {
            if ready { return true }
            if startupFailure == nil { startupFailure = code }
            return false
        }
        if shouldForward { failure(code) }
    }

    func finish(isRunning: Bool) throws {
        try lock.withLock {
            if let startupFailure { throw RuntimeFailure(code: startupFailure) }
            guard isRunning else { throw RuntimeFailure(code: Self.routeChanged) }
            ready = true
        }
    }
}
