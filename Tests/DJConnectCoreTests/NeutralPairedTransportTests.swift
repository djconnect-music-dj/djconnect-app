import CryptoKit
import Foundation
import Testing
@testable import DJConnectCore

@Suite @MainActor struct NeutralPairedTransportTests {
    private let expectedInstallation = "fixture-ha"
    private let operation = "fixture-operation"
    private let environment = "sandbox"

    private func fields(now: Int64) -> ([String: DirectRichWireJSON], [String: DirectRichWireJSON]) {
        let challenge: [String: DirectRichWireJSON] = [
            "version": .integer(1), "audience": .string("djconnect-installation-paired-transport"),
            "operation_id": .string(operation), "ha_install_id": .string(expectedInstallation),
            "install_credential_id": .string("fixture-credential"), "challenge_id": .string("fixture-challenge"),
            "challenge_nonce": .string(String(repeating: "A", count: 43)), "expires_at_ms": .integer(now + 60_000),
        ]
        let original: [String: DirectRichWireJSON] = [
            "version": .integer(1), "operation_id": .string(operation), "pairing_generation": .string("fixture-pair"),
            "pair_binding": .string(String(repeating: "a", count: 64)),
            "owner_binding": .string(String(repeating: "b", count: 64)),
            "device_binding": .string(String(repeating: "c", count: 64)),
            "core_key_thumbprint": .string(String(repeating: "d", count: 64)),
            "client_type": .string("ios"), "apns_environment": .string(environment),
        ]
        return (challenge, original)
    }

    private func parse(challenge: [String: DirectRichWireJSON], original: [String: DirectRichWireJSON],
                       now: Int64) throws -> NeutralPairedTransportChallenge {
        let bytes = try DirectRichWireJSON.object(["version": .integer(1), "challenge": .object(challenge),
                                                    "original": .object(original)]).canonicalData()
        return try .init(reply: bytes, installation: expectedInstallation, clientType: "ios",
                         environment: environment, started: .now, now: now)
    }

    @Test func exactNeutralTranscriptAndReceiptCannotBindAnotherInstallationOrRole() throws {
        let now: Int64 = 1_798_000_000_000
        let (challenge, original) = fields(now: now)
        let received = try parse(challenge: challenge, original: original, now: now)
        let digest = received.clientDataHash.map { String(format: "%02x", $0) }.joined()
        #expect(digest == "413046b247e0d6f384b8600de3faa2fcfea76a47457696e299c5e1b2c6b0711b")
        let bytes = try received.registration(key: Data(repeating: 3, count: 32).base64EncodedString(), proof: Data([1, 2]))
        let payload = try #require(try DirectRichWireJSON.parse(bytes, maximumBytes: 16_384).object)
        #expect(Set(payload.keys) == ["version", "operation_id", "apple_proof"])
        #expect(payload["apple_proof"]?.object?["proof_b64"] == .string("AQI="))

        let receipt: [String: DirectRichWireJSON] = [
            "version": .integer(1), "state": .string("registered"),
            "audience": .string(NeutralPairedTransportChallenge.audience), "operation_id": .string(operation),
            "ha_install_id": .string(expectedInstallation), "install_credential_id": .string("fixture-credential"),
            "pairing_generation": .string("fixture-pair"), "core_key_thumbprint": .string(String(repeating: "d", count: 64)),
            "client_type": .string("ios"), "apns_environment": .string(environment),
            "transcript_sha256": .string(digest), "evidence_expires_at_ms": .integer(now + 360_000),
        ]
        try received.validateReceipt(DirectRichWireJSON.object(receipt).canonicalData(), now: now)
        for (field, value) in [("ha_install_id", .string("other-ha")), ("state", .string("pending")),
             ("transcript_sha256", .string(String(repeating: "a", count: 64))), ("opt_in", .bool(true))] as [(String, DirectRichWireJSON)] {
            let modified = receipt.merging([field: value], uniquingKeysWith: { _, new in new })
            #expect(throws: DJConnectError.self) {
                try received.validateReceipt(DirectRichWireJSON.object(modified).canonicalData(), now: now)
            }
        }
    }

    @Test func rejectsExpiredWrongPairOrUnknownChallengeFields() throws {
        let now: Int64 = 1_798_000_000_000
        let (challenge, original) = fields(now: now)
        for (field, value) in [("ha_install_id", .string("other-ha")), ("challenge_nonce", .string("bad")),
             ("operation_id", .string("replacement")), ("expires_at_ms", .integer(now)),
             ("expires_at_ms", .integer(now + 120_001)), ("permission", .bool(true))] as [(String, DirectRichWireJSON)] {
            let modified = challenge.merging([field: value], uniquingKeysWith: { _, new in new })
            #expect(throws: DJConnectError.self) {
                _ = try parse(challenge: modified, original: original, now: now)
            }
        }
        let wrongEnvironment = original.merging(["apns_environment": .string("production")], uniquingKeysWith: { _, new in new })
        #expect(throws: DJConnectError.self) {
            _ = try parse(challenge: challenge, original: wrongEnvironment, now: now)
        }
    }

    @Test func bootstrapRequiresClosedPairedStatusAndExactProofRequest() throws {
        for (body, status, expected) in [
            (#"{"version":1,"state":"ready"}"#, false, NeutralPairedTransportBootstrapReply.ready),
            (#"{"version":1,"state":"pending"}"#, false, NeutralPairedTransportBootstrapReply.pending),
            (#"{"error":"native_transport_bootstrap_proof_required"}"#, true, NeutralPairedTransportBootstrapReply.proofRequired),
        ] {
            #expect(try NeutralPairedTransportBootstrapReply(body: Data(body.utf8), isProofRequiredStatus: status) == expected)
        }
        for (body, status) in [
            (#"{"version":1,"state":"ready","consent":true}"#, false),
            (#"{"version":1,"state":"ready"}"#, true),
            (#"{"error":"native_transport_bootstrap_proof_required","version":1}"#, true),
            (#"{"error":"native_transport_bootstrap_proof_required"}"#, false),
            (#"{"version":1,"state":"pending","state":"ready"}"#, false),
        ] {
            #expect(throws: DJConnectError.self) {
                _ = try NeutralPairedTransportBootstrapReply(body: Data(body.utf8), isProofRequiredStatus: status)
            }
        }
    }

    @Test func unavailableOrWithdrawnChallengeCannotClaimOrEnterTheSDK() async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let (challenge, original) = fields(now: now)
        var calls: [String] = []
        var current = true
        for unavailable in [true, false] {
            calls = []
            current = true
            await #expect(throws: (any Error).self) {
                try await NeutralPairedTransportOperation.run(challenge: {
                    calls.append("challenge")
                    if unavailable { throw DJConnectError.invalidResponse }
                    current = false
                    return try parse(challenge: challenge, original: original, now: now)
                }, claim: { admitted in
                    #expect(admitted.operationID == operation)
                    calls.append("claim")
                }, generate: {
                    calls.append("generate")
                    return Data(repeating: 3, count: 32).base64EncodedString()
                }, attest: { _, _ in
                    calls.append("attest")
                    return Data([0])
                }, register: { _, _, _ in calls.append("register") }, isCurrent: { current })
            }
            #expect(calls == ["challenge"])
        }
    }

    @Test func stagesOneClaimBeforeKeyAttestationAndRetainsOwnerAfterEveryAwait() async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let (challenge, original) = fields(now: now)
        var calls: [String] = []
        let key = Data(repeating: 3, count: 32).base64EncodedString()
        try await NeutralPairedTransportOperation.run(challenge: {
            calls.append("challenge")
            return try parse(challenge: challenge, original: original, now: now)
        }, claim: { admitted in
            #expect(admitted.operationID == operation)
            calls.append("claim")
        }, generate: {
            calls.append("generate")
            return key
        }, attest: { supplied, hash in
            calls.append("attest")
            #expect(supplied == key && hash.count == 32)
            return Data([42])
        }, register: { original, supplied, bytes in
            calls.append("register")
            #expect(original.operationID == operation && supplied == key && bytes == Data([42]))
        }, isCurrent: { true })
        #expect(calls == ["challenge", "claim", "generate", "attest", "register"])
    }
}
