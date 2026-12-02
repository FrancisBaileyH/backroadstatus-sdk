import Foundation

/// Turns a raw submit-time error into something the user can act on. Shared
/// between the composer's inline error card, the Pending Bulletins row
/// subtitle, and the submission queue's stored `lastError` so every surface
/// describes the same failure in the same words.
///
/// API error bodies are usually JSON like `{"detail": "..."}` — pull that out;
/// fall back to a status-code-based message, then the raw description.
public func friendlySubmitError(_ error: Error) -> String {
    if let api = error as? BackroadStatusError {
        switch api {
        case .apiError(let status, let body):
            if let body, let parsed = extractErrorDetail(from: body) {
                return parsed
            }
            switch status {
            case 401, 403: return "You're not authorized to submit this report. Try signing in again."
            case 400..<500: return "The server couldn't accept this report. Please check your inputs and try again."
            case 500..<600: return "The server ran into a problem. Please try again shortly."
            default: return "Couldn't reach the server. Check your connection and try again."
            }
        case .notAuthenticated: return "You're not signed in."
        case .simulatedOffline: return "You're offline."
        case .notConfigured, .oauthFailed: return api.errorDescription ?? error.localizedDescription
        }
    }
    return error.localizedDescription
}

private func extractErrorDetail(from body: String) -> String? {
    guard let data = body.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    for key in ["detail", "message", "error"] {
        if let value = obj[key] as? String, !value.isEmpty { return value }
    }
    return nil
}
