import CryptoKit
import Foundation

enum TestMacCanaryBroker {
    typealias B = MacCanaryProtectedBroker
    typealias W = DJConnectMacCanaryWire

    private actor Control: B.ApprovedControlPlane {
        let expectedPublicKey: P256.Signing.PublicKey
        private var pendingOperation: String?
        private var acceptedOperation: String?
        private var submitCount = 0

        init(_ witness: P256.Signing.PublicKey) { expectedPublicKey = witness }
        func ready() async throws {
            // The challenge does not yet exist during pre-ready.
            guard pendingOperation == nil else { throw W.Failure.closed }
        }
        func publish(_ operation: String) { pendingOperation = operation }
        func reservePendingOriginal(_ original: MacRuntimeWitness.Challenge) async throws {
            guard original.operationID == pendingOperation, acceptedOperation == nil else { throw W.Failure.closed }
            acceptedOperation = original.operationID
        }
        func count() -> Int { submitCount }
        func submit(path: String, oidcAudience: String, sealedBody: Data) async throws -> Data {
            submitCount += 1
            guard submitCount == 1, path == B.path,
                  let fields = try JSONSerialization.jsonObject(with: sealedBody) as? [String: Any],
                  Set(fields.keys) == ["binding", "witness", "signature_b64url"],
                  let binding = fields["binding"] as? [String: Any], let claims = fields["witness"] as? [String: Any],
                  claims["operation_id"] as? String == acceptedOperation,
                  binding["operation_id"] as? String == acceptedOperation,
                  binding["transcript_sha256"] as? String == claims["transcript_sha256"] as? String,
                  claims["core_manifest_sha256"] as? String == String(repeating: "3", count: 64),
                  claims["approval_id"] as? String == "approved-first",
                  let canonicalBinding = try? MacRuntimeWitness.canonical(binding),
                  oidcAudience == B.audiencePrefix + W.digest(canonicalBinding),
                  claims["binding_sha256"] as? String == W.digest(canonicalBinding),
                  let encoded = fields["signature_b64url"] as? String,
                  let proofBytes = Data(base64Encoded: encoded.replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/") + "=="),
                  let signature = try? P256.Signing.ECDSASignature(rawRepresentation: proofBytes),
                  let transcript = try? MacRuntimeWitness.canonical(["DJC-MACOS-PROTECTED-RUNTIME-WITNESS-V1", "POST", path, claims]),
                  expectedPublicKey.isValidSignature(signature, for: transcript)
            else { throw W.Failure.closed }
            return try MacRuntimeWitness.canonical(["version": 1, "state": "retained", "expires_at_ms": 1_798_000_100_000])
        }
    }

    private static func denied(_ label: String, _ operation: () async throws -> Void) async {
        do { try await operation(); fatalError("accepted " + label) } catch { }
    }

    static func run(original: MacRuntimeWitness.Challenge, originalBytes: Data,
                    requirements: MacRuntimeWitness.ProtectedPeerRequirements) async throws {
        let key = P256.Signing.PrivateKey()
        let scope = W.Scope(version: 1, scope: W.scope, approvalID: "approved-first",
                            installationSHA256: W.digest(Data(original.installationID.utf8)),
                            operationID: original.operationID, runID: "20002", runAttempt: "1",
                            brokerCertificateSHA1: requirements.broker.certificateSHA1,
                            brokerCDHash: requirements.broker.codeDirectoryHash, expiresAtMS: 1_798_000_110_000)
        let release = try MacRuntimeWitness.ReleaseCoordinates(distributionReceiptSHA256: String(repeating: "5", count: 64),
            signedExecutableSHA256: String(repeating: "6", count: 64), candidateSHA: String(repeating: "7", count: 40),
            build: "40588", target: .macmini, runID: "20001", runAttempt: "1")
        let approval = B.Approval(scope: scope, hostBinding: String(repeating: "8", count: 64), installationID: original.installationID,
            credentialID: original.credentialID, pairingEpoch: original.pairingEpoch,
            pairBinding: original.pairBinding, coreKeyThumbprint: original.coreKeyThumbprint,
            coreManifestSHA256: String(repeating: "3", count: 64),
            release: release, appCDHash: requirements.app.codeDirectoryHash, approvedWitnessPublicKey: key.publicKey.x963Representation,
            maxBindingLifetimeMS: 100_000)
        let nowValue: Int64 = original.receivedAt + 1_000
        let now: @Sendable () -> Int64 = { nowValue }
        let nonce = Data(repeating: 0x11, count: 32).base64EncodedString()
        func request(_ phase: W.Phase, operation: String? = nil, probe: String? = nil,
                     originalB64: String? = nil, digest: String? = nil, keyID: String? = nil) -> W.Request {
            .init(version: 1, phase: phase, approvalID: scope.approvalID, operationID: operation ?? scope.operationID,
                  probeNonce: probe ?? nonce, originalB64: originalB64, transcriptSHA256: digest, keyID: keyID)
        }
        let preReady = request(.preReady)
        let discovery = W.Discovery(version: 1, scope: W.scope,
            installationSHA256: scope.installationSHA256, probeNonce: nonce)

        func offer(_ exchange: B.Exchange) async throws -> W.Offer {
            let returned = try await W.decode(W.Offer.self, exchange.accept(W.encode(discovery), now: now))
            precondition(returned.matches(discovery, pin: scope.pin, installation: original.installationID, now: now()))
            precondition(!returned.matches(discovery, pin: scope.pin, installation: "other-ha", now: now()))
            precondition(!returned.matches(discovery, pin: scope.pin, installation: original.installationID,
                                          now: scope.expiresAtMS))
            precondition(scope.pin.serviceName == "group.dev.djconnect.mac-push-witness-v1")
            return returned
        }
        let admit = request(.admitOriginal, originalB64: originalBytes.base64EncodedString(), digest: original.transcriptSHA256)
        let seal = request(.sealKey, digest: original.transcriptSHA256, keyID: Data(repeating: 0x37, count: 32).base64EncodedString())
        let mock = Control(key.publicKey)
        let nominal = try B.Exchange.offline(approval: approval, requirements: requirements, key: key, controlPlane: mock)
        _ = try await offer(nominal)
        let ready = try await W.decode(W.Ack.self, nominal.accept(W.encode(preReady), now: now))
        precondition(ready.matches(preReady, status: .ready, now: now(), maxExpiry: scope.expiresAtMS))
        await mock.publish(original.operationID)
        let admitted = try await W.decode(W.Ack.self, nominal.accept(W.encode(admit), now: now))
        precondition(admitted.matches(admit, status: .originalAdmitted, now: now(), maxExpiry: original.challengeExpiresAt))
        let witness = try await W.decode(W.Ack.self, nominal.accept(W.encode(seal), now: now))
        precondition(witness.matches(seal, status: .witnessRecorded, now: now(), maxExpiry: original.challengeExpiresAt))
        await denied("second evidence POST") { _ = try await nominal.accept(W.encode(seal), now: now) }
        let submitCount = await mock.count()
        precondition(submitCount == 1)

        await denied("unapproved ephemeral witness key") {
            _ = try B.Exchange.offline(approval: approval, requirements: requirements, key: .init(), controlPlane: mock)
        }
        await denied("default protected mount") { _ = try B.ProtectedMount.requireVerifiedMount() }
        for wrong in [request(.preReady, operation: "foreign"), preReady, seal, admit] {
            let other = Control(key.publicKey)
            let broker = try B.Exchange.offline(approval: approval, requirements: requirements, key: key, controlPlane: other)
            await denied("foreign, key-before-original or original-before-ready") { _ = try await broker.accept(W.encode(wrong), now: now) }
            let count = await other.count()
            precondition(count == 0)
        }

        let noServerOriginal = Control(key.publicKey)
        let missing = try B.Exchange.offline(approval: approval, requirements: requirements, key: key, controlPlane: noServerOriginal)
        _ = try await offer(missing)
        _ = try await missing.accept(W.encode(preReady), now: now)
        await denied("app original with no independently registered server pending operation") {
            _ = try await missing.accept(W.encode(admit), now: now)
        }
        let missingCount = await noServerOriginal.count()
        precondition(missingCount == 0)

        for originalMustBeClosed in [false, true] {
            let other = Control(key.publicKey)
            let broker = try B.Exchange.offline(approval: approval, requirements: requirements, key: key, controlPlane: other)
            _ = try await offer(broker)
            _ = try await broker.accept(W.encode(preReady), now: now)
            await other.publish(original.operationID)
            _ = try await broker.accept(W.encode(admit), now: now)
            if originalMustBeClosed { await broker.retire() }
            let expiry = original.challengeExpiresAt
            await denied("late/lost original refuses publication") {
                _ = try await broker.accept(W.encode(seal), now: originalMustBeClosed ? now : { expiry })
            }
            let count = await other.count()
            precondition(count == 0)
        }
        // A separate trusted issuer authorizes the mount, never the witness
        // key that will later sign the one-shot post-attestation body.
        let authority = P256.Signing.PrivateKey()
        let authorityPublic = authority.publicKey.x963Representation
        let pin = W.digest(authorityPublic)
        let grant = B.RunGrant(workflowSHA: String(repeating: "a", count: 40), checkRunID: "76543",
            privateOrigin: "https://private-canary.invalid", issuedAtMS: nowValue - 50, expiresAtMS: nowValue + 50_000)
        let grantBytes = try grant.signingBytes(approval: approval)
        let grantProof = try authority.signature(for: grantBytes).rawRepresentation
        precondition(grant.verifies(signature: grantProof, issuerPublicKey: authorityPublic, trustedIssuerSHA256: pin,
                                    approval: approval, nowMS: nowValue))
        precondition(!grant.verifies(signature: grantProof, issuerPublicKey: authorityPublic, trustedIssuerSHA256: String(repeating: "a", count: 64),
                                     approval: approval, nowMS: nowValue))
        precondition(!grant.verifies(signature: grantProof, issuerPublicKey: authorityPublic, trustedIssuerSHA256: pin,
                                     approval: approval, nowMS: nowValue + 50_000))
        var corrupt = grantProof
        corrupt[0] ^= 1
        precondition(!grant.verifies(signature: corrupt, issuerPublicKey: authorityPublic, trustedIssuerSHA256: pin,
                                     approval: approval, nowMS: nowValue))
        let movedOrigin = B.RunGrant(workflowSHA: grant.workflowSHA, checkRunID: grant.checkRunID,
            privateOrigin: "https://other.invalid", issuedAtMS: grant.issuedAtMS, expiresAtMS: grant.expiresAtMS)
        precondition(!movedOrigin.verifies(signature: grantProof, issuerPublicKey: authorityPublic, trustedIssuerSHA256: pin,
                                           approval: approval, nowMS: nowValue))

        try await TestMacCanaryPhases.run(approval:approval, earlierOriginal:original, originalBytes:originalBytes,
            requirements:requirements, witnessKey:key, grantIssuer:authority)
        await denied("public Worker is not the private intake") {
            _ = try MacCanaryProtectedSender(approvalOrigin: "https://api.djconnect.dev",
                trustedOrigin: "https://api.djconnect.dev", oidc: { _ in fatalError("no credential allowed") })
        }
        print("PASS: actual Apple canary codec, pre-ready/reserve/sign/ACK order, exact ephemeral signature and fail-closed negatives")
    }
}
