#if canImport(FoundationEssentials)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Errors thrown by ``VRoidHubCall/result(from:)`` and the `VRoidSDK` client.
public enum VRoidHubError: Error, Sendable {
    /// The user cancelled the sign-in flow.
    case authenticationCancelled
    /// The `state` parameter returned by the authorization server did not match.
    case invalidOAuthState
    /// The sign-in flow failed before an access token could be obtained.
    case authenticationFailed
    /// The configuration is not usable for the requested operation.
    case invalidConfiguration(String)
    /// No valid session, or the API rejected the access token.
    case unauthorized
    case forbidden
    case notFound
    /// Too many requests. `retryAfter` is derived from the `Retry-After` header when present.
    case rateLimited(retryAfter: Date?)
    /// The response could not be interpreted.
    case invalidResponse
    /// The API answered with a status that no other case covers and without
    /// an error the API describes (a server failure, for example).
    case unexpectedStatus(Int)
    /// An error returned by the VRoid Hub API.
    case api(code: String, message: String)
    case downloadFailed
    case cacheFailed

    /// VRoid Hub failed on its side (a 5xx status), so the same request may
    /// succeed later.
    public var isServerFailure: Bool {
        guard case .unexpectedStatus(let statusCode) = self else { return false }
        return (500..<600).contains(statusCode)
    }
}
