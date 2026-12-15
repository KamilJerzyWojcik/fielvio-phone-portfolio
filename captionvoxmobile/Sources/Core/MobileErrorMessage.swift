import Foundation

public enum MobileErrorMessage {
    public static func key(for code: String) -> MobileStringKey {
        switch code {
        case "AUTH_REQUIRED", "AUTH_EXPIRED", "AUTH_ACCOUNT_REQUIRED": return .sessionExpired
        case "AUTH_CONFIRMATION_TIMEOUT", "AUTH_BROWSER_FAILED", "AUTH_INVALID_CHALLENGE": return .loginTryAgain
        case "NETWORK_REQUEST_FAILED", "NETWORK_RESPONSE_FAILED", "RTC_DISCONNECTED": return .networkError
        case "VOICE_UNSUPPORTED": return .unsupportedVoice
        case "LANGUAGE_PAIR_UNSUPPORTED": return .unsupportedPair
        case "RUNTIME_UNAVAILABLE", "MEDIA_UNAVAILABLE": return .runtimeUnavailable
        case "HANGUP_UNCONFIRMED": return .callsClosureUnconfirmed
        case "CALL_AUDIO_STOP_FAILED", "CLOSE_NOT_CONFIRMED", "CLOSE_INCOMPLETE": return .callsLocalAudioCleanup
        case "CALLS_END_BEFORE_SIGN_OUT": return .callsEndBeforeSignOut
        default:
            if code.hasPrefix("KEYCHAIN_") { return .accountStorageUnavailable }
            return .failed
        }
    }
}

enum CallRecoveryAction: Sendable {
    case microphoneSettings, openAI, callingService

    static func forMessage(_ key: MobileStringKey) -> Self? {
        switch key {
        case .callsMicrophoneDenied: return .microphoneSettings
        case .sessionExpired, .accountStorageUnavailable: return .openAI
        case .callsServiceAccessRejected, .callsServiceUnavailable, .callsClosureUnconfirmed: return .callingService
        default: return nil
        }
    }

    var title: MobileStringKey {
        switch self {
        case .microphoneSettings: return .callsOpenMicrophoneSettings
        case .openAI: return .callsRenewOpenAI
        case .callingService: return .callsConnection
        }
    }

    var symbol: String {
        switch self {
        case .microphoneSettings: return "mic.fill"
        case .openAI: return "person.crop.circle"
        case .callingService: return "phone.connection"
        }
    }
}

extension MobileErrorMessage {
    static func callKey(for code: String, fromGateway: Bool) -> MobileStringKey {
        switch code {
        case "CALL_MICROPHONE_PERMISSION_DENIED": return .callsMicrophoneDenied
        case "CALL_AUDIO_INTERRUPTED": return .callsAudioInterrupted
        case "CALL_AUDIO_ROUTE_CHANGED", "CALL_AUDIO_FORMAT_UNSUPPORTED", "CALL_ECHO_CANCELLATION_UNAVAILABLE":
            return .callsAudioRouteUnavailable
        case "DESTINATION_NOT_ALLOWED": return .callsDestinationBlocked
        case "DIAL_REJECTED": return .callsCarrierRejected
        case "DIAL_UNCERTAIN", "HANGUP_UNCONFIRMED": return .callsClosureUnconfirmed
        case "CALL_BUSY": return .callsServiceBusy
        case "CALL_SETUP_TIMEOUT", "CALLS_SETUP_TIMEOUT", "STREAM_START_TIMEOUT": return .callsSetupTimedOut
        case "CALL_DURATION_LIMIT", "CARRIER_LIMIT": return .callsCarrierLimit
        case "PHONE_DISCONNECTED": return .callsOfflineEnded
        case "UNAUTHORIZED", "CALLS_ACCESS_REJECTED": return .callsServiceAccessRejected
        case "NOT_CONFIGURED", "CALLS_CONFIGURATION_REJECTED", "STORAGE_UNAVAILABLE": return .callsServiceUnavailable
        case "CALLS_CONNECTION_LOST", "RTC_CHANNEL_CLOSED": return .networkError
        default:
            let shared = key(for: code)
            if shared != .failed { return shared }
            return fromGateway || code.hasPrefix("CALLS_") ? .callsConnectionFailed : .callsTranslationFailed
        }
    }
}
