import XCTest
@testable import FielvioPhone

final class CallAudioRoutingTests: XCTestCase {
    func testTerminalMediaCountersAreOptionalAndRejectImpossibleValues() throws {
        var counters: CallGatewayMediaCounters?
        let valid = Data(#"{"type":"state","state":"ended","terminationConfirmed":true,"mediaDiagnostics":{"phoneInputFrames":10,"phoneInputActiveFrames":2,"carrierOutputFrames":5,"carrierOutputActiveFrames":1,"carrierInputFrames":6,"payload":"ignored"}}"#.utf8)
        XCTAssertEqual(CallGatewayMessage.decode(valid, mediaCounters: &counters), .termination(confirmed: true))
        let statistics = try XCTUnwrap(counters)
        XCTAssertEqual(statistics.phoneInputFrames, 10)
        XCTAssertEqual(statistics.phoneInputActiveFrames, 2)
        XCTAssertEqual(statistics.carrierOutputFrames, 5)
        XCTAssertEqual(statistics.carrierOutputActiveFrames, 1)
        XCTAssertEqual(statistics.carrierInputFrames, 6)

        let malformed = Data(String(decoding: valid, as: UTF8.self).replacingOccurrences(of: #""phoneInputActiveFrames":2"#, with: #""phoneInputActiveFrames":11"#).utf8)
        XCTAssertEqual(CallGatewayMessage.decode(malformed, mediaCounters: &counters), .termination(confirmed: true))
        XCTAssertNil(counters)
        let legacy = Data(#"{"type":"state","state":"ended","terminationConfirmed":true,"mediaDiagnostics":{"reorderHighWater":4}}"#.utf8)
        XCTAssertEqual(CallGatewayMessage.decode(legacy, mediaCounters: &counters), .termination(confirmed: true))
        XCTAssertNil(counters)
    }

    func testAnswerMuteAndTerminalStopGateEachDirection() {
        let gate = CallAudioAdmission()
        var microphone = 0, incoming = 0, outgoing = 0
        let input: () -> [Float]? = { [0.25] }
        let translation = Data([0, 32])
        XCTAssertTrue(gate.acceptInput(.outgoing, samples: input) { _ in microphone += 1; return true })
        XCTAssertEqual(microphone, 0)
        gate.setConnected(true)
        XCTAssertTrue(gate.acceptInput(.outgoing, samples: input) { _ in microphone += 1; return true })
        XCTAssertTrue(gate.acceptTranslation(.outgoing, pcm: translation))
        XCTAssertTrue(gate.deliverOutput(.outgoing) { _ in outgoing += 1; return true })
        gate.setMuted(true)
        XCTAssertTrue(gate.acceptInput(.outgoing, samples: input) { _ in microphone += 1; return true })
        XCTAssertTrue(gate.acceptTranslation(.outgoing, pcm: translation))
        XCTAssertTrue(gate.deliverOutput(.outgoing) { _ in outgoing += 1; return true })
        XCTAssertTrue(gate.acceptInput(.incoming, samples: input) { _ in incoming += 1; return true })
        XCTAssertTrue(gate.acceptTranslation(.incoming, pcm: translation))
        XCTAssertTrue(gate.deliverOutput(.incoming) { _ in incoming += 1; return true })
        XCTAssertEqual(microphone, 1); XCTAssertEqual(outgoing, 1); XCTAssertEqual(incoming, 2)
        gate.stop(); gate.setConnected(true); gate.setMuted(false)
        for direction in CallAudioAdmission.Direction.allCases {
            XCTAssertTrue(gate.acceptInput(direction, samples: input) { _ in XCTFail("Late input after stop"); return false })
            XCTAssertTrue(gate.acceptTranslation(direction, pcm: translation))
            XCTAssertTrue(gate.deliverOutput(direction) { _ in XCTFail("Late output after stop"); return false })
        }
    }

    func testOriginalOverrunKeepsOnlyTheMostRecentAudio() {
        let gate = CallAudioAdmission()
        gate.setConnected(true)
        let old = [Float](repeating: -0.75, count: 4_000)
        let latest = [Float](repeating: 0.5, count: 4_800)
        XCTAssertTrue(gate.acceptInput(.outgoing, samples: { old }) { _ in true })
        XCTAssertTrue(gate.acceptInput(.outgoing, samples: { latest }) { _ in true })
        var mixed: Data?
        XCTAssertTrue(gate.deliverOutput(.outgoing) { mixed = $0; return true })
        XCTAssertEqual(mixed.flatMap { CallPCM.samples($0) }?.first ?? 0, 0.05, accuracy: 0.0001)
        XCTAssertEqual(gate.diagnostics.outgoing.droppedOriginalSamples, 4_000)
    }

    func testCallLevelsCanSilenceEitherTrackAndKeepHeadroom() throws {
        let gate = CallAudioAdmission(volume: CallVolume(lector: 0, original: 0.5))
        gate.setConnected(true)
        let loudOriginal = { [Float](repeating: 0.8, count: 1440) }
        let translation = Data([0, 96, 0, 32]) // 0.75, 0.25
        for direction in CallAudioAdmission.Direction.allCases {
            XCTAssertTrue(gate.acceptInput(direction, samples: loudOriginal) { _ in true })
            XCTAssertEqual(try output(gate, direction: direction, translation: translation)[0], 0.4, accuracy: 0.0001)
        }

        gate.setVolume(CallVolume(lector: 1, original: 0))
        for direction in CallAudioAdmission.Direction.allCases {
            var reachedModel = false
            XCTAssertTrue(gate.acceptInput(direction, samples: loudOriginal) { _ in reachedModel = true; return true })
            XCTAssertTrue(reachedModel)
            XCTAssertEqual(Array(try output(gate, direction: direction, translation: translation).prefix(2)), [0.75, 0.25])
        }

        gate.setVolume(CallVolume(lector: 1, original: 1))
        XCTAssertEqual(Array(try output(gate, direction: .outgoing, translation: translation).prefix(2)), [0.75, 0.25],
                       "Reopening original cannot play muted input")
        let clippingGate = CallAudioAdmission(volume: CallVolume(lector: 1, original: 1))
        clippingGate.setConnected(true)
        XCTAssertTrue(clippingGate.acceptInput(.outgoing, samples: loudOriginal) { _ in true })
        // The first sample is still near the chosen level during the 10 ms fade.
        let limited = try output(clippingGate, direction: .outgoing, translation: translation)
        XCTAssertEqual(limited[0], Float(Int16.max) / 32768)
        XCTAssertEqual(limited[1], (1.05 - 0.005) / (1.55 - 0.0025), accuracy: 0.0001)

        gate.setVolume(CallVolume(lector: 0, original: 0))
        XCTAssertTrue(gate.acceptTranslation(.outgoing, pcm: translation))
        XCTAssertTrue(gate.deliverOutput(.outgoing) { _ in XCTFail("Both tracks have zero level"); return false })
        XCTAssertEqual(CallVolume(lector: .nan, original: -2), CallVolume(lector: 0.85, original: 0))
    }

    func testNarratorDucksOriginalOnlyInItsOwnDirectionAndThenRestoresIt() throws {
        let gate = CallAudioAdmission(volume: CallVolume(lector: 1, original: 0.4))
        let original = { [Float](repeating: 0.5, count: 1_440) }
        let silence = Data(repeating: 0, count: 480)
        let narrator = Data(Array(repeating: [UInt8(0), 32], count: 240).joined())
        gate.setConnected(true)
        for direction in CallAudioAdmission.Direction.allCases {
            XCTAssertTrue(gate.acceptInput(direction, samples: original) { _ in true })
            XCTAssertEqual(try XCTUnwrap(output(gate, direction: direction, translation: silence).last), 0.2, accuracy: 0.0001)
        }
        XCTAssertEqual(try XCTUnwrap(output(gate, direction: .outgoing, translation: narrator).last), 0.30, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(output(gate, direction: .incoming, translation: silence).last), 0.2, accuracy: 0.0001)
        for _ in 0..<40 {
            XCTAssertTrue(gate.acceptInput(.outgoing, samples: original) { _ in true })
            XCTAssertEqual(try XCTUnwrap(output(gate, direction: .outgoing, translation: silence).last), 0.05, accuracy: 0.0001)
        }
        let recovery = try output(gate, direction: .outgoing, translation: silence)
        XCTAssertGreaterThan(try XCTUnwrap(recovery.last), 0.05)
        XCTAssertLessThan(try XCTUnwrap(recovery.last), 0.2)
        for _ in 0..<7 { _ = try output(gate, direction: .outgoing, translation: silence) }
        XCTAssertEqual(try XCTUnwrap(output(gate, direction: .outgoing, translation: silence).last), 0.2, accuracy: 0.0001)
        _ = try output(gate, direction: .outgoing, translation: narrator)
        gate.setVolume(CallVolume(lector: 0, original: 0.4))
        let mutedNarrator = try output(gate, direction: .outgoing, translation: narrator)
        XCTAssertEqual(try XCTUnwrap(mutedNarrator.first), 0.2, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(mutedNarrator.last), 0.2, accuracy: 0.0001)
    }

    private func output(_ gate: CallAudioAdmission, direction: CallAudioAdmission.Direction, translation: Data) throws -> [Float] {
        var pcm: Data?
        XCTAssertTrue(gate.acceptTranslation(direction, pcm: translation))
        XCTAssertTrue(gate.deliverOutput(direction) { pcm = $0; return true })
        return try XCTUnwrap(pcm.flatMap { CallPCM.samples($0) })
    }

    func testPCMIsLittleEndianAndBoundedAndStopClearsPlayback() {
        let ring = CallPCMPlaybackBuffer(capacity: 4)
        let pcm = Data([0x00, 0x80, 0x00, 0x40, 0xff, 0x7f])
        XCTAssertTrue(ring.append(pcm))
        XCTAssertFalse(ring.append(pcm))
        var samples = [Float](repeating: -99, count: 4)
        samples.withUnsafeMutableBufferPointer { ring.render(into: $0.baseAddress!, count: $0.count) }
        XCTAssertEqual(samples, [-1, 0.5, Float(32767) / 32768, 0])
        XCTAssertFalse(ring.append(Data([1])))
        XCTAssertTrue(ring.append(pcm))
        ring.stop()
        XCTAssertFalse(ring.append(pcm))
        samples.withUnsafeMutableBufferPointer { ring.render(into: $0.baseAddress!, count: $0.count) }
        XCTAssertEqual(samples, [0, 0, 0, 0])
    }
}
