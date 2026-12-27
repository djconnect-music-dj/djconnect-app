import CryptoKit
import Foundation
import Testing
@testable import DJConnectCore

@Suite struct OrdinaryHostWakeWireTests {
    private typealias JSON = DirectRichWireJSON

    private var now: Int64 = 1_800_000_000_000
    private var operation = "11111111-2222-4333-8444-555555555555"
    private let consent = "11111111-2222-4333-8444-666666666666"
    private let offerID = "11111111-2222-4333-8444-888888888888"
    private let roleID = "11111111-2222-4333-8444-999999999999"
    private let successorID = "11111111-2222-4333-8444-dddddddddddd"
    private let hostInstallation = "11111111-2222-4333-8444-aaaaaaaaaaaa"
    private let nativeKey = Data(repeating: 78, count: 32).base64EncodedString()
    private let neutralKey = Data(repeating: 75, count: 32).base64EncodedString()
    private let authorization = String(repeating: "a", count: 64)
    private let coreThumbprint = String(repeating: "b", count: 64)
    private let receiptDigest = String(repeating: "d", count: 64)
    private let sessionDigest = "9b8e66e741200b33a7714f85434938b6269bcf44a9c1768f9f37b3e9cf0fe606"
    private let originDigest = "da2c907150f7fe0cd4dd12d7570e92131ef7cf0fe0c54d0f9f9dd75bb9a8f1e1"
    private let originChallengeID = "11111111-2222-4333-8444-777777777777"
    private let origin = URL(string: "https://ha.example.test")!

    private var expected: OrdinaryHostWakeWire.Expected {
        .init(pairing: .init(installation: "install", credential: "credential", generation: "generation",
            operation: "paired-transport", coreThumbprint: String(repeating: "e", count: 64), expiresAt: now + 60_000),
            selectedOrigin: origin, session: "session-17", purpose: "11111111-2222-4333-8444-bbbbbbbbbbbb", authorizationDigest: authorization,
            purposeExpiresAt: now + 20_000, consentRevision: 7, consentGeneration: consent,
            platform: "ipados", environment: "sandbox", build: "40575")
    }

    private var original: [String: JSON] {
        ["version": .integer(1), "operation_id": .string(operation), "transport_operation_id": .string("paired-transport"),
            "platform": .string("ipados"), "apns_environment": .string("sandbox"), "consent_generation": .string(consent),
            "session_binding_sha256": .string(sessionDigest), "original_authorize_request_sha256": .string(authorization),
            "role_core_key_thumbprint": .string(coreThumbprint), "issued_at_ms": .integer(now), "expires_at_ms": .integer(now + 15_000)]
    }

    private var witnessChallenge: [String: JSON] {
        ["version": .integer(1), "audience": .string("djconnect-host-wake-ordinary-consent"), "first_role": .bool(true),
            "transport_operation_id": .string("paired-transport"), "operation_id": .string(operation),
            "install_credential_id": .string("credential"), "ha_install_id": .string("install"), "pairing_generation": .string("generation"),
            "paired_transport_sha256": .string(String(repeating: "c", count: 64)),
            "challenge_id": .string("11111111-2222-4333-8444-777777777777"),
            "challenge_nonce": .string(String(repeating: "A", count: 43)), "expires_at_ms": .integer(now + 4000)]
    }

    private var roleChallenge: [String: JSON] {
        ["version": .integer(1), "offer_id": .string(offerID), "role_operation_id": .string(roleID),
            "platform": .string("ipados"), "apns_environment": .string("sandbox"), "host_bundle_id": .string("dev.djconnect.ios"),
            "host_installation_id": .string(hostInstallation), "native_key_id_b64": .string(nativeKey), "signed_bundle_build": .string("40575"),
            "signed_environment_receipt_sha256": .string(receiptDigest), "nonce": .string(String(repeating: "A", count: 43)),
            "expires_at_ms": .integer(now + 14_000)]
    }

    private var receipt: [String: JSON] {
        ["version": .integer(1), "state": .string("verified"), "role_operation_id": .string(roleID), "offer_id": .string(offerID),
            "platform": .string("ipados"), "apns_environment": .string("sandbox"), "host_installation_id": .string(hostInstallation),
            "native_key_id_b64": .string(nativeKey), "signed_environment_receipt_sha256": .string(receiptDigest),
            "session_binding_sha256": .string(sessionDigest), "consent_generation": .string(consent),
            "original_authorize_request_sha256": .string(authorization), "role_core_key_thumbprint": .string(coreThumbprint),
            "expires_at_ms": .integer(now + 14_000)]
    }

    private func reply(_ original: [String: JSON], _ challenge: [String: JSON]) throws -> Data {
        try JSON.object(["version": .integer(1), "original": .object(original), "challenge": .object(challenge)]).canonicalData()
    }

    private func witness(_ original: [String: JSON]? = nil, _ challenge: [String: JSON]? = nil) throws
        -> OrdinaryHostWakeWire.Witness {
        try .init(reply(original ?? self.original, challenge ?? witnessChallenge), expected: expected, started: .now, now: now)
    }

    private var offerFields: [String: JSON] {
        ["version": .integer(1), "state": .string("verified"), "operation_id": .string(operation),
            "expires_at_ms": .integer(now + 15_000), "offer": .object(["version": .integer(1), "state": .string("offered"),
                "offer_id": .string(offerID), "expires_at_ms": .integer(now + 15_000)])]
    }

    private func offer() throws -> OrdinaryHostWakeWire.Offer {
        try .init(JSON.object(offerFields).canonicalData(), witness: witness(), now: now)
    }

    private func role(_ original: [String: JSON]? = nil, _ challenge: [String: JSON]? = nil) throws -> OrdinaryHostWakeWire.Role {
        try .init(reply(original ?? self.original, challenge ?? roleChallenge), offer: offer(), nativeKey: nativeKey,
            hostInstallation: hostInstallation, now: now)
    }

    @Test func verifiedWitnessNeedsItsOwnCurrentRelayOfferBeforeRoleEnrollment() throws {
        let currentWitness = try witness()
        var witnessOnly = offerFields
        witnessOnly.removeValue(forKey: "offer")
        let legacyReadiness: [String: JSON] = ["contract_version": .integer(1), "ready": .bool(true)]
        var foreignWitness = offerFields
        foreignWitness["operation_id"] = .string(roleID)
        for reply in [witnessOnly, legacyReadiness, foreignWitness] {
            #expect(throws: DJConnectError.self) {
                _ = try OrdinaryHostWakeWire.Offer(JSON.object(reply).canonicalData(), witness: currentWitness, now: now)
            }
        }
        #expect(throws: DJConnectError.self) {
            _ = try OrdinaryHostWakeWire.Offer(JSON.object(offerFields).canonicalData(), witness: currentWitness, now: now + 15_000)
        }
        #expect(try offer().request(nativeKey: nativeKey, neutralKey: neutralKey, hostInstallation: hostInstallation).isEmpty == false)
    }

    @Test func originalAndRoleUseTheAPITranscriptsAndClosedProofBodies() throws {
        let witness = try witness()
        let role = try role()
        let hash: (Data) -> String = { $0.map { String(format: "%02x", $0) }.joined() }
        #expect(hash(witness.clientDataHash) == "ad2765146eb5a4efd39a9e6ec6c9d832b53198551f52839064a59f77ba881e01")
        #expect(hash(role.clientDataHash) == "aa235d4e6151d866d2cfca682bf57cb75a9f9489690e9efd65d0d952a8cc6352")
        let publicSPKI = Data(repeating: 80, count: 91)
        let request = try #require(JSON.parse(expected.request(now: now), maximumBytes: 4096).object)
        #expect(Set(request.keys) == ["contract_version", "session_id", "purpose_id", "original_authorize_request_sha256",
            "consent_revision", "transport_operation_id", "platform", "apns_environment"])
        let confirm = try #require(JSON.parse(witness.confirm(key: neutralKey, publicSPKI: publicSPKI, assertion: Data([1])),
            maximumBytes: 4096).object)
        #expect(confirm["apple_proof"]?.object?["bundle_version"] == .string("40575"))
        let completed = try #require(JSON.parse(role.complete(key: neutralKey, publicSPKI: publicSPKI, assertion: Data([1]),
            attestation: Data([2])), maximumBytes: 4096).object)
        #expect(Set(completed.keys) == ["contract_version", "operation_id", "neutral_apple_proof", "native_attestation_b64"])
        #expect(completed["neutral_apple_proof"]?.object?["bundle_version"] == nil)
        #expect(try role.verify(JSON.object(receipt).canonicalData(), now: now).operationID == roleID)
    }

    private func completedRole(resuming: Bool) throws -> OrdinaryHostWakeWire.VerifiedRole {
        let saved = try JSON.array([.string(hostInstallation), .string(nativeKey)]).canonicalData()
        let reference = resuming ? try OrdinaryHostWakeWire.NativeReference(saved: saved) : nil
        var consentChallenge = witnessChallenge
        consentChallenge["first_role"] = .bool(!resuming)
        let consentWitness = try OrdinaryHostWakeWire.Witness(reply(original, consentChallenge), expected: expected,
            started: .now, resume: reference, now: now)
        let selected = try OrdinaryHostWakeWire.Offer(JSON.object(offerFields).canonicalData(), witness: consentWitness, now: now)
        var challenge = roleChallenge
        if resuming {
            challenge["resume"] = .bool(true)
            challenge["selected_ha_origin_sha256"] = .string(originDigest)
        }
        let verified = try OrdinaryHostWakeWire.Role(reply(original, challenge), offer: selected, nativeKey: nativeKey,
            hostInstallation: hostInstallation, now: now)
        return try verified.verify(JSON.object(receipt).canonicalData(), now: now)
    }

    private var successorOriginal: [String: JSON] {
        original.merging(["operation_id": .string(successorID), "expires_at_ms": .integer(now + 13_000)]) { _, new in new }
    }

    private var successorChallenge: [String: JSON] {
        witnessChallenge.merging(["operation_id": .string(successorID), "first_role": .bool(false),
            "challenge_id": .string("11111111-2222-4333-8444-eeeeeeeeeeee"),
            "challenge_nonce": .string("AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE")]) { _, new in new }
    }

    private var successorACK: [String: JSON] {
        ["version": .integer(1), "state": .string("verified"),
            "operation_id": .string(successorID), "expires_at_ms": .integer(now + 13_000)]
    }

    private func verifiedSuccessor(for role: OrdinaryHostWakeWire.VerifiedRole) throws -> OrdinaryHostWakeWire.VerifiedSuccessor {
        let successor = try OrdinaryHostWakeWire.Successor(reply(successorOriginal, successorChallenge), role: role, now: now)
        return try successor.verify(JSON.object(successorACK).canonicalData(), now: now)
    }

    @Test func successorRequiresFreshOperationAndUnchangedPairConsentAndRole() throws {
        let verified = try completedRole(resuming: false)
        func check(_ original: [String: JSON], _ challenge: [String: JSON]) throws -> OrdinaryHostWakeWire.Successor {
            try .init(reply(original, challenge), role: verified, now: now)
        }
        let successor = try check(successorOriginal, successorChallenge)
        // Core host_wake_ordinary_wire.signing_transcripts still signs the Relay consent endpoint.
        let hash = successor.clientDataHash.map { String(format: "%02x", $0) }.joined()
        #expect(hash == "6cb8fcc30e3d2ee48780aca1b75c9c914c9109d52de8611bbf21600e69d4843e")
        #expect(successor.deadline.end == now + 4000)
        try successor.verify(JSON.object(successorACK).canonicalData(), now: now)
        var replay = successorOriginal
        var replayChallenge = successorChallenge
        replay["operation_id"] = .string(operation)
        replayChallenge["operation_id"] = .string(operation)
        #expect(throws: DJConnectError.self) { _ = try check(replay, replayChallenge) }
        for (field, value) in [("role_core_key_thumbprint", .string(authorization)),
            ("session_binding_sha256", .string(authorization)), ("consent_generation", .string(operation)),
            ("original_authorize_request_sha256", .string(receiptDigest)), ("apns_environment", .string("production")),
            ("expires_at_ms", .integer(verified.expiresAt + 1))] as [(String, JSON)] {
            let altered = successorOriginal.merging([field: value]) { _, new in new }
            #expect(throws: DJConnectError.self) { _ = try check(altered, successorChallenge) }
        }
        for (field, value) in [("first_role", .bool(true)), ("operation_id", .string(operation)),
            ("paired_transport_sha256", .string(receiptDigest)), ("pairing_generation", .string("replacement")),
            ("install_credential_id", .string("other")), ("expires_at_ms", .integer(now + 5001))] as [(String, JSON)] {
            let altered = successorChallenge.merging([field: value]) { _, new in new }
            #expect(throws: DJConnectError.self) { _ = try check(successorOriginal, altered) }
        }
        for (field, value) in [("operation_id", .string(operation)), ("operation_id", .string(roleID)),
            ("state", .string("offered")), ("expires_at_ms", .integer(now)),
            ("expires_at_ms", .integer(now + 13_001)), ("offer", .object([:]))] as [(String, JSON)] {
            let altered = successorACK.merging([field: value]) { _, new in new }
            #expect(throws: DJConnectError.self) { _ = try successor.verify(JSON.object(altered).canonicalData(), now: now) }
        }
        #expect(throws: DJConnectError.self) {
            _ = try successor.verify(JSON.object(successorACK).canonicalData(), now: now + 4000)
        }
    }

    private var pairedOriginOriginal: [String: JSON] {
        ["version": .integer(1), "ha_install_id": .string("install"), "transport_operation_id": .string("paired-transport"),
            "pairing_generation": .string("generation"), "role_operation_id": .string(roleID),
            "selected_ha_origin_sha256": .string(originDigest),
            "session_binding_sha256": .string(sessionDigest), "consent_generation": .string(consent),
            "original_authorize_request_sha256": .string(authorization), "issued_at_ms": .integer(now),
            "expires_at_ms": .integer(now + 12_000)]
    }

    private var pairedOriginChallenge: [String: JSON] {
        ["version": .integer(1), "audience": .string("djconnect-host-wake-ordinary-paired-origin"),
            "challenge_id": .string(originChallengeID),
            "nonce_b64url": .string(String(repeating: "A", count: 43)), "expires_at_ms": .integer(now + 4000)]
    }

    private var pairedOriginACK: [String: JSON] {
        ["version": .integer(1), "state": .string("verified"),
            "challenge_id": .string(originChallengeID), "selected_ha_origin_sha256": .string(originDigest),
            "expires_at_ms": .integer(now + 12_000)]
    }

    @Test func pairedOriginUsesCanonicalTLSOriginAndAgreedProofBytes() throws {
        let local = try #require(URL(string: "https://HA.Example.Test:443/"))
        let digest = try OrdinaryHostWakeWire.OriginWitness.originDigest(local)
        #expect(digest == originDigest)
        let otherPort = try #require(URL(string: "https://ha.example.test:8123/"))
        #expect(try OrdinaryHostWakeWire.OriginWitness.originDigest(otherPort) != digest)
        let exactRole = try role().verify(JSON.object(receipt).canonicalData(), now: now)
        let witness = try OrdinaryHostWakeWire.OriginWitness(challenge: pairedOriginChallenge, original: pairedOriginOriginal,
            role: exactRole, selectedOrigin: local, now: now)
        let hash = witness.clientDataHash.map { String(format: "%02x", $0) }.joined()
        #expect(hash == "2d903a1689ecc3291a9d2d5a27bf9256a586f0b67941c0528d2922499dcb44fd")
    }

    @Test func pairedOriginRejectsReplacementTLSRouteRoleAndProviderFields() throws {
        let exactRole = try role().verify(JSON.object(receipt).canonicalData(), now: now)
        for raw in ["http://ha.example.test", "https://ha.example.test/api", "https://ha.example.test?x=1",
                    "https://user@ha.example.test", "https://ha.example.test/#title"] {
            let url = try #require(URL(string: raw))
            #expect(throws: DJConnectError.self) { _ = try OrdinaryHostWakeWire.OriginWitness.originDigest(url) }
        }
        let swapped = try #require(URL(string: "https://other.example.test"))
        #expect(throws: DJConnectError.self) {
            _ = try OrdinaryHostWakeWire.OriginWitness(challenge: pairedOriginChallenge, original: pairedOriginOriginal,
                role: exactRole, selectedOrigin: swapped, now: now)
        }
        let changes: [(String, JSON)] = [("ha_install_id", .string("foreign-install")), ("role_operation_id", .string(operation)),
            ("consent_generation", .string(operation)), ("selected_ha_origin_sha256", .string(authorization)),
            ("deployment_policy_sha256", .string(receiptDigest)), ("expires_at_ms", .integer(now + 14_001))]
        for (field, value) in changes {
            let original = pairedOriginOriginal.merging([field: value]) { _, new in new }
            #expect(throws: DJConnectError.self) {
                _ = try OrdinaryHostWakeWire.OriginWitness(challenge: pairedOriginChallenge, original: original,
                    role: exactRole, selectedOrigin: origin, now: now)
            }
        }
        let lateChallenge = pairedOriginChallenge.merging(["expires_at_ms": .integer(now + 5001)]) { _, new in new }
        #expect(throws: DJConnectError.self) {
            _ = try OrdinaryHostWakeWire.OriginWitness(challenge: lateChallenge, original: pairedOriginOriginal,
                role: exactRole, selectedOrigin: origin, now: now)
        }
    }

    @Test func pairedOriginACKRequiresExactOriginalExpiryAndChallenge() throws {
        let exactRole = try role().verify(JSON.object(receipt).canonicalData(), now: now)
        let successor = try verifiedSuccessor(for: exactRole)
        let witness = try OrdinaryHostWakeWire.OriginWitness(reply(pairedOriginOriginal, pairedOriginChallenge),
            role: exactRole, selectedOrigin: origin, now: now)
        let ack = try JSON.object(pairedOriginACK).canonicalData()
        let verified = try witness.verify(ack, successor: successor, now: now)
        #expect(verified.roleOperationID == roleID)
        #expect(verified.expiresAt == now + 12_000)
        for (field, value) in [("expires_at_ms", .integer(now + 4000)), ("challenge_id", .string(operation)),
            ("selected_ha_origin_sha256", .string(authorization)), ("state", .string("registered")),
            ("registration_id", .string(operation))] as [(String, JSON)] {
            let altered = pairedOriginACK.merging([field: value]) { _, new in new }
            #expect(throws: DJConnectError.self) {
                _ = try witness.verify(JSON.object(altered).canonicalData(), successor: successor, now: now)
            }
        }
        #expect(throws: DJConnectError.self) {
            _ = try witness.verify(ack, successor: successor, now: now + 4000)
        }
        var other = self
        other.operation = "11111111-2222-4333-8444-000000000001"
        let otherRole = try other.completedRole(resuming: true)
        #expect(otherRole.operationID == exactRole.operationID)
        #expect(otherRole.witnessOperationID != exactRole.witnessOperationID)
        let foreign = try other.verifiedSuccessor(for: otherRole)
        #expect(throws: DJConnectError.self) {
            _ = try witness.verify(ack, successor: foreign, now: now)
        }
        let extended: [String: JSON] = ["expires_at_ms": .integer(now + 13_001)]
        let extendedOriginal = pairedOriginOriginal.merging(extended) { _, new in new }
        let extendedACK = pairedOriginACK.merging(extended) { _, new in new }
        let longer = try OrdinaryHostWakeWire.OriginWitness(reply(extendedOriginal, pairedOriginChallenge),
            role: exactRole, selectedOrigin: origin, now: now)
        #expect(throws: DJConnectError.self) {
            _ = try longer.verify(JSON.object(extendedACK).canonicalData(), successor: successor, now: now)
        }
    }

    @Test func targetProofRequiresTheOriginalActivityScopeAndUIKitToken() throws {
        let role = try role().verify(JSON.object(receipt).canonicalData(), now: now)
        let originWitness = try OrdinaryHostWakeWire.OriginWitness(reply(pairedOriginOriginal, pairedOriginChallenge),
            role: role, selectedOrigin: origin, now: now)
        let verifiedOrigin = try originWitness.verify(JSON.object(pairedOriginACK).canonicalData(),
            successor: verifiedSuccessor(for: role), now: now)
        let token = Data(repeating: 71, count: 32)
        let tokenHash = OrdinaryLiveActivityTargetProof.hex(Data(SHA256.hash(data: token)))
        let generation = "original-live-activity-generation"
        let targetID = "11111111-2222-4333-8444-cccccccccccc"
        let hash = JSON.string(String(repeating: "a", count: 64))
        let target: [String: JSON] = [
            "version": .string("djc-host-app-wake-native/1"), "core_purpose_id": .string(expected.purpose),
            "operation_id": .string(targetID), "generation": .string(generation), "revision": .integer(1),
            "token_role": .string("host_app_wake"), "target": .object(["host_bundle_id": .string("dev.djconnect.ios"),
                "installation_id": .string(hostInstallation)]), "platform": .string("ipados"), "apns_environment": .string("sandbox"),
            "paired_subject_binding_sha256": hash, "owner_binding": hash, "device_binding": hash, "source_binding": hash,
            "selected_ha_origin_sha256": .string(originDigest), "identity_policy_sha256": hash, "deployment_policy_sha256": hash,
            "native_key_id_b64": .string(nativeKey), "native_token_sha256": .string(tokenHash),
            "original_wake_issued_at_ms": .integer(now), "original_wake_expires_at_ms": .integer(now + 19_000),
            "original_display_expires_at_ms": .integer(expected.purposeExpiresAt),
        ]
        let challenge: [String: JSON] = ["challenge_id": .string(originChallengeID),
            "nonce_b64url": .string(String(repeating: "A", count: 43)), "captured_at_ms": .integer(now),
            "expires_at_ms": .integer(now + 3000)]
        func proof(_ candidate: [String: JSON], leaseEnd: Int64? = nil, witness: [String: JSON]? = nil,
                   selectedRole: OrdinaryHostWakeWire.VerifiedRole? = nil) throws -> OrdinaryHostWakeWire.TargetProof {
            let retainedChallenge = leaseEnd.map { challenge.merging(["lease_expires_at_ms": .integer($0)]) { _, new in new } } ?? challenge
            return try .init(JSON.object(["version": .integer(1), "role_operation_id": .string(roleID),
                "native_original": .object(candidate), "current_witness": .object(witness ?? successorOriginal),
                "challenge": .object(retainedChallenge)].merging(leaseEnd == nil ? [:] : ["retain_session": .bool(true)]) { _, new in new })
                .canonicalData(), role: selectedRole ?? role, origin: verifiedOrigin,
                generation: generation, token: token, retainSession: leaseEnd != nil, now: now)
        }
        let verified = try proof(target)
        let confirm = try verified.confirm(token: token, assertion: Data([1]))
        #expect(try JSON.parse(confirm, maximumBytes: 8192).object?["operation_id"] == .string(operation))
        #expect(throws: DJConnectError.self) {
            _ = try verified.confirm(token: Data(repeating: 72, count: 32), assertion: Data([1]))
        }
        for field in ["native_token_sha256", "selected_ha_origin_sha256", "generation", "apns_environment"] {
            #expect(throws: DJConnectError.self) { _ = try proof(target.merging([field: hash]) { _, new in new }) }
        }
        for (field, value) in [("operation_id", .string("11111111-2222-4333-8444-000000000002")),
            ("issued_at_ms", .integer(now - 1)), ("expires_at_ms", .integer(now + 12_999))] as [(String, JSON)] {
            let altered = successorOriginal.merging([field: value]) { _, new in new }
            #expect(throws: DJConnectError.self) { _ = try proof(target, witness: altered) }
        }
        var other = self
        other.operation = "11111111-2222-4333-8444-000000000003"
        let otherRole = try other.completedRole(resuming: true)
        #expect(throws: DJConnectError.self) { _ = try proof(target, selectedRole: otherRole) }
        let acknowledged: [String: JSON] = ["version": .string("djc-host-app-wake/1"),
            "purpose_id": .string(expected.purpose), "operation_id": .string(targetID), "state": .string("registered"),
            "generation": .string(generation), "revision": .integer(1), "expires_at_ms": .integer(now + 19_000),
            "transport_expires_at_ms": .null, "operation_state": .string("registered"), "provider_status": .null]
        #expect(try verified.verify(JSON.object(acknowledged).canonicalData(), now: now).purpose == expected.purpose)
        let lease = now + 18_000
        let retained = try proof(target, leaseEnd: lease)
        let retainedAck = acknowledged.merging(["transport_expires_at_ms": .integer(lease)]) { _, new in new }
        let start = ContinuousClock.now
        let accepted = try retained.verify(JSON.object(retainedAck).canonicalData(),
            localWorkEnd: start.advanced(by: .seconds(30)), now: now)
        #expect(accepted.purpose == expected.purpose)
        let elapsed = start.advanced(by: .seconds(19))
        var cycle = OrdinaryHostWakeWire.EnrollmentCycle()
        func prepare(at time: Int64, instant: ContinuousClock.Instant = .now, replacement: Data? = nil,
                     newGeneration: String? = nil, newPurpose: String? = nil) throws {
            try cycle.begin(purpose: newPurpose ?? expected.purpose, generation: newGeneration ?? generation,
                token: replacement ?? token, now: time, instant: instant)
        }
        try prepare(at: now)
        #expect(throws: CancellationError.self) { try prepare(at: now) }
        cycle.endPreparation() // local paired receipt had not been refreshed yet
        try prepare(at: now)
        try cycle.claimTarget()
        #expect(throws: CancellationError.self) { try cycle.claimTarget() }
        try cycle.registered(accepted)
        cycle.endPreparation()
        #expect(throws: CancellationError.self) { try prepare(at: lease - 1, instant: elapsed) }
        #expect(throws: CancellationError.self) { try prepare(at: lease, instant: start) }
        #expect(throws: CancellationError.self) { try prepare(at: lease, instant: elapsed, replacement: Data([1])) }
        #expect(throws: CancellationError.self) { try prepare(at: lease, instant: elapsed, newGeneration: "other") }
        #expect(throws: CancellationError.self) { try prepare(at: lease, instant: elapsed, newPurpose: "other") }
        #expect(throws: CancellationError.self) { try prepare(at: expected.purposeExpiresAt, instant: elapsed) }
        try prepare(at: lease, instant: elapsed)
        try cycle.claimTarget()
        cycle.endPreparation() // no ACK, even after the first lease elapsed
        #expect(throws: CancellationError.self) { try prepare(at: lease + 1, instant: elapsed) }
        #expect(throws: DJConnectError.self) { _ = try retained.verify(JSON.object(retainedAck).canonicalData(), now: now) }
        #expect(throws: DJConnectError.self) { _ = try proof(target, leaseEnd: now + 20_000) }
        #expect(throws: DJConnectError.self) {
            let wrong = acknowledged.merging(["operation_id": .string(operation)]) { _, new in new }
            _ = try verified.verify(JSON.object(wrong).canonicalData(), now: now)
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func pairedOriginExchangeRenewsAfterRoleCompletionAndDoesNotReplayConfirm(resuming: Bool) async throws {
        var fixture = self
        fixture.now = OrdinaryHostWakeWire.wallNow
        let exactRole = try fixture.completedRole(resuming: resuming)
        let renewal = try fixture.reply(fixture.successorOriginal, fixture.successorChallenge)
        let renewalHash = try OrdinaryHostWakeWire.Successor(renewal, role: exactRole, now: fixture.now).clientDataHash
        let renewed = try JSON.object(fixture.successorACK).canonicalData()
        let foreign = try JSON.object(fixture.successorACK.merging(["operation_id": .string(operation)]) { _, new in new })
            .canonicalData()
        let challenge = try fixture.reply(fixture.pairedOriginOriginal, fixture.pairedOriginChallenge)
        let originHash = try OrdinaryHostWakeWire.OriginWitness(challenge, role: exactRole, selectedOrigin: origin,
            now: fixture.now).clientDataHash
        #expect(renewalHash != originHash)
        let ack = try JSON.object(fixture.pairedOriginACK).canonicalData()
        let spki = Data(repeating: 80, count: 91)
        let originProof: [String: JSON] = ["key_id_b64": .string(neutralKey),
            "public_key_spki_b64": .string(spki.base64EncodedString()), "assertion_b64": .string("AQ==")]
        let renewalProof = originProof.merging(["bundle_version": .string(expected.build),
            "assertion_b64": .string("Ag==")]) { _, new in new }
        enum Outcome { case success, invalidRenewal, lostRenewal, lostOrigin }
        for outcome in [Outcome.success, .invalidRenewal, .lostRenewal, .lostOrigin] {
            let proof = OrdinaryHostWakeOriginProof(role: exactRole, origin: origin, neutralKeyID: neutralKey,
                publicSPKI: spki, current: { true }) { hash in
                    if hash == renewalHash { return Data([2]) }
                    #expect(hash == originHash)
                    return Data([1])
                }
            var phases: [OrdinaryHostWakeWire.Phase] = []
            let exchange: (OrdinaryHostWakeWire.Phase, Data, @escaping @MainActor @Sendable () -> Bool) async throws -> Data = {
                phase, body, isCurrent in
                #expect(isCurrent())
                phases.append(phase)
                let fields = try #require(JSON.parse(body, maximumBytes: 4096).object)
                var expected: [String: JSON] = ["contract_version": .integer(1), "operation_id": .string(operation)]
                switch phase {
                case .renewChallenge:
                    #expect(fields == expected)
                    return renewal
                case .renewConfirm:
                    expected["apple_proof"] = .object(renewalProof)
                    #expect(fields == expected)
                    if outcome == .lostRenewal { throw URLError(.networkConnectionLost) }
                    return outcome == .invalidRenewal ? foreign : renewed
                case .originChallenge:
                    #expect(fields == expected)
                    return challenge
                case .originConfirm:
                    expected["apple_proof"] = .object(originProof)
                    #expect(fields == expected)
                    if outcome == .lostOrigin { throw URLError(.networkConnectionLost) }
                    return ack
                default:
                    throw DJConnectError.invalidResponse
                }
            }
            switch outcome {
            case .success:
                let verified = try await proof.verify(exchange: exchange)
                #expect(verified.deadline.isCurrent)
                #expect(verified.roleOperationID == roleID)
            case .invalidRenewal:
                await #expect(throws: DJConnectError.self) { _ = try await proof.verify(exchange: exchange) }
            case .lostRenewal, .lostOrigin:
                await #expect(throws: URLError.self) { _ = try await proof.verify(exchange: exchange) }
            }
            await #expect(throws: CancellationError.self) { _ = try await proof.verify(exchange: exchange) }
            var expectedPaths = ["witness/renew/challenge", "witness/renew/confirm"]
            if outcome == .success || outcome == .lostOrigin {
                expectedPaths += ["origin/challenge", "origin/confirm"]
            }
            #expect(phases.map(\.rawValue) == expectedPaths)
        }
    }

    @Test func resumptionRequiresTheExistingKeyAndFreshPairEvidenceAndNeverFallsBackToAttestation() throws {
        let saved = try JSON.array([.string(hostInstallation), .string(nativeKey)]).canonicalData()
        let reference = try OrdinaryHostWakeWire.NativeReference(saved: saved)
        for malformed: JSON in [.array([]), .array([.string(hostInstallation)]),
                .array([.string(hostInstallation), .string("bad")]),
                .array([.string("other"), .string(nativeKey)]),
                .array([.string(hostInstallation), .string(nativeKey), .bool(true)])] {
            #expect(throws: DJConnectError.self) {
                _ = try OrdinaryHostWakeWire.NativeReference(saved: malformed.canonicalData())
            }
        }
        var challenge = witnessChallenge
        challenge["first_role"] = .bool(false)
        #expect(throws: DJConnectError.self) { _ = try witness(nil, challenge) }
        #expect(throws: DJConnectError.self) {
            _ = try OrdinaryHostWakeWire.Witness(reply(original, witnessChallenge), expected: expected,
                started: .now, resume: reference, now: now)
        }
        let retained = try OrdinaryHostWakeWire.Witness(reply(original, challenge), expected: expected,
            started: .now, resume: reference, now: now)
        let offer = try OrdinaryHostWakeWire.Offer(JSON.object(offerFields).canonicalData(), witness: retained, now: now)
        let request = try #require(JSON.parse(offer.request(nativeKey: nativeKey, neutralKey: neutralKey,
            hostInstallation: hostInstallation), maximumBytes: 4096).object)
        #expect(request["resume"] == .bool(true))
        #expect(request["selected_ha_origin_sha256"] == .string(originDigest))
        #expect(request["role_operation_id"] == nil)
        #expect(throws: DJConnectError.self) {
            _ = try offer.request(nativeKey: nativeKey, neutralKey: neutralKey, hostInstallation: operation)
        }
        let resumed = roleChallenge.merging(["resume": .bool(true),
            "selected_ha_origin_sha256": .string(originDigest)]) { _, new in new }
        func checked(_ challenge: [String: JSON]) throws -> OrdinaryHostWakeWire.Role {
            try .init(reply(original, challenge), offer: offer, nativeKey: nativeKey,
                      hostInstallation: hostInstallation, now: now)
        }
        #expect(throws: DJConnectError.self) { _ = try checked(roleChallenge) }
        #expect(throws: DJConnectError.self) { _ = try role(nil, resumed) }
        for (field, value) in [("resume", .bool(false)), ("selected_ha_origin_sha256", .string(authorization)),
            ("native_key_id_b64", .string(neutralKey)), ("host_installation_id", .string(operation)),
            ("expires_at_ms", .integer(now)), ("previous_role_operation_id", .string(roleID))] as [(String, JSON)] {
            #expect(throws: DJConnectError.self) { _ = try checked(resumed.merging([field: value]) { _, new in new }) }
        }
        let verified = try checked(resumed)
        let transcript = try JSON.array([.string("DJC-HOST-WAKE-ORDINARY-NATIVE-ROLE-RESUME-V1"), .string("POST"),
            .string("/v1/push/host-app-wake/enrollment/ordinary/native/complete"),
            .object(resumed), .object(original)]).canonicalData()
        #expect(verified.clientDataHash == Data(SHA256.hash(data: transcript)))
        let publicSPKI = Data(repeating: 1, count: 91)
        let body = try #require(JSON.parse(verified.resume(key: neutralKey, publicSPKI: publicSPKI,
            assertion: Data([1]), nativeAssertion: Data([2])), maximumBytes: 4096).object)
        #expect(Set(body.keys) == ["contract_version", "operation_id", "neutral_apple_proof", "native_assertion_b64"])
        #expect(body["native_assertion_b64"] == .string("Ag=="))
        #expect(throws: DJConnectError.self) {
            _ = try verified.complete(key: neutralKey, publicSPKI: publicSPKI, assertion: Data([1]), attestation: Data([2]))
        }
        #expect(throws: DJConnectError.self) {
            _ = try role().resume(key: neutralKey, publicSPKI: publicSPKI, assertion: Data([1]), nativeAssertion: Data([2]))
        }
        #expect(throws: DJConnectError.self) {
            _ = try verified.resume(key: nativeKey, publicSPKI: publicSPKI, assertion: Data([1]), nativeAssertion: Data([2]))
        }
        #expect(throws: DJConnectError.self) {
            _ = try verified.resume(key: neutralKey, publicSPKI: publicSPKI, assertion: Data([1]),
                                    nativeAssertion: Data(repeating: 1, count: 2049))
        }
        #expect(try verified.verify(JSON.object(receipt).canonicalData(), now: now).operationID == roleID)
        for (field, value) in [("consent_generation", .string(operation)), ("session_binding_sha256", .string(authorization)),
                ("role_core_key_thumbprint", .string(authorization)),
                ("original_authorize_request_sha256", .string(coreThumbprint))] as [(String, JSON)] {
            let modified = receipt.merging([field: value]) { _, new in new }
            #expect(throws: DJConnectError.self) { _ = try verified.verify(JSON.object(modified).canonicalData(), now: now) }
        }
    }

    @Test func refusesWrongScopePredecessorKeyExpiryAndTargetClaims() throws {
        var altered = original
        for (field, value) in [("session_binding_sha256", .string(authorization)), ("consent_generation", .string(operation)),
            ("apns_environment", .string("production")), ("expires_at_ms", .integer(now + 15_001))] as [(String, JSON)] {
            altered[field] = value
            #expect(throws: DJConnectError.self) { _ = try witness(altered) }
            altered = original
        }
        var challenge = witnessChallenge
        challenge["first_role"] = .bool(false)
        #expect(throws: DJConnectError.self) { _ = try witness(nil, challenge) }
        challenge = witnessChallenge
        challenge["ha_install_id"] = .string("other-install")
        #expect(throws: DJConnectError.self) { _ = try witness(nil, challenge) }
        challenge = witnessChallenge
        challenge["expires_at_ms"] = .integer(now)
        #expect(throws: DJConnectError.self) { _ = try witness(nil, challenge) }
        #expect(throws: DJConnectError.self) {
            _ = try offer().request(nativeKey: neutralKey, neutralKey: neutralKey, hostInstallation: hostInstallation)
        }
        altered["consent_generation"] = .string(operation)
        #expect(throws: DJConnectError.self) { _ = try role(altered) }
        challenge = roleChallenge
        challenge["signed_bundle_build"] = .string("40574")
        #expect(throws: DJConnectError.self) { _ = try role(nil, challenge) }
        let role = try role()
        for (field, value) in [("state", .string("registered")), ("apns_token", .string("false-target")),
            ("expires_at_ms", .integer(now + 14_001)), ("signed_environment_receipt_sha256", .string(authorization))] as [(String, JSON)] {
            let modified = receipt.merging([field: value]) { _, new in new }
            #expect(throws: DJConnectError.self) { _ = try role.verify(JSON.object(modified).canonicalData(), now: now) }
        }
    }
}
