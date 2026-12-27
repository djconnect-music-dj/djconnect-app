import CryptoKit
import Foundation

/// Enrollment or re-binding of the ordinary UIKit Host Wake role. Replies attest a
/// role for one current Live Activity purpose and never confer target readiness.
enum OrdinaryHostWakeWire {
    enum Phase: String {
        case witnessChallenge = "witness/challenge"
        case witnessConfirm = "witness/confirm"
        case roleChallenge = "role/challenge"
        case roleComplete = "role/complete"
        case renewChallenge = "witness/renew/challenge"
        case renewConfirm = "witness/renew/confirm"
        case originChallenge = "origin/challenge"
        case originConfirm = "origin/confirm"
        case targetChallenge = "target/challenge"
        case targetConfirm = "target/confirm"
    }

    static let path = "/api/djconnect/v1/push/native/live-activity/host-wake/"
    private static let apiPath = "/v1/push/host-app-wake/enrollment/ordinary/"
    private static let roleBindings = ["session_binding_sha256", "consent_generation",
        "original_authorize_request_sha256", "role_core_key_thumbprint"]
    private static let roleIdentity = ["role_operation_id", "offer_id", "apns_environment", "platform",
        "host_installation_id", "native_key_id_b64", "signed_environment_receipt_sha256"]

    struct Pairing: Equatable, Sendable {
        let installation: String
        let credential: String
        let generation: String
        let operation: String
        let coreThumbprint: String
        let expiresAt: Int64
    }

    struct Expected: Sendable {
        let pairing: Pairing
        let selectedOrigin: URL
        let session: String
        let purpose: String
        let authorizationDigest: String
        let purposeExpiresAt: Int64
        let consentRevision: Int64
        let consentGeneration: String
        let platform: String
        let environment: String
        let build: String

        func request(now: Int64 = wallNow) throws -> Data {
            guard Self.validID(session), DirectRichRequest.isUUID(purpose),
                  Self.validID(pairing.operation), validHash(authorizationDigest),
                  DirectRichRequest.isUUID(consentGeneration), consentRevision > 0,
                  purposeExpiresAt > now, pairing.expiresAt > now,
                  ["ios", "ipados"].contains(platform), ["sandbox", "production"].contains(environment),
                  DirectRichRequest.matches(build, "[1-9][0-9]{0,15}") else { throw DJConnectError.invalidResponse }
            return try body(["session_id": .string(session), "purpose_id": .string(purpose),
                "original_authorize_request_sha256": .string(authorizationDigest),
                "consent_revision": .integer(consentRevision), "transport_operation_id": .string(pairing.operation),
                "platform": .string(platform), "apns_environment": .string(environment)])
        }

        private static func validID(_ value: String) -> Bool {
            DirectRichRequest.matches(value, "[A-Za-z0-9_-]{1,128}")
        }
    }

    /// The pre-existing local claim contains only two references. It is not
    /// proof of a registered role or permission to replace a lost key.
    struct NativeReference: Sendable, Equatable {
        let installation: String
        let key: String

        init(saved: Data) throws {
            // This local Keychain format is a canonical two-string array.
            // Network envelopes remain subject to the object-only parser.
            guard saved.count <= 256, let fields = try? JSONDecoder().decode([String].self, from: saved),
                  fields.count == 2, DirectRichRequest.isUUID(fields[0]), validKey(fields[1]),
                  try DirectRichWireJSON.array(fields.map { .string($0) }).canonicalData() == saved
            else { throw DJConnectError.invalidResponse }
            installation = fields[0]
            key = fields[1]
        }
    }

    struct Witness: Sendable {
        fileprivate let pairedDigest: String
        fileprivate let resume: NativeReference?
        fileprivate let original: [String: DirectRichWireJSON]
        fileprivate let expected: Expected
        fileprivate let originalEnd: Int64
        fileprivate let ceiling: ContinuousClock.Instant
        let operation: String
        let clientDataHash: Data
        let deadline: Deadline

        init(_ data: Data, expected: Expected, started: ContinuousClock.Instant, resume: NativeReference? = nil,
             now: Int64 = wallNow) throws {
            try self.init(data, expected: expected, started: started, resume: resume, firstRole: resume == nil, now: now)
        }

        fileprivate init(_ data: Data, expected: Expected, started: ContinuousClock.Instant, resume: NativeReference?,
                         firstRole: Bool, now: Int64) throws {
            let known: [String: DirectRichWireJSON] = ["version": .integer(1),
                "transport_operation_id": .string(expected.pairing.operation), "platform": .string(expected.platform),
                "apns_environment": .string(expected.environment), "consent_generation": .string(expected.consentGeneration),
                "session_binding_sha256": .string(try DirectRichWireJSON.array([
                    .string("DJC-DIRECT-RICH-SESSION-V1"), .string(expected.session),
                ]).digest()), "original_authorize_request_sha256": .string(expected.authorizationDigest)]
            let nonceKnown: [String: DirectRichWireJSON] = ["version": .integer(1),
                "audience": .string("djconnect-host-wake-ordinary-consent"), "first_role": .bool(firstRole),
                "transport_operation_id": .string(expected.pairing.operation),
                "install_credential_id": .string(expected.pairing.credential), "ha_install_id": .string(expected.pairing.installation),
                "pairing_generation": .string(expected.pairing.generation)]
            let (original, challenge) = try envelope(data)
            guard exact(original, known, additional: ["operation_id", "role_core_key_thumbprint", "issued_at_ms", "expires_at_ms"]),
                  let operation = original["operation_id"]?.string, DirectRichRequest.isUUID(operation),
                  let thumbprint = original["role_core_key_thumbprint"]?.string, validHash(thumbprint),
                  thumbprint != expected.pairing.coreThumbprint,
                  let issued = original["issued_at_ms"]?.integer, let end = original["expires_at_ms"]?.integer,
                  issued > now - 15_000, issued <= now + 1000, end > max(now, issued), end <= issued + 15_000,
                  end <= min(expected.purposeExpiresAt, expected.pairing.expiresAt),
                  exact(challenge, nonceKnown.merging(["operation_id": .string(operation)], uniquingKeysWith: { first, _ in first }),
                    additional: ["paired_transport_sha256", "challenge_id", "challenge_nonce", "expires_at_ms"]),
                  let pairedDigest = challenge["paired_transport_sha256"]?.string, validHash(pairedDigest),
                  DirectRichRequest.isUUID(challenge["challenge_id"]?.string), validNonce(challenge["challenge_nonce"]?.string),
                  let challengeEnd = challenge["expires_at_ms"]?.integer, now < challengeEnd,
                  challengeEnd <= min(now + 5000, end) else { throw DJConnectError.invalidResponse }
            self.expected = expected
            self.pairedDigest = pairedDigest
            self.resume = resume
            self.operation = operation
            self.original = original
            originalEnd = end
            ceiling = started.advanced(by: .seconds(15))
            deadline = .init(end: challengeEnd, now: now, ceiling: ceiling)
            clientDataHash = try transcript("DJC-HOST-WAKE-ORDINARY-CONSENT-V1", "confirm", challenge, original)
        }

        func confirm(key: String, publicSPKI: Data, assertion: Data) throws -> Data {
            var proof = try appleProof(key: key, publicSPKI: publicSPKI, assertion: assertion)
            proof["bundle_version"] = .string(expected.build)
            return try body(["operation_id": .string(operation), "apple_proof": .object(proof)])
        }
    }

    struct Offer: Sendable {
        fileprivate let witness: Witness
        fileprivate let offerID: String
        fileprivate let end: Int64
        let deadline: Deadline

        init(_ data: Data, witness: Witness, now: Int64 = wallNow) throws {
            let known: [String: DirectRichWireJSON] = ["version": .integer(1), "state": .string("verified"),
                "operation_id": .string(witness.operation)]
            guard let reply = try DirectRichWireJSON.parse(data, maximumBytes: 4096).object,
                  exact(reply, known, additional: ["expires_at_ms", "offer"]),
                  let end = reply["expires_at_ms"]?.integer, now < end, end <= witness.originalEnd,
                  let offer = reply["offer"]?.object,
                  exact(offer, ["version": .integer(1), "state": .string("offered"), "expires_at_ms": .integer(end)],
                    additional: ["offer_id"]),
                  let offerID = offer["offer_id"]?.string, DirectRichRequest.isUUID(offerID)
            else { throw DJConnectError.invalidResponse }
            self.witness = witness
            self.offerID = offerID
            self.end = end
            deadline = .init(end: end, now: now, ceiling: witness.ceiling)
        }

        func request(nativeKey: String, neutralKey: String, hostInstallation: String) throws -> Data {
            guard validKey(nativeKey), nativeKey != neutralKey, DirectRichRequest.isUUID(hostInstallation)
            else { throw DJConnectError.invalidResponse }
            var request: [String: DirectRichWireJSON] = ["operation_id": .string(witness.operation),
                "native_key_id_b64": .string(nativeKey), "host_installation_id": .string(hostInstallation)]
            try bindResume(&request, nativeKey: nativeKey, hostInstallation: hostInstallation)
            return try body(request)
        }

        fileprivate func bindResume(_ fields: inout [String: DirectRichWireJSON], nativeKey: String,
                                    hostInstallation: String) throws {
            guard let reference = witness.resume else { return }
            guard nativeKey == reference.key, hostInstallation == reference.installation else {
                throw DJConnectError.invalidResponse
            }
            fields["resume"] = .bool(true)
            fields["selected_ha_origin_sha256"] = .string(try OriginWitness.originDigest(witness.expected.selectedOrigin))
        }
    }

    struct Role: Sendable {
        private let witness: Witness
        private let receiptBinding: [String: DirectRichWireJSON]
        private let end: Int64
        let clientDataHash: Data
        let deadline: Deadline

        init(_ data: Data, offer: Offer, nativeKey: String, hostInstallation: String,
             now: Int64 = wallNow) throws {
            let witness = offer.witness
            let expected = witness.expected
            var known: [String: DirectRichWireJSON] = ["version": .integer(1), "offer_id": .string(offer.offerID),
                "platform": .string(expected.platform), "apns_environment": .string(expected.environment),
                "host_bundle_id": .string("dev.djconnect.ios"), "host_installation_id": .string(hostInstallation),
                "native_key_id_b64": .string(nativeKey), "signed_bundle_build": .string(expected.build)]
            try offer.bindResume(&known, nativeKey: nativeKey, hostInstallation: hostInstallation)
            let (original, challenge) = try envelope(data)
            guard original == witness.original,
                  exact(challenge, known, additional: ["role_operation_id", "signed_environment_receipt_sha256", "nonce", "expires_at_ms"]),
                  DirectRichRequest.isUUID(challenge["role_operation_id"]?.string),
                  let receiptDigest = challenge["signed_environment_receipt_sha256"]?.string, validHash(receiptDigest),
                  validNonce(challenge["nonce"]?.string),
                  let end = challenge["expires_at_ms"]?.integer, now < end, end <= offer.end
            else { throw DJConnectError.invalidResponse }
            self.witness = witness
            self.end = end
            deadline = .init(end: end, now: now, ceiling: witness.ceiling)
            let domain = witness.resume == nil ? "DJC-HOST-WAKE-ORDINARY-NATIVE-ROLE-V1" :
                "DJC-HOST-WAKE-ORDINARY-NATIVE-ROLE-RESUME-V1"
            clientDataHash = try transcript(domain, "native/complete", challenge, original)
            var binding: [String: DirectRichWireJSON] = ["version": .integer(1), "state": .string("verified")]
            for field in roleIdentity { binding[field] = challenge[field] }
            for field in roleBindings { binding[field] = original[field] }
            receiptBinding = binding
        }

        func complete(key: String, publicSPKI: Data, assertion: Data, attestation: Data) throws -> Data {
            guard witness.resume == nil, (1...9216).contains(attestation.count) else { throw DJConnectError.invalidResponse }
            return try body(["operation_id": .string(witness.operation),
                "neutral_apple_proof": .object(try appleProof(key: key, publicSPKI: publicSPKI, assertion: assertion)),
                "native_attestation_b64": .string(attestation.base64EncodedString())])
        }

        func resume(key: String, publicSPKI: Data, assertion: Data, nativeAssertion: Data) throws -> Data {
            guard let reference = witness.resume, key != reference.key, (1...2048).contains(nativeAssertion.count)
            else { throw DJConnectError.invalidResponse }
            return try body(["operation_id": .string(witness.operation),
                "neutral_apple_proof": .object(try appleProof(key: key, publicSPKI: publicSPKI, assertion: assertion)),
                "native_assertion_b64": .string(nativeAssertion.base64EncodedString())])
        }

        func verify(_ data: Data, now: Int64 = wallNow) throws -> VerifiedRole {
            guard let reply = try DirectRichWireJSON.parse(data, maximumBytes: 4096).object,
                  exact(reply, receiptBinding, additional: ["expires_at_ms"]),
                  let expiresAt = reply["expires_at_ms"]?.integer, now < expiresAt, expiresAt <= end,
                  let id = reply["role_operation_id"]?.string,
                  let nativeKeyID = receiptBinding["native_key_id_b64"]?.string,
                  let hostInstallation = receiptBinding["host_installation_id"]?.string,
                  let thumbprint = witness.original["role_core_key_thumbprint"]?.string else { throw DJConnectError.invalidResponse }
            return .init(operationID: id, witnessOperationID: witness.operation, expiresAt: expiresAt, expected: witness.expected,
                deadline: .init(end: expiresAt, now: now, ceiling: witness.ceiling),
                nativeKeyID: nativeKeyID, hostInstallation: hostInstallation, coreThumbprint: thumbprint,
                pairedDigest: witness.pairedDigest)
        }
    }

    struct VerifiedRole: Sendable {
        let operationID: String
        let witnessOperationID: String
        let expiresAt: Int64
        let expected: Expected
        let deadline: Deadline
        let nativeKeyID: String
        fileprivate let hostInstallation: String
        fileprivate let coreThumbprint: String
        fileprivate let pairedDigest: String

        fileprivate init(operationID: String, witnessOperationID: String, expiresAt: Int64,
                         expected: Expected, deadline: Deadline, nativeKeyID: String,
                         hostInstallation: String, coreThumbprint: String, pairedDigest: String) {
            self.operationID = operationID
            self.witnessOperationID = witnessOperationID
            self.expiresAt = expiresAt
            self.expected = expected
            self.deadline = deadline
            self.nativeKeyID = nativeKeyID
            self.hostInstallation = hostInstallation
            self.coreThumbprint = coreThumbprint
            self.pairedDigest = pairedDigest
        }

        func originChallengeRequest() throws -> Data {
            try body(["operation_id": .string(witnessOperationID)])
        }

        func targetChallengeRequest(token: Data, retainSession: Bool = false) throws -> Data {
            guard (16...2048).contains(token.count), deadline.isCurrent else { throw DJConnectError.invalidResponse }
            var request: [String: DirectRichWireJSON] = ["operation_id": .string(witnessOperationID),
                "native_token_sha256": .string(OrdinaryLiveActivityTargetProof.hex(Data(SHA256.hash(data: token))))]
            if retainSession { request["retain_session"] = .bool(true) }
            return try body(request)
        }
    }

    /// Core routes both renewal requests by the first operation. The assertion
    /// covers the new operation. Neither is interchangeable with the role ID.
    struct Successor: Sendable {
        private let witness: Witness
        private let role: VerifiedRole
        let deadline: Deadline
        var clientDataHash: Data { witness.clientDataHash }

        init(_ data: Data, role: VerifiedRole, now: Int64 = wallNow) throws {
            let fresh = try Witness(data, expected: role.expected, started: .now, resume: nil, firstRole: false, now: now)
            guard fresh.operation != role.witnessOperationID, fresh.operation != role.operationID,
                  fresh.original["role_core_key_thumbprint"] == .string(role.coreThumbprint),
                  fresh.pairedDigest == role.pairedDigest, fresh.originalEnd <= role.expiresAt
            else { throw DJConnectError.invalidResponse }
            witness = fresh
            self.role = role
            deadline = .init(end: fresh.deadline.end, now: now, ceiling: role.deadline.monotonic)
        }

        func confirm(key: String, publicSPKI: Data, assertion: Data) throws -> Data {
            var proof = try appleProof(key: key, publicSPKI: publicSPKI, assertion: assertion)
            proof["bundle_version"] = .string(role.expected.build)
            return try body(["operation_id": .string(role.witnessOperationID), "apple_proof": .object(proof)])
        }

        @discardableResult
        func verify(_ data: Data, now: Int64 = wallNow) throws -> VerifiedSuccessor {
            let known: [String: DirectRichWireJSON] = ["version": .integer(1), "state": .string("verified"),
                "operation_id": .string(witness.operation)]
            guard now < deadline.end, let reply = try DirectRichWireJSON.parse(data, maximumBytes: 4096).object,
                  exact(reply, known, additional: ["expires_at_ms"]), let end = reply["expires_at_ms"]?.integer,
                  now < end, end <= witness.originalEnd else { throw DJConnectError.invalidResponse }
            return VerifiedSuccessor(original: witness.original, role: role, end: end, now: now)
        }
    }

    struct VerifiedSuccessor: Sendable {
        fileprivate let original: [String: DirectRichWireJSON]
        fileprivate let parent: String
        fileprivate let roleID: String
        let deadline: Deadline

        fileprivate init(original: [String: DirectRichWireJSON], role: VerifiedRole, end: Int64, now: Int64) {
            self.original = original
            parent = role.witnessOperationID
            roleID = role.operationID
            deadline = .init(end: end, now: now, ceiling: role.deadline.monotonic)
        }
    }

    /// Bilateral origin proof. The paired app asserts this exact
    /// tuple; the relay must separately verify Core against the same tuple.
    struct OriginWitness: Sendable {
        let clientDataHash: Data
        let deadline: Deadline
        private let challengeID: String
        private let originSHA256: String
        private let originalEnd: Int64
        private let role: VerifiedRole

        static func originDigest(_ url: URL) throws -> String {
            guard let origin = DJConnectClient.neutralPairedHTTPSOrigin(url) else { throw DJConnectError.invalidResponse }
            return SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        init(_ data: Data, role: VerifiedRole, selectedOrigin: URL, now: Int64 = wallNow) throws {
            let (original, challenge) = try envelope(data)
            try self.init(challenge: challenge, original: original, role: role, selectedOrigin: selectedOrigin, now: now)
        }

        init(challenge: [String: DirectRichWireJSON], original: [String: DirectRichWireJSON], role: VerifiedRole,
             selectedOrigin: URL, now: Int64 = wallNow) throws {
            let expected = role.expected
            let digest = try Self.originDigest(selectedOrigin)
            guard digest == (try Self.originDigest(expected.selectedOrigin)) else { throw DJConnectError.invalidResponse }
            let own: [String: DirectRichWireJSON] = ["version": .integer(1),
                "ha_install_id": .string(expected.pairing.installation),
                "transport_operation_id": .string(expected.pairing.operation),
                "pairing_generation": .string(expected.pairing.generation), "role_operation_id": .string(role.operationID),
                "selected_ha_origin_sha256": .string(digest),
                "session_binding_sha256": .string(try DirectRichWireJSON.array([
                    .string("DJC-DIRECT-RICH-SESSION-V1"), .string(expected.session),
                ]).digest()), "consent_generation": .string(expected.consentGeneration),
                "original_authorize_request_sha256": .string(expected.authorizationDigest)]
            guard exact(original, own, additional: ["issued_at_ms", "expires_at_ms"]),
                  let issued = original["issued_at_ms"]?.integer, let end = original["expires_at_ms"]?.integer,
                  issued > now - 15_000, issued <= now + 1000, end > max(now, issued), end <= issued + 15_000,
                  end <= min(role.expiresAt, expected.pairing.expiresAt, expected.purposeExpiresAt),
                  exact(challenge, ["version": .integer(1), "audience": .string("djconnect-host-wake-ordinary-paired-origin")],
                        additional: ["challenge_id", "nonce_b64url", "expires_at_ms"]),
                  let id = challenge["challenge_id"]?.string, DirectRichRequest.isUUID(id), validNonce(challenge["nonce_b64url"]?.string),
                  let challengeEnd = challenge["expires_at_ms"]?.integer,
                  now < challengeEnd, challengeEnd <= min(now + 5000, end) else { throw DJConnectError.invalidResponse }
            self.role = role
            challengeID = id
            originSHA256 = digest
            originalEnd = end
            deadline = .init(end: challengeEnd, now: now, ceiling: role.deadline.monotonic)
            let transcript = try DirectRichWireJSON.array([
                .string("DJC-HOST-WAKE-ORDINARY-PAIRED-ORIGIN-V1"), .object(challenge), .object(original),
            ]).canonicalData()
            clientDataHash = Data(SHA256.hash(data: transcript))
        }

        func confirm(key: String, publicSPKI: Data, assertion: Data) throws -> Data {
            try body(["operation_id": .string(role.witnessOperationID),
                "apple_proof": .object(try appleProof(key: key, publicSPKI: publicSPKI, assertion: assertion))])
        }

        func verify(_ data: Data, successor: VerifiedSuccessor, now: Int64 = wallNow) throws -> VerifiedOrigin {
            let known: [String: DirectRichWireJSON] = ["version": .integer(1), "state": .string("verified"),
                "challenge_id": .string(challengeID), "selected_ha_origin_sha256": .string(originSHA256),
                "expires_at_ms": .integer(originalEnd)]
            guard now < deadline.end, successor.parent == role.witnessOperationID, successor.roleID == role.operationID,
                  originalEnd <= successor.deadline.end,
                  let reply = try DirectRichWireJSON.parse(data, maximumBytes: 4096).object,
                  exact(reply, known, additional: []) else { throw DJConnectError.invalidResponse }
            return .init(challengeID: challengeID, originSHA256: originSHA256, expiresAt: originalEnd,
                roleOperationID: role.operationID, successor: successor,
                deadline: .init(end: originalEnd, now: now, ceiling: successor.deadline.monotonic))
        }
    }

    struct VerifiedOrigin: Sendable {
        let challengeID: String
        let originSHA256: String
        let expiresAt: Int64
        let roleOperationID: String
        fileprivate let successor: VerifiedSuccessor
        let deadline: Deadline

        fileprivate init(challengeID: String, originSHA256: String, expiresAt: Int64,
                         roleOperationID: String, successor: VerifiedSuccessor, deadline: Deadline) {
            self.successor = successor
            self.challengeID = challengeID
            self.originSHA256 = originSHA256
            self.expiresAt = expiresAt
            self.roleOperationID = roleOperationID
            self.deadline = deadline
        }
    }

    struct TargetProof: Sendable {
        private let role: VerifiedRole
        private let operation: String
        private let generation: String
        private let tokenDigest: Data
        private let wakeEnd: Int64
        private let registrationEnd: Int64
        private let leaseEnd: Int64?
        let deadline: Deadline
        let clientDataHash: Data

        init(_ data: Data, role: VerifiedRole, origin: VerifiedOrigin, generation: String,
             token: Data, retainSession: Bool = false, now: Int64 = wallNow) throws {
            let expected = role.expected
            let target: DirectRichWireJSON = .object(["host_bundle_id": .string("dev.djconnect.ios"),
                "installation_id": .string(role.hostInstallation)])
            let tokenDigest = Data(SHA256.hash(data: token))
            let native: [String: DirectRichWireJSON] = [
                "version": .string("djc-host-app-wake-native/1"), "core_purpose_id": .string(expected.purpose),
                "generation": .string(generation), "revision": .integer(1), "token_role": .string("host_app_wake"),
                "target": target, "platform": .string(expected.platform), "apns_environment": .string(expected.environment),
                "selected_ha_origin_sha256": .string(origin.originSHA256), "native_key_id_b64": .string(role.nativeKeyID),
                "native_token_sha256": .string(OrdinaryLiveActivityTargetProof.hex(tokenDigest)),
                "original_display_expires_at_ms": .integer(expected.purposeExpiresAt),
            ]
            let scope: [String: DirectRichWireJSON] = [
                "version": .integer(1), "transport_operation_id": .string(expected.pairing.operation),
                "platform": .string(expected.platform), "apns_environment": .string(expected.environment),
                "consent_generation": .string(expected.consentGeneration),
                "session_binding_sha256": .string(try DirectRichWireJSON.array([
                    .string("DJC-DIRECT-RICH-SESSION-V1"), .string(expected.session),
                ]).digest()), "original_authorize_request_sha256": .string(expected.authorizationDigest),
                "role_core_key_thumbprint": .string(role.coreThumbprint),
            ]
            let hashFields: Set<String> = ["paired_subject_binding_sha256", "owner_binding", "device_binding",
                "source_binding", "identity_policy_sha256", "deployment_policy_sha256"]
            guard origin.roleOperationID == role.operationID, (16...2048).contains(token.count),
                  let value = try DirectRichWireJSON.parse(data, maximumBytes: 8192).object,
                  exact(value, ["version": .integer(1), "role_operation_id": .string(role.operationID)],
                        additional: Set(["native_original", "current_witness", "challenge"] + (retainSession ? ["retain_session"] : []))),
                  !retainSession || value["retain_session"] == .bool(true),
                  let original = value["native_original"]?.object,
                  exact(original, native, additional: hashFields.union(["operation_id", "original_wake_issued_at_ms",
                        "original_wake_expires_at_ms"])),
                  hashFields.allSatisfy({ original[$0]?.string.map(validHash) == true }),
                  let operation = original["operation_id"]?.string, DirectRichRequest.isUUID(operation),
                  let issued = original["original_wake_issued_at_ms"]?.integer, issued > now - 15_000, issued <= now + 1000,
                  let wakeEnd = original["original_wake_expires_at_ms"]?.integer, wakeEnd > max(issued, now),
                  wakeEnd <= expected.purposeExpiresAt,
                  let witness = value["current_witness"]?.object,
                  exact(witness, scope, additional: ["operation_id", "issued_at_ms", "expires_at_ms"]),
                  let witnessID = witness["operation_id"]?.string, DirectRichRequest.isUUID(witnessID),
                  witnessID != role.witnessOperationID, origin.successor.parent == role.witnessOperationID,
                  witness == origin.successor.original,
                  let witnessStart = witness["issued_at_ms"]?.integer,
                  witnessStart > now - 15_000, witnessStart <= now + 1000,
                  let witnessEnd = witness["expires_at_ms"]?.integer, witnessEnd > max(now, witnessStart),
                  witnessEnd <= min(witnessStart + 15_000, expected.pairing.expiresAt, expected.purposeExpiresAt),
                  let challenge = value["challenge"]?.object,
                  Set(challenge.keys) == Set(["challenge_id", "nonce_b64url", "captured_at_ms", "expires_at_ms"] +
                        (retainSession ? ["lease_expires_at_ms"] : [])),
                  DirectRichRequest.isUUID(challenge["challenge_id"]?.string), validNonce(challenge["nonce_b64url"]?.string),
                  let captured = challenge["captured_at_ms"]?.integer, captured >= issued, captured <= now + 1000,
                  let end = challenge["expires_at_ms"]?.integer, end > max(now, captured),
                  end <= min(captured + 5000, origin.expiresAt, role.expiresAt, wakeEnd, witnessEnd)
            else { throw DJConnectError.invalidResponse }
            self.role = role
            self.operation = operation
            self.generation = generation
            self.tokenDigest = tokenDigest
            self.wakeEnd = wakeEnd
            registrationEnd = min(origin.expiresAt, role.expiresAt, wakeEnd, witnessEnd)
            let leaseEnd = challenge["lease_expires_at_ms"]?.integer
            if retainSession {
                guard let leaseEnd, now < leaseEnd, leaseEnd <= min(wakeEnd, expected.pairing.expiresAt) else {
                    throw DJConnectError.invalidResponse
                }
            }
            self.leaseEnd = leaseEnd
            deadline = .init(end: end, now: now, ceiling: origin.deadline.monotonic)
            let transcript = try DirectRichWireJSON.array([
                .string("DJC-HOST-WAKE-ORDINARY-TARGET-V1"), .string("POST"),
                .string(apiPath + "target/confirm"), .object(challenge), .object(original), .object(witness),
            ]).canonicalData()
            clientDataHash = Data(SHA256.hash(data: transcript))
        }

        func confirm(token: Data, assertion: Data) throws -> Data {
            guard (16...2048).contains(token.count), Data(SHA256.hash(data: token)) == tokenDigest,
                  (1...2048).contains(assertion.count) else {
                throw DJConnectError.invalidResponse
            }
            return try body(["operation_id": .string(role.witnessOperationID),
                "apns_token_b64": .string(token.base64EncodedString()),
                "native_assertion_b64": .string(assertion.base64EncodedString())])
        }

        func verify(_ data: Data, localWorkEnd: ContinuousClock.Instant? = nil, now: Int64 = wallNow) throws -> RegisteredTarget {
            let known: [String: DirectRichWireJSON] = [
                "version": .string("djc-host-app-wake/1"), "purpose_id": .string(role.expected.purpose),
                "operation_id": .string(operation), "state": .string("registered"),
                "generation": .string(generation), "revision": .integer(1), "expires_at_ms": .integer(wakeEnd),
                "transport_expires_at_ms": leaseEnd.map(DirectRichWireJSON.integer) ?? .null,
                "operation_state": .string("registered"), "provider_status": .null,
            ]
            guard now < deadline.end, let reply = try DirectRichWireJSON.parse(data, maximumBytes: 4096).object,
                  exact(reply, known, additional: []) else { throw DJConnectError.invalidResponse }
            if leaseEnd != nil, localWorkEnd == nil { throw DJConnectError.invalidResponse }
            return .init(purpose: role.expected.purpose, generation: generation, tokenDigest: tokenDigest,
                leaseEnd: leaseEnd, displayEnd: role.expected.purposeExpiresAt,
                deadline: .init(end: leaseEnd ?? registrationEnd, now: now, ceiling: localWorkEnd ?? role.deadline.monotonic))
        }
    }

    struct RegisteredTarget: Sendable {
        let purpose: String
        let generation: String
        fileprivate let tokenDigest: Data
        fileprivate let leaseEnd: Int64?
        fileprivate let displayEnd: Int64
        fileprivate let deadline: Deadline
        var isCurrent: Bool { deadline.isCurrent }

        // Expiration of a confirmed transport is distinct from losing a token,
        // closing the display or receiving an ambiguous registration response.
        func leaseElapsed(now: Int64 = wallNow, instant: ContinuousClock.Instant = .now) -> Bool {
            guard let leaseEnd, leaseEnd < displayEnd else { return false }
            return leaseEnd <= now && now < displayEnd && instant >= deadline.monotonic
        }
    }

    /// One local owner. Role and origin checks cannot install a target. A
    /// target challenge with no verified result is never replayed.
    struct EnrollmentCycle {
        private var previous: RegisteredTarget?
        private var preparing = false
        private var targetPending = false

        var leaseElapsed: Bool { previous?.leaseElapsed() == true }
        // Stop reads on the first clock boundary. A fresh enrollment still
        // requires both clocks and an independent foreground authority check.
        var transportEnded: Bool { previous?.isCurrent == false }

        mutating func begin(purpose: String, generation: String, token: Data,
                            now: Int64 = wallNow, instant: ContinuousClock.Instant = .now) throws {
            guard !preparing, !targetPending else { throw CancellationError() }
            if let previous {
                guard previous.leaseElapsed(now: now, instant: instant),
                      previous.purpose == purpose, previous.generation == generation,
                      previous.tokenDigest == Data(SHA256.hash(data: token)) else { throw CancellationError() }
            }
            preparing = true
        }

        mutating func endPreparation() { preparing = false }

        mutating func claimTarget() throws {
            guard preparing, !targetPending else { throw CancellationError() }
            targetPending = true
        }

        mutating func registered(_ receipt: RegisteredTarget) throws {
            guard preparing, targetPending, receipt.leaseEnd != nil else { throw CancellationError() }
            previous = receipt
            targetPending = false
        }
    }

    struct Deadline: Sendable {
        let end: Int64
        let monotonic: ContinuousClock.Instant

        fileprivate init(end: Int64, now: Int64, ceiling: ContinuousClock.Instant) {
            self.end = end
            monotonic = min(ceiling, .now.advanced(by: .milliseconds(end - now)))
        }

        var isCurrent: Bool { .now < monotonic && wallNow < end }
    }

    static var wallNow: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func validKey(_ value: String) -> Bool {
        guard let decoded = Data(base64Encoded: value), decoded.count == 32 else { return false }
        return decoded.base64EncodedString() == value
    }

    private static func validHash(_ value: String) -> Bool { DirectRichRequest.matches(value, "[a-f0-9]{64}") }

    private static func validNonce(_ value: String?) -> Bool {
        guard let value, DirectRichRequest.matches(value, "[A-Za-z0-9_-]{43}") else { return false }
        return validKey(value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=")
    }

    private static func exact(_ fields: [String: DirectRichWireJSON], _ known: [String: DirectRichWireJSON],
                              additional: Set<String>) -> Bool {
        Set(fields.keys) == Set(known.keys).union(additional) && known.allSatisfy { fields[$0.key] == $0.value }
    }

    private static func envelope(_ data: Data) throws -> ([String: DirectRichWireJSON], [String: DirectRichWireJSON]) {
        guard let reply = try DirectRichWireJSON.parse(data, maximumBytes: 4096).object,
              exact(reply, ["version": .integer(1)], additional: ["original", "challenge"]),
              let original = reply["original"]?.object, let challenge = reply["challenge"]?.object
        else { throw DJConnectError.invalidResponse }
        return (original, challenge)
    }

    private static func body(_ fields: [String: DirectRichWireJSON]) throws -> Data {
        var fields = fields
        fields["contract_version"] = .integer(1)
        return try DirectRichWireJSON.object(fields).canonicalData()
    }

    private static func appleProof(key: String, publicSPKI: Data, assertion: Data) throws -> [String: DirectRichWireJSON] {
        guard validKey(key), publicSPKI.count == 91, (1...2048).contains(assertion.count)
        else { throw DJConnectError.invalidResponse }
        return ["key_id_b64": .string(key), "public_key_spki_b64": .string(publicSPKI.base64EncodedString()),
            "assertion_b64": .string(assertion.base64EncodedString())]
    }

    private static func transcript(_ domain: String, _ path: String, _ challenge: [String: DirectRichWireJSON],
                                   _ original: [String: DirectRichWireJSON]) throws -> Data {
        let bytes = try DirectRichWireJSON.array([
            .string(domain), .string("POST"), .string(apiPath + path), .object(challenge), .object(original),
        ]).canonicalData()
        return Data(SHA256.hash(data: bytes))
    }
}
