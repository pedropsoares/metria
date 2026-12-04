import Foundation

/// Errors surfaced by usage providers when a request fails or a required
/// resource (credentials, session files) is unavailable.
enum ProviderError: Error, LocalizedError {
    case unavailable
    case http(Int)
    case rateLimited(retryAfter: TimeInterval?)
    /// No stored credential exists in any location the provider reads.
    case credentialsNotFound
    /// The user denied Metria access to a Keychain item.
    case credentialAccessDenied
    /// A stored credential exists but does not contain usable tokens.
    case invalidCredentials
    /// The Keychain failed with an unexpected `OSStatus`.
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return String(localized: "Provider data is unavailable.")
        case .credentialsNotFound:
            return String(localized: "No stored credentials were found. Sign in to the provider's app and Metria will retry automatically.")
        case .credentialAccessDenied:
            return String(localized: "Keychain access was denied. Restart Metria and choose Always Allow when macOS asks.")
        case .invalidCredentials:
            return String(localized: "The stored credentials could not be read.")
        case .keychain(let status):
            return String(localized: "The Keychain returned error \(Int(status)).")
        case .http(401):
            return String(localized: "Authentication expired and could not be refreshed.")
        case .http(403):
            return String(localized: "The provider rejected the stored credentials.")
        case .http(let status):
            return String(localized: "The provider returned HTTP \(status).")
        case .rateLimited:
            return String(localized: "The provider is rate limited.")
        }
    }

    /// Whether an OAuth endpoint rejected the credential itself (as opposed to a transient
    /// server or rate-limit failure), meaning a different token is needed to make progress.
    var rejectsCredential: Bool {
        switch self {
        case .http(let status): return status == 400 || status == 401 || status == 403
        default: return false
        }
    }

    var retryAfter: TimeInterval? {
        switch self {
        case .rateLimited(let delay): return max(60, delay ?? 300)
        default: return nil
        }
    }
}
