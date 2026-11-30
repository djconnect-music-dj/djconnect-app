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
            _ = try await stage.stage(Self.staged, for: Self.scope)
        }

        let reopened = Stage(storage: storage)
        #expect(try await reopened.stage(Self.staged, for: Self.scope) == .staged)
        await #expect(throws: Stage.Failure.differentOperation) {
            _ = try await reopened.stage(Self.staged, for: Self.other)
        }
        await #expect(throws: Stage.Failure.differentOperation) {
            _ = try await reopened.stage("synthetic-other-candidate", for: Self.scope)
        }
        #expect(try existing.loadToken() == "synthetic-original-pair")
    }

    @Test func unavailableCommitRetainsStageAndOnlyExactReadbackChangesMetadata() async throws {
        let storage = Storage()
        let stage = Stage(storage: storage)
        #expect(try await stage.stage(Self.staged, for: Self.scope) == .staged)
        await #expect(throws: Stage.Failure.unavailable) {
            _ = try await stage.confirmPersistedCommit(for: Self.scope) { _ in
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
                _ = try await reopened.confirmPersistedCommit(for: Self.scope) { _ in invalid }
            }
        }
        #expect(try await reopened.status(for: Self.scope) == .staged)

        storage.loseNextReply()
        await #expect(throws: Storage.Failure.lostWriteReply) {
            _ = try await reopened.confirmPersistedCommit(for: Self.scope) { _ in Self.receipt() }
        }
        let reconciled = Stage(storage: storage)
        #expect(try await reconciled.status(for: Self.scope) == .confirmed(replacementGeneration: Self.replacement))
    }
}
