import CryptoKit
import Foundation

@main enum TestMacRuntimeWitness {
    typealias W = MacRuntimeWitness

    private static func denied(_ label: String, _ operation: () throws -> Void) {
        do { try operation(); fatalError("accepted " + label) } catch { }
    }

    static func main() async throws {
        let cert = String(repeating: "1", count: 40)
        let appHash = String(repeating: "2", count: 40)
        let brokerHash = String(repeating: "3", count: 40)
        let host = try W.PeerIdentity(identifier: W.hostID, certificateSHA1: cert,
            codeDirectoryHash: appHash, architecture: .arm64)
        let broker = try W.PeerIdentity(identifier: "dev.djconnect.mac.runtime-broker", certificateSHA1: cert,
            codeDirectoryHash: brokerHash, architecture: .arm64)
        let requirements = try W.ProtectedPeerRequirements(app: host, broker: broker)
        precondition(host.requirement ==
            #"anchor apple generic and identifier "dev.djconnect.mac" and certificate leaf[subject.OU] = "ZEML4LPXH4" and certificate leaf = H"1111111111111111111111111111111111111111" and cdhash H"2222222222222222222222222222222222222222""#)
        denied("live authority without protected transport") { try requirements.requireLiveProtectedAuthority() }
        denied("reversed roles") { _ = try W.ProtectedPeerRequirements(app: broker, broker: host) }
        denied("identical runtime peers") { _ = try W.ProtectedPeerRequirements(app: host, broker: host) }
        for malicious in [#"dev.djconnect.mac" or true"#, "dev.djconnect.mac\n", "OTHER.dev.djconnect.mac", "dev.djconnect."] {
            denied("malformed requirement identity") {
                _ = try W.PeerIdentity(identifier: malicious, certificateSHA1: cert, codeDirectoryHash: appHash,
                                       architecture: .arm64)
            }
        }
        denied("unqualified moving build") {
            _ = try W.PeerIdentity(identifier: W.hostID, certificateSHA1: cert, codeDirectoryHash: "", architecture: .arm64)
        }
        denied("noncanonical certificate") {
            _ = try W.PeerIdentity(identifier: W.hostID, certificateSHA1: String(repeating: "A", count: 40),
                                   codeDirectoryHash: appHash, architecture: .arm64)
        }

        let now: Int64 = 1_798_000_000_000
        let challenge: [String: Any] = [
            "version": 1, "audience": "djconnect-installation-paired-transport", "operation_id": "fixture-operation",
            "ha_install_id": "fixture-ha", "install_credential_id": "fixture-credential", "challenge_id": "fixture-challenge",
            "challenge_nonce": String(repeating: "A", count: 43), "expires_at_ms": now + 60_000,
            "attestation_profile": W.profile,
        ]
        let original: [String: Any] = [
            "version": 1, "operation_id": "fixture-operation", "pairing_generation": "fixture-pair",
            "pair_binding": String(repeating: "a", count: 64), "owner_binding": String(repeating: "b", count: 64),
            "device_binding": String(repeating: "c", count: 64), "core_key_thumbprint": String(repeating: "d", count: 64),
            "client_type": "macos", "apns_environment": "sandbox", "attestation_profile": W.profile,
        ]
        func envelope(_ c: [String: Any] = challenge, _ o: [String: Any] = original) throws -> Data {
            try W.canonical(["version": 1, "challenge": c, "original": o])
        }
        let bytes = try envelope()
        let parsed = try W.Challenge(envelope: bytes, receivedAt: now)
        let transcript = "12c5e8968ac2604dc9ced6094445fc5fdb35b8c6533786db892579de657e8f37"
        precondition(parsed.transcriptSHA256 == transcript)
        denied("expired original") { _ = try W.Challenge(envelope: bytes, receivedAt: now + 60_000) }
        for (c, o) in [
            (challenge.merging(["attestation_profile": "forged"]) { _, rhs in rhs }, original),
            (challenge, original.merging(["apns_environment": "production"]) { _, rhs in rhs }),
            (challenge, original.merging(["pairing_generation": ""]) { _, rhs in rhs }),
            (challenge, original.merging(["operation_id": "other"]) { _, rhs in rhs }),
            (challenge.merging(["version": true]) { _, rhs in rhs }, original),
            (challenge, original.merging(["additional": "anything"]) { _, rhs in rhs }),
        ] {
            denied("foreign challenge") { _ = try W.Challenge(envelope: envelope(c, o), receivedAt: now) }
        }
        let duplicate = String(decoding: bytes, as: UTF8.self)
        let withDuplicate = duplicate.replacingOccurrences(of: #""attestation_profile":"macos_sandbox_apns_production_app_attest_v1""#,
            with: #""attestation_profile":"macos_sandbox_apns_production_app_attest_v1","attestation_profile":"macos_sandbox_apns_production_app_attest_v1""#)
        precondition(withDuplicate != duplicate)
        denied("duplicate fields") { _ = try W.Challenge(envelope: Data(withDuplicate.utf8), receivedAt: now) }

        let release = try W.ReleaseCoordinates(distributionReceiptSHA256: String(repeating: "5", count: 64),
            signedExecutableSHA256: String(repeating: "6", count: 64), candidateSHA: String(repeating: "7", count: 40),
            build: "40588", target: .macmini, runID: "12345", runAttempt: "2")
        let key = Data(repeating: 0x37, count: 32).base64EncodedString()
        let witness = try W.fixture(release: release, requirements: requirements, challenge: parsed, echoedTranscript: transcript,
            fakeKeyID: key, observedAt: now + 20, expiresAt: now + 100_000)
        let body = try JSONSerialization.jsonObject(with: witness.data) as? [String: Any] ?? [:]
        let currentDigest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        precondition(witness.keyHash == currentDigest)
        // Independent, cross-language JSON writer vector. No raw proof involved.
        precondition(witness.keyHash == "f119fe54e06cfc4c574a11597e46d3cd7a9897eaedab9f3ed72fee886182de9b")
        precondition(body["protected_install_evidence_sha256"] as? String == "f6564b197f8a369105210c208e5e255e6aedefe82423cff45d58537a0fd4bbb3")
        precondition(SHA256.hash(data: witness.data).map { String(format: "%02x", $0) }.joined()
            == "8ab3f20b018495f10924d16c79f57dd344ad04e8415c86e5e899e0405e316ba1")
        precondition(Set(body.keys) == ["version", "purpose", "credential_id", "operation_id", "key_id_b64", "transcript_sha256",
            "distribution_receipt_sha256", "signed_executable_sha256", "installed_cdhash", "protected_install_evidence_sha256",
            "observed_at_ms", "expires_at_ms"])
        precondition(body["purpose"] as? String == W.purpose && body["installed_cdhash"] as? String == appHash)
        precondition(body["key_id_b64"] as? String == key && body["transcript_sha256"] as? String == transcript)
        precondition(body["credential_id"] as? String == "fixture-credential")
        precondition(try! W.canonical(body) == witness.data)
        for (keyID, digest, observed, expiry) in [
            (String(key.dropLast()), transcript, now + 20, now + 100_000),
            (key, String(repeating: "0", count: 64), now + 20, now + 100_000),
            (key, transcript, now - 1, now + 100_000),
            (key, transcript, now + 60_000, now + 100_000),
            (key, transcript, now + 20, now + 20),
            (key, transcript, now + 20, now + 31 * 24 * 60 * 60 * 1000),
        ] {
            denied("unbound original, key or expiry") {
                _ = try W.fixture(release: release, requirements: requirements, challenge: parsed, echoedTranscript: digest,
                    fakeKeyID: keyID, observedAt: observed, expiresAt: expiry)
            }
        }
        try TestMacPreReadyXPC.run(original: parsed, pin: requirements)
        try await TestMacCanaryBroker.run(original: parsed, originalBytes: bytes, requirements: requirements)
        // No raw fixture envelope, key, credential or request body is printed.
        print("PASS: offline Mac peer requirement, exact witness vector, tamper matrix and disabled runtime")
    }
}
