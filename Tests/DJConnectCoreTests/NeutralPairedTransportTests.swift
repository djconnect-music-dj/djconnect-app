import CryptoKit
import Foundation
import Testing
@testable import DJConnectCore
@testable import DJConnectUI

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
                       now: Int64, metadataOnly: Bool = false) throws -> NeutralPairedTransportChallenge {
        let bytes = try DirectRichWireJSON.object(["version": .integer(1), "challenge": .object(challenge),
                                                    "original": .object(original)]).canonicalData()
        return try .init(reply: bytes, installation: expectedInstallation, clientType: "ios",
                         environment: environment, started: .now, now: now, metadataOnly: metadataOnly)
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

    @Test func onlyExactUnsubmittedExpiryCanRequestAnotherChallenge() throws {
        for state in ["absent", "pending", "registered", "expired", "stale", "retired"] {
            let expiry: DirectRichWireJSON = state == "absent" ? .null : .integer(42)
            let status = try NeutralPairedTransportStatus(body: DirectRichWireJSON.object([
                "version": .integer(1), "state": .string(state), "expires_at_ms": expiry,
            ]).canonicalData())
            #expect(status.permitsNewChallenge(predecessorExpiry: 42, submitted: false,
                                               hasReceipt: false, hasEstablishedKey: false) == (state == "expired"))
            #expect(!status.permitsNewChallenge(predecessorExpiry: 43, submitted: false,
                                                hasReceipt: false, hasEstablishedKey: false))
            #expect(!status.permitsNewChallenge(predecessorExpiry: 42, submitted: true,
                                                hasReceipt: false, hasEstablishedKey: false))
            #expect(!status.permitsNewChallenge(predecessorExpiry: 42, submitted: false,
                                                hasReceipt: true, hasEstablishedKey: false))
            #expect(!status.permitsNewChallenge(predecessorExpiry: 42, submitted: false,
                                                hasReceipt: false, hasEstablishedKey: true))
        }
        for body in [
            #"{"version":1,"state":"absent","expires_at_ms":42}"#,
            #"{"version":1,"state":"expired","expires_at_ms":null}"#,
            #"{"version":1,"state":"expired","expires_at_ms":0}"#,
            #"{"version":1,"state":"expired","expires_at_ms":42,"ready":true}"#,
            #"{"version":1,"state":"restored","expires_at_ms":42}"#,
        ] {
            #expect(throws: DJConnectError.self) {
                _ = try NeutralPairedTransportStatus(body: Data(body.utf8))
            }
        }
    }

    @Test func successorNeedsFreshOperationAndUnchangedOriginalPair() throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let (oldChallenge, oldOriginal) = fields(now: now - 120_000)
        let previous = try parse(challenge: oldChallenge, original: oldOriginal, now: now, metadataOnly: true)
        #expect(!previous.isCurrent)

        var (nextChallenge, nextOriginal) = fields(now: now)
        nextChallenge["operation_id"] = .string("successor")
        nextOriginal["operation_id"] = .string("successor")
        let successor = try parse(challenge: nextChallenge, original: nextOriginal, now: now)
        #expect(successor.isSuccessor(of: previous))
        #expect(!successor.isSuccessor(of: successor))
        #expect(!(try parse(challenge: nextChallenge, original: nextOriginal, now: now,
                            metadataOnly: true).isSuccessor(of: previous)))
        for key in ["pair_binding", "owner_binding", "device_binding", "core_key_thumbprint", "pairing_generation"] {
            let changed = nextOriginal.merging([key: .string(String(repeating: "e", count: 64))]) { _, new in new }
            #expect(!(try parse(challenge: nextChallenge, original: changed, now: now).isSuccessor(of: previous)))
        }
        nextChallenge["install_credential_id"] = .string("replacement-credential")
        #expect(!(try parse(challenge: nextChallenge, original: nextOriginal, now: now).isSuccessor(of: previous)))
    }

    @Test func neutralEnrollmentUsesOnlyTheVerifiedRemoteOfTheCurrentPair() throws {
        let local = try #require(URL(string: "http://ha.local:8123"))
        let remote = try #require(URL(string: "https://ha.example"))
        let newlyAdvertised = try #require(URL(string: "https://other.example"))
        let saved = DJConnectNeutralHTTPSRoute(pairing: "own-pair", verifiedOrigin: remote)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: remote,
                                                  saved: saved, pairing: "own-pair") == remote)
        let normalizedRemote = try #require(URL(string: "https://HA.example:443/"))
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: normalizedRemote,
                                                  saved: saved, pairing: "own-pair") == remote)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: newlyAdvertised,
                                                  saved: saved, pairing: "own-pair") == nil)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: remote,
                                                  saved: nil, pairing: "own-pair") == nil)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: remote,
                                                  saved: saved, pairing: "replacement-pair") == nil)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: remote, configuredRemote: newlyAdvertised,
                                                  saved: nil, pairing: "own-pair") == remote)
        for raw in ["https://ha.example/next", "https://ha.example?forward=true",
                    "https://someone@ha.example", "https://ha.example:8443"] {
            let alternative = try #require(URL(string: raw))
            #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: alternative,
                                                      saved: saved, pairing: "own-pair") == nil)
        }
    }

    @Test func retainedAttestationPublicKeyMustMatchTheEstablishedAppleKeyID() throws {
        // Public self-signed P-256 fixture only. It is not an Apple receipt.
        let certificate = try #require(Data(base64Encoded: """
        MIIBfjCCASSgAwIBAgIUdzxtqTeO+qWxJKUvFWNiYmsqFlMwCgYIKoZIzj0EAwIw
        JTEjMCEGA1UEAwwaREpDb25uZWN0IHRlc3QgY2VydGlmaWNhdGUwHhcNMjYxMjA0
        MDg1NTEzWhcNMjYxMjA1MDg1NTEzWjAlMSMwIQYDVQQDDBpESkNvbm5lY3QgdGVz
        dCBjZXJ0aWZpY2F0ZTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABNIMku/wjHyd
        YpjO+VhLRttiINSmee8DPCngEXKzZPclTSp4uXgmYlPIY+FvNOADVaRsX+P5r/Jy
        U2vtQ7uOqPWjMjAwMB0GA1UdDgQWBBTvp90QfkS0crmF+4/zYOpmnv0l3jAPBgNV
        HRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIDLq+i0CfguSKYXjhnK1x+Co
        zQSHt57kkyDJBuPOc6ZuAiEAraxXA5Aon1v8se3T7imT2ojWuEExy2VwVzyC7Snj
        4sk=
        """, options: .ignoreUnknownCharacters))
        let publicSPKI = try #require(Data(base64Encoded:
            "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE0gyS7/CMfJ1imM75WEtG22Ig1KZ57wM8KeARcrNk9yVNKni5eCZiU8hj4W804ANVpGxf4/mv8nJTa+1Du46o9Q=="))
        let keyID = "nkAX+zWLVo05v6YXUIVKbVUovc5/H5DjgC3pHBM+2a4="

        func item(_ major: UInt8, _ body: Data) -> Data {
            let count = body.count
            let prefix: [UInt8] = count < 24 ? [major << 5 | UInt8(count)]
                : [major << 5 | 25, UInt8(count >> 8), UInt8(count & 255)]
            return Data(prefix) + body
        }
        func text(_ value: String) -> Data { item(3, Data(value.utf8)) }
        let fmt = text("fmt") + text("apple-appattest")
        let authentication = text("authData") + item(2, Data(repeating: 0, count: 100))
        let chain = text("x5c") + Data([0x82]) + item(2, certificate) + item(2, Data([1]))
        let statement = text("attStmt") + Data([0xA2]) + text("receipt") + item(2, Data([1])) + chain
        let valid = Data([0xA3]) + statement + authentication + fmt
        #expect(try NeutralAppAttestPublicEvidence.publicKey(attestation: valid, keyID: keyID) == publicSPKI)
        let duplicate = Data([0xA3]) + fmt + fmt + statement
        let missingReceipt = text("attStmt") + Data([0xA1]) + chain
        let incomplete = Data([0xA3]) + fmt + authentication + missingReceipt
        let malformedInputs: [Data] = [Data(valid.dropLast()), valid + Data([0]), duplicate, incomplete]
        for malformed in malformedInputs {
            #expect(throws: (any Error).self) {
                _ = try NeutralAppAttestPublicEvidence.publicKey(attestation: malformed, keyID: keyID)
            }
        }
        #expect(throws: (any Error).self) {
            _ = try NeutralAppAttestPublicEvidence.publicKey(attestation: valid,
                keyID: Data(repeating: 0, count: 32).base64EncodedString())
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
