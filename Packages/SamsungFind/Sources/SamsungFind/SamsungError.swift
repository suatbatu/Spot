import Foundation

/// Why something asked of Samsung did not work, in the terms a caller has to act on.
public struct SamsungError: LocalizedError, Equatable {
    public enum Kind: Sendable {
        /// Samsung refused the stored sign-in; only signing in again helps.
        case signInRefused
        /// The callback belongs to another sign-in, or is not one at all.
        case notThisSignIn
        /// Network trouble or a busy server; trying later is the answer.
        case connection
        /// Samsung answered, but not with what this package understands.
        case unexpected
    }

    public let kind: Kind
    /// Never holds an address, a token or an answer of Samsung's.
    public let message: String

    init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}
