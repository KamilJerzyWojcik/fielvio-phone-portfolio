import XCTest
@testable import FielvioPhone

/// Opt-in owner setup: real HTTPS verification and gateway-only Keychain storage.
/// The saved configuration deliberately remains for a later authorized call.
@MainActor
final class CallGatewayConfigurationEvaluationTests: XCTestCase {
    func testExplicitlyRequestedGatewayConfiguration() async throws {
        guard ProcessInfo.processInfo.environment["CVX_REAL_CALL_GATEWAY_CONFIGURATION"] == "1" else {
            throw XCTSkip("Gateway setup evaluation requires an explicit opt-in run.")
        }
        #if !targetEnvironment(simulator)
        throw XCTSkip("Gateway setup evaluation is restricted to the simulator.")
        #else
        executionTimeAllowance = 20
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CaptionVoxCallConfiguration/config.json")
        var result: [String: Any] = ["configured": false, "verified": false, "hasSavedAccessCode": false,
            "persistedURLMatches": false, "persistedAccessCodeMatches": false, "callInactive": true]
        do {
            let proposed = try readAndRemove(file)
            guard !FileManager.default.fileExists(atPath: file.path) else {
                throw RuntimeFailure(code: "STAGED_CONFIGURATION_REMOVAL_FAILED")
            }
            let model = CallModel()
            model.configureService(url: proposed.baseURL.absoluteString, accessCode: proposed.accessCode)
            let started = ProcessInfo.processInfo.systemUptime
            while model.serviceBusy && ProcessInfo.processInfo.systemUptime - started < 15 {
                do { try await Task.sleep(for: .milliseconds(20)) }
                catch { try? await model.finishForSignOut(); throw error }
            }
            if model.serviceBusy {
                // Cancels configuration verification only; no call was started.
                try? await model.finishForSignOut()
                throw RuntimeFailure(code: "GATEWAY_CONFIGURATION_TIMEOUT")
            }
            let saved = try CallServiceCredentials().load()
            result["verified"] = model.errorKey == nil
            result["configured"] = model.isConfigured
            result["hasSavedAccessCode"] = model.hasSavedAccessCode
            result["persistedURLMatches"] = saved?.baseURL == CallServiceEndpoint.validate(proposed.baseURL.absoluteString)
            result["persistedAccessCodeMatches"] = saved?.accessCode == proposed.accessCode
            result["callInactive"] = !model.active
            if model.errorKey != nil { result["failureCode"] = "GATEWAY_CONFIGURATION_FAILED" }
        } catch {
            let code = (error as? RuntimeFailure)?.code ?? "GATEWAY_CONFIGURATION_EVALUATION_FAILED"
            result["failureCode"] = code.range(of: "^[A-Z][A-Z0-9_]{0,79}$", options: .regularExpression) != nil
                ? code : "GATEWAY_CONFIGURATION_EVALUATION_FAILED"
        }
        result["stagedFileRemoved"] = !FileManager.default.fileExists(atPath: file.path)
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Gateway-configuration-preflight"; attachment.lifetime = .keepAlways; add(attachment)
        // Assertions contain booleans only, never a URL, access code or configuration.
        for key in ["verified", "configured", "hasSavedAccessCode", "persistedURLMatches",
                    "persistedAccessCodeMatches", "callInactive", "stagedFileRemoved"] {
            XCTAssertTrue(result[key] as? Bool == true, "Gateway configuration check failed: \(key).")
        }
        XCTAssertNil(result["failureCode"], "Gateway setup failed; see safe metadata.")
        #endif
    }

    private func readAndRemove(_ file: URL) throws -> CallServiceConfiguration {
        defer { try? FileManager.default.removeItem(at: file) }
        return try JSONDecoder().decode(CallServiceConfiguration.self, from: Data(contentsOf: file))
    }
}
