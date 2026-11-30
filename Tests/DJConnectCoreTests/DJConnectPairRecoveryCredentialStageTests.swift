import CryptoKit
import Foundation
import Testing
@testable import DJConnectCore

@Suite struct DJConnectPairRecoveryCredentialStageTests {
    private typealias Stage = DJConnectPairRecoveryCredentialStage
    private static let generation = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    private static let replacement = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!
    private static let scope = Stage.Scope(
        operationID: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!,
        originalGeneration: generation,
        bindingDigest: String(repeating: "a", count: 64)
    )
    private static let other = Stage.Scope(
        operationID: UUID(uuidString: "00000000-0000-4000-8000-000000000004")!,
        originalGeneration: generation,
        bindingDigest: String(repeating: "a", count: 64)
    )
    private static let staged = "synthetic-current-repair-candidate"

    final class Storage: RendezvousRepairStorage, @unchecked Sendable {
        enum Failure: Error { case lostWriteReply }
        private let lock = NSLock()
        private var data: Data?
        private var loseWriteReply = false

        func loseNextReply() { lock.withLock { loseWriteReply = true } }
        func read() throws -> Data? { lock.withLock { data } }

        func write(_ data: Data) throws {
            try lock.withLock {
                self.data = data
                if loseWriteReply {
                    loseWriteReply = false
                    throw Failure.lostWriteReply
                }
            }
        }
    }

    private static func receipt(
        scope: Stage.Scope = scope,
        generation: UUID = replacement,
        credential: String = staged
    ) -> Stage.VerifiedCommit {
        let digest = SHA256.hash(data: Data(credential.utf8)).map { String(format: "%02x", $0) }.joined()
        return Stage.VerifiedCommit(scope: scope, replacementGeneration: generation, credentialSHA256: digest)
    }

    @Test func exactStageReplayAfterLostWriteKeepsOriginalPairAvailable() async throws {
        let existing = DJConnectInMemoryTokenStore(token: "synthetic-original-pair")
        let storage = Storage()
        let stage = Stage(storage: storage)
        storage.loseNextReply()
        await #expect(throws: Storage.Failure.lostWriteReply) {
            _ = try await stage.stage(Self.staged, for: Self.scope, proposedGeneration: Self.replacement)
        }

        let reopened = Stage(storage: storage)
        #expect(try await reopened.stage(Self.staged, for: Self.scope, proposedGeneration: Self.replacement) == .staged)
        await #expect(throws: Stage.Failure.differentOperation) {
            _ = try await reopened.stage(Self.staged, for: Self.other, proposedGeneration: Self.replacement)
        }
        await #expect(throws: Stage.Failure.differentOperation) {
            _ = try await reopened.stage("synthetic-other-candidate", for: Self.scope, proposedGeneration: Self.replacement)
        }
        #expect(try existing.loadToken() == "synthetic-original-pair")
    }

    @Test func unavailableCommitRetainsStageAndOnlyExactReadbackChangesMetadata() async throws {
        let storage = Storage()
        let stage = Stage(storage: storage)
        #expect(try await stage.stage(Self.staged, for: Self.scope, proposedGeneration: Self.replacement) == .staged)
        await #expect(throws: Stage.Failure.unavailable) {
            _ = try await stage.confirmPersistedCommit(for: Self.scope) { _, _, _ in
                throw Stage.Failure.unavailable
            }
        }
        let reopened = Stage(storage: storage)
        #expect(try await reopened.status(for: Self.scope) == .staged)
        for invalid in [
            Self.receipt(scope: Self.other), Self.receipt(generation: Self.generation),
            Self.receipt(credential: "synthetic-wrong-credential")
        ] {
            await #expect(throws: Stage.Failure.unavailable) {
                _ = try await reopened.confirmPersistedCommit(for: Self.scope) { _, _, _ in invalid }
            }
        }
        #expect(try await reopened.status(for: Self.scope) == .staged)

        storage.loseNextReply()
        await #expect(throws: Storage.Failure.lostWriteReply) {
            _ = try await reopened.confirmPersistedCommit(for: Self.scope) { _, _, _ in Self.receipt() }
        }
        let reconciled = Stage(storage: storage)
        #expect(try await reconciled.status(for: Self.scope) == .confirmed(replacementGeneration: Self.replacement))
    }

    @Test func activationRequiresCommitAndReconcilesAnUncertainCompletion() async throws {
        let storage = Storage()
        let stage = Stage(storage: storage)
        let active = DJConnectInMemoryTokenStore(token: "synthetic-original-pair")

        #expect(try await stage.stage(Self.staged, for: Self.scope, proposedGeneration: Self.replacement) == .staged)
        await #expect(throws: Stage.Failure.unavailable) {
            _ = try await stage.activate(for: Self.scope) { _, _, _ in
                Issue.record("An unconfirmed value must never reach the active store")
            }
        }
        _ = try await stage.confirmPersistedCommit(for: Self.scope) { _, _, _ in Self.receipt() }

        await #expect(throws: Stage.Failure.differentOperation) {
            _ = try await stage.activate(for: Self.other) { _, _, _ in
                Issue.record("A different operation must never reach the active store")
            }
        }
        await #expect(throws: Storage.Failure.lostWriteReply) {
            _ = try await stage.activate(for: Self.scope) { _, _, _ in
                throw Storage.Failure.lostWriteReply
            }
        }
        #expect(try await stage.status(for: Self.scope) == .confirmed(replacementGeneration: Self.replacement))
        #expect(try active.loadToken() == "synthetic-original-pair")

        storage.loseNextReply()
        await #expect(throws: Storage.Failure.lostWriteReply) {
            _ = try await stage.activate(for: Self.scope) { scope, generation, credential in
                #expect(scope == Self.scope)
                #expect(generation == Self.replacement)
                #expect(credential == Self.staged)
                try active.saveToken(credential)
                #expect(try active.loadToken() == credential)
            }
        }

        let reopened = Stage(storage: storage)
        let activated = Stage.Status.activated(replacementGeneration: Self.replacement)
        #expect(try await reopened.activate(for: Self.scope) { _, _, _ in
            Issue.record("A completed activation must not write again")
        } == activated)
        #expect(try await reopened.stage(Self.staged, for: Self.scope, proposedGeneration: Self.replacement) == activated)
        #expect(try active.loadToken() == Self.staged)
        let storedData = try #require(try storage.read())
        #expect(!String(decoding: storedData, as: UTF8.self).contains(Self.staged))
    }

    @Test func onlyAnExactCommittedStatusCanSupplyActivationEvidence() throws {
        let request = Stage.StatusRequest(scope: Self.scope)
        let encoded = try JSONEncoder().encode(request)
        var receipt = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(Set(receipt.keys) == ["contract_version", "operation_id", "original_generation", "binding_digest"])

        receipt["state"] = "committed"
        receipt["replacement_generation"] = Self.replacement.uuidString.lowercased()
        receipt["credential_sha256"] = Self.receipt().credentialSHA256
        let committed = try Stage.decodeCommittedStatus(JSONSerialization.data(withJSONObject: receipt), for: Self.scope)
        #expect(committed.scope == Self.scope)
        #expect(committed.replacementGeneration == Self.replacement)
        #expect(committed.credentialSHA256 == Self.receipt().credentialSHA256)

        #expect(throws: Stage.Failure.unavailable) {
            _ = try Stage.decodeCommittedStatus(JSONSerialization.data(withJSONObject: receipt), for: Self.other)
        }
        receipt["state"] = "pending"
        #expect(throws: Stage.Failure.unavailable) {
            _ = try Stage.decodeCommittedStatus(JSONSerialization.data(withJSONObject: receipt), for: Self.scope)
        }
        receipt["state"] = "committed"
        receipt["unexpected"] = true
        #expect(throws: Stage.Failure.unavailable) {
            _ = try Stage.decodeCommittedStatus(JSONSerialization.data(withJSONObject: receipt), for: Self.scope)
        }
    }

    @Test func ownerConfirmationStagesOnlyTheChosenReplacementGeneration() async throws {
        let stage = Stage(storage: Storage())
        let request = Stage.StatusRequest(scope: Self.scope)
        let confirmation = Stage.OwnerConfirmation(
            contract_version: 1,
            operation_id: request.operation_id,
            original_generation: request.original_generation,
            binding_digest: request.binding_digest,
            challenge: String(repeating: "A", count: 43)
        )
        #expect(confirmation.scope == Self.scope)
        var reply: [String: Any] = [
            "contract_version": 1,
            "operation_id": request.operation_id,
            "original_generation": request.original_generation,
            "binding_digest": request.binding_digest,
            "state": "staged",
            "replacement_generation": Self.replacement.uuidString.lowercased(),
            "credential": Self.staged
        ]
        #expect(try await stage.stagePreparedReply(JSONSerialization.data(withJSONObject: reply), for: Self.scope) == .staged)
        reply["replacement_generation"] = Self.other.operationID.uuidString.lowercased()
        await #expect(throws: Stage.Failure.differentOperation) {
            _ = try await stage.stagePreparedReply(JSONSerialization.data(withJSONObject: reply), for: Self.scope)
        }
        await #expect(throws: Stage.Failure.unavailable) {
            _ = try await stage.confirmPersistedCommit(for: Self.scope) { scope, generation, credential in
                #expect(scope == Self.scope)
                #expect(generation == Self.replacement)
                #expect(credential == Self.staged)
                return Self.receipt(generation: Self.other.operationID)
            }
        }
    }

}
