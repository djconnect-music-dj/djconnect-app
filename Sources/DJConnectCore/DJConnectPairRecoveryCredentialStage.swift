import CryptoKit
import Foundation

/// An uncomposed Keychain stage for a future same-entry repair handoff.
/// The active paired token store and device settings are outside this actor.
actor DJConnectPairRecoveryCredentialStage {
    static let protected = DJConnectPairRecoveryCredentialStage(
        storage: RendezvousRepairKeychainStorage(
            service: RendezvousBuildProfile.storageNamespace + ".native-pair-recovery",
            account: "same-entry-replacement-v1"
        )
    )

    enum Failure: Error, Sendable {
        case invalidData, differentOperation, unavailable
    }

    struct Scope: Codable, Equatable, Sendable {
        let operationID: UUID
        let originalGeneration: UUID
        let bindingDigest: String

        var isValid: Bool {
            Self.isGeneration(operationID) && Self.isGeneration(originalGeneration)
                && Self.isDigest(bindingDigest)
        }

        static func isGeneration(_ value: UUID) -> Bool {
            let bytes = Array(value.uuidString.utf8)
            return bytes[14] == 52 && [56, 57, 65, 66].contains(bytes[19])
        }

        static func isDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
        }
    }

    enum Status: Equatable, Sendable {
        case staged
        case confirmed(replacementGeneration: UUID)
    }

    /// The selected future verifier must authenticate an original durable
    /// Core commit and bind the exact replacement credential. This DATA
    /// type does not provide that authority by itself.
    struct VerifiedCommit: Sendable {
        let scope: Scope
        let replacementGeneration: UUID
        let credentialSHA256: String
    }

    private struct Envelope: Codable, Equatable {
        let version: Int
        let scope: Scope
        let credential: String
        var replacementGeneration: UUID?

        var status: Status {
            if let replacementGeneration {
                return .confirmed(replacementGeneration: replacementGeneration)
            }
            return .staged
        }
    }

    private static let maximumBytes = 8192
    private let storage: any RendezvousRepairStorage

    init(storage: any RendezvousRepairStorage) {
        self.storage = storage.claimingJournalOwner(UUID())
    }

    /// An exact replay reads protected state. Uncertain writes do not return a
    /// receipt. A different operation or credential cannot replace this item.
    func stage(_ credential: String, for scope: Scope) throws -> Status {
        guard scope.isValid, Self.isCredential(credential) else { throw Failure.invalidData }
        if let current = try read() {
            guard current.scope == scope, current.credential == credential else {
                throw Failure.differentOperation
            }
            return current.status
        }
        let envelope = Envelope(version: 1, scope: scope, credential: credential)
        try persist(envelope)
        return envelope.status
    }

    func status(for scope: Scope) throws -> Status? {
        guard scope.isValid else { throw Failure.invalidData }
        guard let current = try read() else { return nil }
        guard current.scope == scope else { throw Failure.differentOperation }
        return current.status
    }

    /// A timeout or missing reply leaves the stage intact. No paired
    /// credential is changed or returned. The verifier is not installed here.
    func confirmPersistedCommit(
        for scope: Scope,
        verifyOriginal: @Sendable (Scope) async throws -> VerifiedCommit
    ) async throws -> Status {
        guard scope.isValid else { throw Failure.invalidData }
        guard let original = try read(), original.scope == scope else {
            throw Failure.differentOperation
        }
        if case .confirmed = original.status { return original.status }
        try Task.checkCancellation()
        let verified = try await verifyOriginal(scope)
        try Task.checkCancellation()
        guard let current = try read(), current.scope == scope,
              current.credential == original.credential,
              verified.scope == scope,
              verified.replacementGeneration != scope.originalGeneration,
              Scope.isGeneration(verified.replacementGeneration),
              verified.credentialSHA256 == Self.digest(current.credential) else {
            throw Failure.unavailable
        }
        if let generation = current.replacementGeneration {
            guard generation == verified.replacementGeneration else { throw Failure.unavailable }
            return current.status
        }
        var committed = current
        committed.replacementGeneration = verified.replacementGeneration
        try persist(committed)
        return committed.status
    }

    private static func isCredential(_ value: String) -> Bool {
        (1...4096).contains(value.utf8.count) && value.utf8.allSatisfy {
            (33...126).contains($0)
        }
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func read() throws -> Envelope? {
        guard let bytes = try storage.read() else { return nil }
        guard bytes.count <= Self.maximumBytes,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes),
              envelope.version == 1, envelope.scope.isValid,
              Self.isCredential(envelope.credential) else { throw Failure.invalidData }
        if let generation = envelope.replacementGeneration {
            guard Scope.isGeneration(generation), generation != envelope.scope.originalGeneration
            else { throw Failure.invalidData }
        }
        return envelope
    }

    private func persist(_ envelope: Envelope) throws {
        let data = try JSONEncoder().encode(envelope)
        guard data.count <= Self.maximumBytes else { throw Failure.invalidData }
        try storage.write(data)
        guard try read() == envelope else { throw Failure.unavailable }
    }
}
