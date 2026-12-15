import Foundation
import OSLog

struct CallSignalStatistics: Equatable, Sendable {
    static let activityThreshold: Float = 200 / 32_768
    private(set) var buffers = 0
    private(set) var samples = 0
    private(set) var activeBuffers = 0
    private(set) var peakPCM = 0

    mutating func observe(_ values: [Float]) {
        buffers += 1
        samples += values.count
        let peak = values.reduce(Float.zero) { maximum, sample in
            sample.isFinite ? max(maximum, abs(sample)) : maximum
        }
        if peak >= Self.activityThreshold { activeBuffers += 1 }
        peakPCM = max(peakPCM, Int((min(1, peak) * 32_768).rounded()))
    }

    var summary: String { "\(buffers):\(samples):\(activeBuffers):\(peakPCM)" }
}

struct CallAudioLaneStatistics: Equatable, Sendable {
    var input = CallSignalStatistics()
    var decoder = CallSignalStatistics()
    var mix = CallSignalStatistics()
    var submittedModelBuffers = 0
    var rejectedModelBuffers = 0
    var invalidDecoderBuffers = 0
    var droppedOriginalSamples = 0
    var droppedTranslationSamples = 0
    var deliveredOutputBuffers = 0
    var rejectedOutputBuffers = 0

    var summary: String {
        "input=\(input.summary) modelSubmitted=\(submittedModelBuffers) modelRejected=\(rejectedModelBuffers) "
        + "decoder=\(decoder.summary) decoderInvalid=\(invalidDecoderBuffers) mix=\(mix.summary) "
        + "delivered=\(deliveredOutputBuffers) outputRejected=\(rejectedOutputBuffers) "
        + "originalSamplesDropped=\(droppedOriginalSamples) translationSamplesDropped=\(droppedTranslationSamples)"
    }
}

struct CallAudioDiagnostics: Sendable {
    let outgoing: CallAudioLaneStatistics
    let incoming: CallAudioLaneStatistics
    let wasConnected: Bool
    let microphoneMuteCount: Int
    let volume: CallVolume

    static func log(audio: Self?, gateway: CallGatewayAudioStatistics?, outcome: MobileStringKey?) {
        let logger = Logger(subsystem: "pl.fielvio.phone", category: "call-audio-diagnostics")
        let result = outcome?.rawValue ?? "ended"
        if let audio {
            let original = Int((audio.volume.original * 100).rounded())
            let narrator = Int((audio.volume.lector * 100).rounded())
            logger.notice("call ended outcome=\(result, privacy: .public) connected=\(audio.wasConnected, privacy: .public) muteCount=\(audio.microphoneMuteCount, privacy: .public) original=\(original, privacy: .public) narrator=\(narrator, privacy: .public)")
            logger.notice("outgoing \(audio.outgoing.summary, privacy: .public)")
            logger.notice("incoming \(audio.incoming.summary, privacy: .public)")
        } else {
            logger.notice("call ended outcome=\(result, privacy: .public) audioNotStarted=true")
        }
        if let gateway {
            let writes = "queued=\(gateway.queuedFrames) written=\(gateway.writtenFrames) rejected=\(gateway.rejectedFrames) failed=\(gateway.failedWrites)"
            logger.notice("phoneToGateway \(writes, privacy: .public)")
            if let media = gateway.media {
                let delivery = "phoneFrames=\(media.phoneInputFrames) phoneActive=\(media.phoneInputActiveFrames) "
                    + "carrierFrames=\(media.carrierOutputFrames) carrierActive=\(media.carrierOutputActiveFrames) remoteFrames=\(media.carrierInputFrames)"
                logger.notice("gateway \(delivery, privacy: .public)")
            } else {
                logger.notice("gateway mediaCountersUnavailable=true")
            }
        }
    }
}

struct CallGatewayAudioStatistics: Sendable {
    var queuedFrames = 0
    var writtenFrames = 0
    var rejectedFrames = 0
    var failedWrites = 0
    var media: CallGatewayMediaCounters?
}
