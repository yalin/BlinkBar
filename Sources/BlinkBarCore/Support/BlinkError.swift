import Foundation

/// Every failure the user can see. Messages never contain secrets or IDs.
public enum BlinkError: Error, Equatable, Sendable {
    case offline
    case network
    case rateLimited
    case invalidCredentials
    case invalidCode
    case signInFailed(status: Int)
    case notSignedIn
    case sessionExpired
    case cameraBusy
    case cameraUnavailable
    case noVideo
    case relayUntrusted
    case relayRejected
    case relayClosed
    case sessionEnded
    case unsupportedStream
    case unexpectedResponse(status: Int)
    case keychain(status: Int32)

    /// Only a dropped connection is worth one more try. Every attempt wakes the
    /// camera, so nothing else is retried.
    var isRetryable: Bool {
        self == .network || self == .relayClosed
    }
}

extension BlinkError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .offline: "You appear to be offline."
        case .network: "Could not reach Blink."
        case .rateLimited: "Blink asked us to slow down. Try again in a minute."
        case .invalidCredentials: "Wrong email or password."
        case .invalidCode: "That code is wrong or has expired."
        case .signInFailed(let status): "Sign-in failed (\(status)). Try again later."
        case .notSignedIn: "Sign in to see your cameras."
        case .sessionExpired: "Your session has expired. Please sign in again."
        case .cameraBusy: "The camera is busy. Try again in a moment."
        case .cameraUnavailable: "The camera is unavailable."
        case .noVideo: "The camera did not send any video."
        case .relayUntrusted: "Could not verify Blink's video server."
        case .relayRejected: "Blink's video server refused this app."
        case .relayClosed: "The video connection was lost."
        case .sessionEnded: "Blink ended the live view."
        case .unsupportedStream: "This camera uses an unsupported video format."
        case .unexpectedResponse(let status): "Unexpected answer from Blink (\(status))."
        case .keychain(let status): "Could not use the Keychain (\(status))."
        }
    }
}
