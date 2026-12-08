import CoreFoundation
import CryptoKit
import Foundation
import Security

// Offline qualification only: this source is not part of a shipping target or
// protected runner workflow. No local or remote issuer/transport is installed.
enum MacRuntimeWitness {
    static let profile = "macos_sandbox_apns_production_app_attest_v1"
    static let purpose = "djconnect-native-macos-attest-build-binding"
    static let team = "ZEML4LPXH4"
    static let hostID = "dev.djconnect.mac"

    enum Failure: Error, Equatable { case invalidCoordinate, invalidChallenge, invalidPeer, protectedAuthorityUnavailable }
    enum Architecture: String { case arm64 }
    enum Target: String { case macmini, macbook }

    struct PeerIdentity {
        let identifier: String
        let certificateSHA1: String
        let codeDirectoryHash: String
        let architecture: Architecture
        let requirement: String

        /// The supplied ID/cert/CDHash must come from immutable protected source
        /// metadata, not from a connection argument or an app response.
        init(identifier: String, certificateSHA1: String, codeDirectoryHash: String,
             architecture: Architecture) throws {
            guard MacRuntimeWitness.matches(identifier, #"dev\.djconnect\.[a-z][a-z0-9.-]{0,62}"#),
                  MacRuntimeWitness.hex(certificateSHA1, length: 40),
                  MacRuntimeWitness.hex(codeDirectoryHash, length: 40) else { throw Failure.invalidPeer }
            let requirement = """
                anchor apple generic and identifier "\(identifier)" and certificate leaf[subject.OU] = "\(team)" and certificate leaf = H"\(certificateSHA1)" and cdhash H"\(codeDirectoryHash)"
                """
            var compiled: SecRequirement?
            guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess,
                  compiled != nil else { throw Failure.invalidPeer }
            self.identifier = identifier
            self.certificateSHA1 = certificateSHA1
            self.codeDirectoryHash = codeDirectoryHash
            self.architecture = architecture
            self.requirement = requirement
        }

        fileprivate func requireNativeArchitecture() throws {
            #if arch(arm64)
            guard architecture == .arm64 else { throw Failure.invalidPeer }
            #else
            throw Failure.invalidPeer
            #endif
        }
    }

    /// The future app listener must pin the broker; the future protected broker
    /// must pin the app. No PID/path or peer-claimed build has authority here.
    /// These are recipes only: no API in this module creates or resumes a
    /// listener, opens a connection, launches an app, or sends a challenge.
    struct ProtectedPeerRequirements {
        let app: PeerIdentity
        let broker: PeerIdentity

        init(app: PeerIdentity, broker: PeerIdentity) throws {
            guard app.identifier == hostID, broker.identifier != hostID,
                  broker.codeDirectoryHash != app.codeDirectoryHash else { throw Failure.invalidPeer }
            self.app = app
            self.broker = broker
        }

        /// A live driver must call this before exposing a remote object or
        /// resuming the connection. Merely having a connection is not proof.
        func prepareBrokerConnection(_ connection: NSXPCConnection) throws {
            try requireLiveProtectedAuthority()
            try app.requireNativeArchitecture()
            connection.setCodeSigningRequirement(app.requirement)
        }

        func prepareAppListener(_ listener: NSXPCListener) throws {
            try requireLiveProtectedAuthority()
            try broker.requireNativeArchitecture()
            listener.setConnectionCodeSigningRequirement(broker.requirement)
        }

        /// Keep closed until existing private runner authority, peer handshake
        /// and protected intake can be proved together on an approved target.
        func requireLiveProtectedAuthority() throws {
            throw Failure.protectedAuthorityUnavailable
        }
    }

    struct ReleaseCoordinates {
        let distributionReceiptSHA256: String
        let signedExecutableSHA256: String
        let candidateSHA: String
        let build: String
        let target: Target
        let runID: String
        let runAttempt: String

        init(distributionReceiptSHA256: String, signedExecutableSHA256: String,
             candidateSHA: String, build: String, target: Target, runID: String, runAttempt: String) throws {
            guard MacRuntimeWitness.hex(distributionReceiptSHA256, length: 64),
                  MacRuntimeWitness.hex(signedExecutableSHA256, length: 64),
                  MacRuntimeWitness.hex(candidateSHA, length: 40),
                  [build, runID, runAttempt].allSatisfy({ MacRuntimeWitness.matches($0, "[1-9][0-9]{0,15}") }) else {
                throw Failure.invalidCoordinate
            }
            self.distributionReceiptSHA256 = distributionReceiptSHA256
            self.signedExecutableSHA256 = signedExecutableSHA256
            self.candidateSHA = candidateSHA
            self.build = build
            self.target = target
            self.runID = runID
            self.runAttempt = runAttempt
        }
    }

    /// An exact original comparison only. The caller must receive it through
    /// the authenticated protected authority path; parsing authenticates nothing.
    struct Challenge {
        let credentialID: String
        let installationID: String
        let operationID: String
        let pairingEpoch: String
        let pairBinding: String
        let coreKeyThumbprint: String
        let serverNonce: String
        let transcriptSHA256: String
        let receivedAt: Int64
        let challengeExpiresAt: Int64

        init(envelope: Data, receivedAt: Int64) throws {
            guard envelope.count <= 4_096, receivedAt > 0, receivedAt <= MacRuntimeWitness.largestMS - 120_000,
                  let fields = try JSONSerialization.jsonObject(with: envelope) as? [String: Any],
                  // The future protected transport must normalize via a strict
                  // decoder before handoff. Byte comparison also refuses a
                  // duplicate or normalized key lost by JSONSerialization.
                  try MacRuntimeWitness.canonical(fields) == envelope,
                  Set(fields.keys) == ["version", "challenge", "original"], MacRuntimeWitness.integer(fields["version"]) == 1,
                  let challenge = fields["challenge"] as? [String: Any], let original = fields["original"] as? [String: Any],
                  Set(challenge.keys) == ["version", "audience", "operation_id", "ha_install_id", "install_credential_id",
                                           "challenge_id", "challenge_nonce", "expires_at_ms", "attestation_profile"],
                  Set(original.keys) == ["version", "operation_id", "pairing_generation", "pair_binding", "owner_binding",
                                          "device_binding", "core_key_thumbprint", "client_type", "apns_environment",
                                          "attestation_profile"],
                  MacRuntimeWitness.integer(challenge["version"]) == 1, MacRuntimeWitness.integer(original["version"]) == 1,
                  challenge["audience"] as? String == "djconnect-installation-paired-transport",
                  original["client_type"] as? String == "macos", original["apns_environment"] as? String == "sandbox",
                  challenge["attestation_profile"] as? String == MacRuntimeWitness.profile,
                  original["attestation_profile"] as? String == MacRuntimeWitness.profile,
                  let operation = challenge["operation_id"] as? String, original["operation_id"] as? String == operation,
                  let credential = challenge["install_credential_id"] as? String,
                  let installation = challenge["ha_install_id"] as? String,
                  let epoch = original["pairing_generation"] as? String,
                  let pairBinding = original["pair_binding"] as? String,
                  let coreKey = original["core_key_thumbprint"] as? String,
                  [operation, credential, epoch, installation,
                   challenge["challenge_id"] as? String ?? ""].allSatisfy({ MacRuntimeWitness.matches($0, "[A-Za-z0-9_-]{1,128}") }),
                  ["pair_binding", "owner_binding", "device_binding", "core_key_thumbprint"].allSatisfy({
                      MacRuntimeWitness.hex(original[$0] as? String ?? "", length: 64)
                  }),
                  let nonce = challenge["challenge_nonce"] as? String, MacRuntimeWitness.matches(nonce, "[A-Za-z0-9_-]{43}"),
                  let rawNonce = Data(base64Encoded: nonce.replacingOccurrences(of: "-", with: "+")
                      .replacingOccurrences(of: "_", with: "/") + "="), rawNonce.count == 32,
                  rawNonce.base64EncodedString().dropLast().replacingOccurrences(of: "+", with: "-")
                      .replacingOccurrences(of: "/", with: "_") == nonce,
                  let expiry = MacRuntimeWitness.integer(challenge["expires_at_ms"]),
                  expiry > receivedAt, expiry <= receivedAt + 120_000 else { throw Failure.invalidChallenge }
            credentialID = credential
            installationID = installation
            operationID = operation
            pairingEpoch = epoch
            self.pairBinding = pairBinding
            coreKeyThumbprint = coreKey
            serverNonce = nonce
            self.receivedAt = receivedAt
            challengeExpiresAt = expiry
            transcriptSHA256 = try MacRuntimeWitness.digest([
                "DJC-INSTALLATION-PAIRED-TRANSPORT-V1", "POST",
                "/v1/push/native/installation/transport/register", challenge, original,
            ])
        }
    }

    /// Readback from the exact process is only available to a future protected
    /// broker. The offline fixture call below is explicitly not native evidence.
    private struct ObservedPeer {
        let requirements: ProtectedPeerRequirements
        let originalTranscriptSHA256: String
        let keyID: String
    }

    private struct Body {
        let canonicalBytes: Data
        let canonicalKeyIDHash: String
    }

    private static let largestMS: Int64 = 9_007_199_254_740_991
    private static let maxLease: Int64 = 30 * 24 * 60 * 60 * 1000

    private static func assemble(release: ReleaseCoordinates, observed: ObservedPeer, challenge: Challenge,
                                 observedAt: Int64, expiresAt: Int64) throws -> Body {
        guard observed.originalTranscriptSHA256 == challenge.transcriptSHA256,
              let bytes = Data(base64Encoded: observed.keyID), bytes.count == 32,
              bytes.base64EncodedString() == observed.keyID, challenge.receivedAt <= observedAt,
              observedAt < challenge.challengeExpiresAt, expiresAt > observedAt, expiresAt <= largestMS,
              expiresAt - observedAt <= maxLease else { throw Failure.invalidCoordinate }
        let keyHash = digestBytes(Data(observed.keyID.utf8))
        // In protected production this is assembled only from the verified
        // live peer. No App Attest object, bearer, key contents, path, UUID,
        // personal device identifiers, or certificate bytes leave this helper.
        let peer = observed.requirements.app
        let evidence = try digest([
            "kind": "djconnect-mac-protected-runtime-v1", "candidate_sha": release.candidateSHA,
            "build": release.build, "target": release.target.rawValue, "run_id": release.runID,
            "run_attempt": release.runAttempt, "bundle_id": peer.identifier, "team_id": team,
            "architecture": peer.architecture.rawValue, "installed_cdhash": peer.codeDirectoryHash,
            "app_requirement_sha256": digestBytes(Data(peer.requirement.utf8)),
            "broker_requirement_sha256": digestBytes(Data(observed.requirements.broker.requirement.utf8)),
            "credential_id": challenge.credentialID, "operation_id": challenge.operationID,
            "pairing_epoch": challenge.pairingEpoch, "transcript_sha256": challenge.transcriptSHA256,
            "distribution_receipt_sha256": release.distributionReceiptSHA256,
            "signed_executable_sha256": release.signedExecutableSHA256, "key_id_sha256": keyHash,
            "observed_at_ms": observedAt, "expires_at_ms": expiresAt,
        ])
        return .init(canonicalBytes: try canonical([
            "version": 1, "purpose": purpose, "credential_id": challenge.credentialID,
            "operation_id": challenge.operationID, "key_id_b64": observed.keyID,
            "transcript_sha256": challenge.transcriptSHA256, "distribution_receipt_sha256": release.distributionReceiptSHA256,
            "signed_executable_sha256": release.signedExecutableSHA256, "installed_cdhash": peer.codeDirectoryHash,
            "protected_install_evidence_sha256": evidence, "observed_at_ms": observedAt, "expires_at_ms": expiresAt,
        ]), canonicalKeyIDHash: keyHash)
    }

    /// Canonical body assembly only. The caller must enforce live peer
    /// identity and protected approval/operation before it signs this body.
    static func canonicalBinding(release: ReleaseCoordinates, requirements: ProtectedPeerRequirements,
                                 challenge: Challenge, echoedTranscript: String, keyID: String,
                                 observedAt: Int64, expiresAt: Int64) throws -> Data {
        try assemble(release: release, observed: .init(requirements: requirements,
            originalTranscriptSHA256: echoedTranscript, keyID: keyID), challenge: challenge,
            observedAt: observedAt, expiresAt: expiresAt).canonicalBytes
    }

    #if OFFLINE_MAC_RUNTIME_WITNESS_FIXTURE
    // Compiled exclusively into the local offline qualification executable.
    // The test body cannot become protected intake evidence; no live peer,
    // runner credentials, App Attest SDK, or network transport exist here.
    static func fixture(release: ReleaseCoordinates, requirements: ProtectedPeerRequirements, challenge: Challenge,
                        echoedTranscript: String, fakeKeyID: String, observedAt: Int64, expiresAt: Int64) throws
        -> (data: Data, keyHash: String) {
        let body = try assemble(release: release, observed: .init(requirements: requirements,
            originalTranscriptSHA256: echoedTranscript, keyID: fakeKeyID), challenge: challenge,
            observedAt: observedAt, expiresAt: expiresAt)
        return (body.canonicalBytes, body.canonicalKeyIDHash)
    }
    #endif

    static func canonical(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func digest(_ value: Any) throws -> String { digestBytes(try canonical(value)) }
    private static func digestBytes(_ value: Data) -> String {
        SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined()
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = Int64(number.stringValue), (0...largestMS).contains(integer) else { return nil }
        return integer
    }

    private static func hex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }
}
