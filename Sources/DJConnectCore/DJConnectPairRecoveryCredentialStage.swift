import CryptoKit
import Foundation

/// Protected Keychain staging and durable completion for same-entry repair.
/// The active paired token store owns the compare-and-replace operation.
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
        case activated(replacementGeneration: UUID)
    }

    /// The selected future verifier must authenticate an original durable
    /// Core commit and bind the exact replacement credential. This DATA
    /// type does not provide that authority by itself.
    struct VerifiedCommit: Sendable {
        let scope: Scope
        let replacementGeneration: UUID
        let credentialSHA256: String
    }

    struct PairedSource: Codable, Equatable, Sendable {
        let origin: String
        let originalCredentialSHA256: String

        init(origin: URL, deviceID: String, credential: String) {
            self.origin = DJConnectPairRecoveryCredentialStage.digest(origin.absoluteString + "\n" + deviceID)
            self.originalCredentialSHA256 = DJConnectPairRecoveryCredentialStage.digest(credential)
        }

        var isValid: Bool {
            Scope.isDigest(origin) && Scope.isDigest(originalCredentialSHA256)
        }
    }

    struct StatusRequest: Encodable, Sendable {
        let contract_version = 1
        let operation_id: String
        let original_generation: String
        let binding_digest: String

        init(scope: Scope) {
            operation_id = scope.operationID.uuidString.lowercased()
            original_generation = scope.originalGeneration.uuidString.lowercased()
            binding_digest = scope.bindingDigest
        }
    }

    struct OwnerConfirmation: Codable, Sendable {
        let contract_version: Int
        let operation_id: String
        let original_generation: String
        let binding_digest: String
        let challenge: String

        var scope: Scope? {
            guard contract_version == 1,
                  let operation = UUID(uuidString: operation_id), operation.uuidString.lowercased() == operation_id,
                  let generation = UUID(uuidString: original_generation), generation.uuidString.lowercased() == original_generation,
                  challenge.utf8.count == 43
            else { return nil }
            let standard = challenge.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            guard let bytes = Data(base64Encoded: standard + "="), bytes.count == 32,
                  bytes.base64EncodedString() == standard + "=",
                  !challenge.contains("+"), !challenge.contains("/")
            else { return nil }
            let scope = Scope(operationID: operation, originalGeneration: generation, bindingDigest: binding_digest)
            return scope.isValid ? scope : nil
        }
    }

    struct StagedReply: Decodable {
        let contract_version: Int
        let operation_id: String
        let original_generation: String
        let binding_digest: String
        let state: String
        let replacement_generation: String
        let credential: String
    }

    struct CommitRequest: Encodable {
        let contract_version = 1
        let operation_id: String
        let original_generation: String
        let binding_digest: String
        let replacement_generation: String
        let credential_sha256: String

        init(scope: Scope, generation: UUID, credential: String) {
            let request = StatusRequest(scope: scope)
            operation_id = request.operation_id
            original_generation = request.original_generation
            binding_digest = request.binding_digest
            replacement_generation = generation.uuidString.lowercased()
            credential_sha256 = DJConnectPairRecoveryCredentialStage.digest(credential)
        }
    }

    func stagePreparedReply(_ data: Data, for scope: Scope, source: PairedSource? = nil) throws -> Status {
        let expected = StatusRequest(scope: scope)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["contract_version", "operation_id", "original_generation", "binding_digest",
                                   "state", "replacement_generation", "credential"]
        else { throw Failure.unavailable }
        let reply = try JSONDecoder().decode(StagedReply.self, from: data)
        guard reply.contract_version == 1, reply.state == "staged",
              reply.operation_id == expected.operation_id, reply.original_generation == expected.original_generation,
              reply.binding_digest == expected.binding_digest,
              let generation = UUID(uuidString: reply.replacement_generation),
              generation.uuidString.lowercased() == reply.replacement_generation
        else { throw Failure.unavailable }
        return try stage(reply.credential, for: scope, proposedGeneration: generation, source: source)
    }

    static func decodeCommittedStatus(_ data: Data, for scope: Scope) throws -> VerifiedCommit {
        struct Reply: Decodable {
            let contract_version: Int
            let operation_id: String
            let original_generation: String
            let binding_digest: String
            let state: String
            let replacement_generation: String
            let credential_sha256: String
        }
        let expected = StatusRequest(scope: scope)
        guard scope.isValid,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["contract_version", "operation_id", "original_generation", "binding_digest",
                                   "state", "replacement_generation", "credential_sha256"]
        else { throw Failure.unavailable }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard reply.contract_version == 1, reply.state == "committed",
              reply.operation_id == expected.operation_id, reply.original_generation == expected.original_generation,
              reply.binding_digest == expected.binding_digest,
              let generation = UUID(uuidString: reply.replacement_generation),
              generation.uuidString.lowercased() == reply.replacement_generation,
              Scope.isGeneration(generation), generation != scope.originalGeneration,
              Scope.isDigest(reply.credential_sha256)
        else { throw Failure.unavailable }
        return VerifiedCommit(scope: scope, replacementGeneration: generation, credentialSHA256: reply.credential_sha256)
    }

    private struct Envelope: Codable, Equatable {
        let version: Int
        let scope: Scope
        var credential: String?
        let proposedGeneration: UUID
        let source: PairedSource?
        var replacementGeneration: UUID?
        var activatedCredentialSHA256: String?

        var status: Status {
            if let replacementGeneration {
                if activatedCredentialSHA256 != nil {
                    return .activated(replacementGeneration: replacementGeneration)
                }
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
    func stage(_ credential: String, for scope: Scope, proposedGeneration: UUID, source: PairedSource? = nil) throws -> Status {
        guard scope.isValid, Self.isCredential(credential), source?.isValid != false,
              Scope.isGeneration(proposedGeneration), proposedGeneration != scope.originalGeneration
        else { throw Failure.invalidData }
        if let current = try read() {
            guard current.scope == scope, current.proposedGeneration == proposedGeneration, current.source == source,
                  current.credential == credential || current.activatedCredentialSHA256 == Self.digest(credential) else {
                throw Failure.differentOperation
            }
            return current.status
        }
        let envelope = Envelope(version: 1, scope: scope, credential: credential, proposedGeneration: proposedGeneration, source: source)
        try persist(envelope)
        return envelope.status
    }

    func status(for scope: Scope) throws -> Status? {
        guard scope.isValid else { throw Failure.invalidData }
        guard let current = try read() else { return nil }
        guard current.scope == scope else { throw Failure.differentOperation }
        return current.status
    }

    func attachedStatus(for scope: Scope, source: PairedSource, activatedGeneration: UUID?) throws -> Status? {
        guard scope.isValid, source.isValid else { throw Failure.invalidData }
        guard let current = try read() else { return nil }
        guard current.scope == scope, let savedSource = current.source, savedSource.origin == source.origin,
              savedSource == source || (activatedGeneration != nil && activatedGeneration == current.replacementGeneration)
        else { throw Failure.differentOperation }
        return current.status
    }

    func resumableScope(for source: PairedSource) throws -> Scope? {
        guard source.isValid else { throw Failure.invalidData }
        guard let current = try read(), current.source == source, current.credential != nil else { return nil }
        return current.scope
    }

    /// A timeout or missing reply leaves the stage intact. No paired
    /// credential is changed or returned to the caller.
    func confirmPersistedCommit(
        for scope: Scope,
        verifyOriginal: @Sendable (Scope, UUID, String) async throws -> VerifiedCommit
    ) async throws -> Status {
        guard scope.isValid else { throw Failure.invalidData }
        guard let original = try read(), original.scope == scope else {
            throw Failure.differentOperation
        }
        guard original.replacementGeneration == nil, let credential = original.credential
        else { return original.status }
        try Task.checkCancellation()
        let verified = try await verifyOriginal(scope, original.proposedGeneration, credential)
        try Task.checkCancellation()
        guard let current = try read(), current.scope == scope,
              current.credential == credential || current.activatedCredentialSHA256 == Self.digest(credential),
              verified.scope == scope,
              verified.replacementGeneration == current.proposedGeneration,
              verified.credentialSHA256 == Self.digest(credential) else {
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

    /// Promote only after Core's original commit has been verified. The writer
    /// must compare the original scope atomically and return only after durable
    /// readback. A retry may find the exact replacement already active.
    func activate(
        for scope: Scope,
        persistActive: @Sendable (Scope, UUID, String) throws -> Void
    ) throws -> Status {
        guard scope.isValid else { throw Failure.invalidData }
        guard var current = try read(), current.scope == scope else {
            throw Failure.differentOperation
        }
        guard let generation = current.replacementGeneration else {
            throw Failure.unavailable
        }
        if let credential = current.credential {
            try persistActive(scope, generation, credential)
            current.activatedCredentialSHA256 = Self.digest(credential)
            current.credential = nil
            try persist(current)
        }
        return current.status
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
              envelope.version == 1, envelope.scope.isValid, envelope.source?.isValid != false,
              Scope.isGeneration(envelope.proposedGeneration),
              envelope.proposedGeneration != envelope.scope.originalGeneration else { throw Failure.invalidData }
        if let credential = envelope.credential {
            guard Self.isCredential(credential), envelope.activatedCredentialSHA256 == nil
            else { throw Failure.invalidData }
        } else {
            guard let digest = envelope.activatedCredentialSHA256,
                  Scope.isDigest(digest), envelope.replacementGeneration != nil
            else { throw Failure.invalidData }
        }
        if let generation = envelope.replacementGeneration {
            guard generation == envelope.proposedGeneration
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
