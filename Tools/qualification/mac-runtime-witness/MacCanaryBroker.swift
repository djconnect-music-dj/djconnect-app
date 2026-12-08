import CoreFoundation
import CryptoKit
import Foundation

/// Runtime code for the private scoped broker. There is deliberately no main,
/// launchd registration, public endpoint, or bundled live credential.
enum MacCanaryProtectedBroker {
    typealias Wire = DJConnectMacCanaryWire
    static let path = "/internal/push/native/macos-attest-build-binding/v1"
    static let audiencePrefix = "urn:djconnect:macos-build-binding:v1:macos-ordinary-alert-development:sha256:"
    static let witnessPurpose = "djconnect-macos-attest-runtime-witness"

    struct Approval {
        let scope: Wire.Scope
        let hostBinding: String
        let installationID: String
        let credentialID: String
        let pairingEpoch: String
        let pairBinding: String
        let coreKeyThumbprint: String
        let coreManifestSHA256: String
        let release: MacRuntimeWitness.ReleaseCoordinates
        let appCDHash: String
        let approvedWitnessPublicKey: Data
        let maxBindingLifetimeMS: Int64

        var valid: Bool {
            scope.valid && Wire.hex(hostBinding, count: 64) && Wire.validID(installationID) &&
                Wire.validID(credentialID) && Wire.validID(pairingEpoch) &&
                Wire.digest(Data(installationID.utf8)) == scope.installationSHA256 &&
                Wire.hex(pairBinding, count: 64) && Wire.hex(coreKeyThumbprint, count: 64) &&
                Wire.hex(coreManifestSHA256, count: 64) && Wire.hex(appCDHash, count: 40) &&
                release.target == .macmini && release.runID != scope.runID &&
                (try? P256.Signing.PublicKey(x963Representation: approvedWitnessPublicKey)) != nil &&
                (1...2 * 60 * 60 * 1000).contains(maxBindingLifetimeMS)
        }
    }

    /// The protected control plane verifies these predicates, not the app
    /// envelope. Pending must identify the actual registered server original
    /// and reserve it once; it is not allowed to just echo the probe.
    protocol ApprovedPendingAuthority: Sendable {
        func ready() async throws
        func reservePendingOriginal(_ original: MacRuntimeWitness.Challenge) async throws
    }

    protocol ApprovedControlPlane: ApprovedPendingAuthority {
        func submit(path: String, oidcAudience: String, sealedBody: Data) async throws -> Data
    }

    struct SealedBody {
        let bytes: Data
        let audience: String
    }

    static func seal(approval: Approval, requirements: MacRuntimeWitness.ProtectedPeerRequirements,
                     key: P256.Signing.PrivateKey, original: MacRuntimeWitness.Challenge, observedAt: Int64,
                     keyID: String) throws -> SealedBody {
        guard approval.valid, key.publicKey.x963Representation == approval.approvedWitnessPublicKey,
              requirements.app.codeDirectoryHash == approval.appCDHash,
              requirements.broker.identifier == Wire.brokerID,
              requirements.broker.codeDirectoryHash == approval.scope.brokerCDHash,
              requirements.broker.certificateSHA1 == approval.scope.brokerCertificateSHA1,
              original.credentialID == approval.credentialID, original.installationID == approval.installationID,
              original.pairingEpoch == approval.pairingEpoch, original.pairBinding == approval.pairBinding,
              original.coreKeyThumbprint == approval.coreKeyThumbprint, original.operationID == approval.scope.operationID,
              original.receivedAt <= observedAt, observedAt < original.challengeExpiresAt,
              observedAt < approval.scope.expiresAtMS
        else { throw Wire.Failure.closed }
        let bindingExpiry = observedAt + approval.maxBindingLifetimeMS
        let bindingBytes = try MacRuntimeWitness.canonicalBinding(release: approval.release, requirements: requirements,
            challenge: original, echoedTranscript: original.transcriptSHA256, keyID: keyID,
            observedAt: observedAt, expiresAt: bindingExpiry)
        guard let binding = try JSONSerialization.jsonObject(with: bindingBytes) as? [String: Any],
              let protectedEvidence = binding["protected_install_evidence_sha256"] as? String
        else { throw Wire.Failure.invalid }
        let bodyHash = Wire.digest(bindingBytes)
        let witness: [String: Any] = [
            "version": 1, "purpose": witnessPurpose, "approval_id": approval.scope.approvalID,
            "target_device": "macmini", "host_binding": approval.hostBinding, "ha_install_id": approval.installationID,
            "credential_id": approval.credentialID, "operation_id": original.operationID, "binding_sha256": bodyHash,
            "transcript_sha256": original.transcriptSHA256, "candidate_sha": approval.release.candidateSHA,
            "core_manifest_sha256": approval.coreManifestSHA256,
            "distribution_receipt_sha256": approval.release.distributionReceiptSHA256,
            "signed_executable_sha256": approval.release.signedExecutableSHA256, "installed_cdhash": approval.appCDHash,
            "protected_install_evidence_sha256": protectedEvidence, "architecture": "arm64", "observed_at_ms": observedAt,
            "expires_at_ms": min(original.challengeExpiresAt, approval.scope.expiresAtMS, observedAt + 120_000),
        ]
        let transcript = try MacRuntimeWitness.canonical(["DJC-MACOS-PROTECTED-RUNTIME-WITNESS-V1", "POST", path, witness])
        let signature = try key.signature(for: transcript).rawRepresentation.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let wrapped = try MacRuntimeWitness.canonical(["binding": binding, "witness": witness, "signature_b64url": signature])
        guard wrapped.count <= 4_096 else { throw Wire.Failure.invalid }
        return .init(bytes: wrapped, audience: audiencePrefix + bodyHash)
    }

    // Only the protected OS-authenticated XPC export may enter a live session.
    // Test construction is available only in the offline executable.
    actor Exchange {
        private enum State {
            case fresh, inFlight, discovered(String), preReady(String), admitted(String, MacRuntimeWitness.Challenge), terminal
        }
        private let approval: Approval
        private let requirements: MacRuntimeWitness.ProtectedPeerRequirements
        private let key: P256.Signing.PrivateKey
        private let controlPlane: any ApprovedControlPlane
        private var state: State = .fresh

        fileprivate init(approval: Approval, requirements: MacRuntimeWitness.ProtectedPeerRequirements,
                     key: P256.Signing.PrivateKey, controlPlane: any ApprovedControlPlane) throws {
            guard approval.valid, key.publicKey.x963Representation == approval.approvedWitnessPublicKey,
                  requirements.app.codeDirectoryHash == approval.appCDHash,
                  requirements.broker.identifier == Wire.brokerID,
                  requirements.broker.certificateSHA1 == approval.scope.brokerCertificateSHA1,
                  requirements.broker.codeDirectoryHash == approval.scope.brokerCDHash else { throw Wire.Failure.closed }
            self.approval = approval
            self.requirements = requirements
            self.key = key
            self.controlPlane = controlPlane
        }

        #if OFFLINE_MAC_RUNTIME_WITNESS_FIXTURE
        static func offline(approval: Approval, requirements: MacRuntimeWitness.ProtectedPeerRequirements,
                            key: P256.Signing.PrivateKey, controlPlane: any ApprovedControlPlane) throws -> Exchange {
            try .init(approval: approval, requirements: requirements, key: key, controlPlane: controlPlane)
        }
        #endif

        func retire() { state = .terminal }

        private func retainsInFlight() -> Bool { if case .inFlight = state { true } else { false } }

        /// A live driver supplies the clock. Tests inject fake timestamps;
        /// no clock or epoch arrives from the XPC peer itself.
        func accept(_ frames: Data, now: @Sendable () -> Int64) async throws -> Data {
            do {
                // Before the Core challenge, bind a fresh broker session to
                // this *kernel-pinned* app's nonce and stable installation hash.
                // Live run/approval did not exist when the app was sealed.
                if let discovery = try? Wire.decode(Wire.Discovery.self, frames) {
                    guard case .fresh = state, discovery.valid,
                          discovery.installationSHA256 == approval.scope.installationSHA256,
                          approval.scope.permits(installation: approval.installationID, now: now())
                    else { throw Wire.Failure.closed }
                    state = .inFlight
                    try await controlPlane.ready()
                    guard retainsInFlight(), approval.scope.permits(installation: approval.installationID, now: now())
                    else { throw Wire.Failure.closed }
                    state = .discovered(discovery.probeNonce)
                    return try Wire.encode(Wire.Offer(version: 1, probeNonce: discovery.probeNonce, readyScope: approval.scope))
                }
                let sent = try Wire.decode(Wire.Request.self, frames)
                guard sent.valid, sent.approvalID == approval.scope.approvalID,
                      sent.operationID == approval.scope.operationID,
                      approval.scope.permits(installation: approval.installationID, now: now())
                else { throw Wire.Failure.closed }
                let status: Wire.Status
                let expiresAt: Int64
                switch (state, sent.phase) {
                case (.discovered(let nonce), .preReady) where nonce == sent.probeNonce:
                    state = .preReady(nonce)
                    status = .ready
                    expiresAt = approval.scope.expiresAtMS
                case (.preReady(let nonce), .admitOriginal) where nonce == sent.probeNonce:
                    guard let text = sent.originalB64, let raw = Data(base64Encoded: text) else { throw Wire.Failure.invalid }
                    let original = try MacRuntimeWitness.Challenge(envelope: raw, receivedAt: now())
                    guard original.installationID == approval.installationID,
                          original.operationID == approval.scope.operationID,
                          original.credentialID == approval.credentialID, original.pairingEpoch == approval.pairingEpoch,
                          original.pairBinding == approval.pairBinding, original.coreKeyThumbprint == approval.coreKeyThumbprint,
                          original.transcriptSHA256 == sent.transcriptSHA256 else { throw Wire.Failure.closed }
                    state = .inFlight
                    try await controlPlane.reservePendingOriginal(original)
                    guard retainsInFlight(), now() < original.challengeExpiresAt else { throw Wire.Failure.closed }
                    state = .admitted(nonce, original)
                    status = .originalAdmitted
                    expiresAt = min(approval.scope.expiresAtMS, original.challengeExpiresAt)
                case (.admitted(let nonce, let original), .sealKey) where nonce == sent.probeNonce:
                    guard let keyID = sent.keyID, sent.transcriptSHA256 == original.transcriptSHA256 else {
                        throw Wire.Failure.closed
                    }
                    state = .inFlight // Never send a second witness, including on an uncertain return.
                    let sealed = try seal(approval: approval, requirements: requirements, key: key, original: original,
                                          observedAt: now(), keyID: keyID)
                    let response = try await controlPlane.submit(path: path, oidcAudience: sealed.audience, sealedBody: sealed.bytes)
                    guard retainsInFlight(), now() < original.challengeExpiresAt,
                          let fields = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                          Set(fields.keys) == ["version", "state", "expires_at_ms"],
                          let version = fields["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
                          version.stringValue == "1", fields["state"] as? String == "retained",
                          let proofTime = fields["expires_at_ms"] as? NSNumber, CFGetTypeID(proofTime) != CFBooleanGetTypeID(),
                          let proofExpiry = Int64(proofTime.stringValue), proofExpiry <= 9_007_199_254_740_991,
                          proofExpiry > now() else { throw Wire.Failure.closed }
                    state = .terminal
                    status = .witnessRecorded
                    expiresAt = min(approval.scope.expiresAtMS, original.challengeExpiresAt, proofExpiry)
                default: throw Wire.Failure.closed
                }
                guard expiresAt > now() else { throw Wire.Failure.closed }
                return try Wire.encode(Wire.Ack(version: 1, status: status, approvalID: sent.approvalID,
                    operationID: sent.operationID, probeNonce: sent.probeNonce, transcriptSHA256: sent.transcriptSHA256,
                    expiresAtMS: expiresAt))
            } catch { state = .terminal; throw error }
        }
    }
}

@objc(DJConnectMacCanaryXPC) private protocol DJConnectMacCanaryBrokerXPC {
    func exchange(_ request: Data, reply: @escaping @Sendable (Data?) -> Void)
}

private final class MacCanaryBrokerExport: NSObject, DJConnectMacCanaryBrokerXPC, @unchecked Sendable {
    private let exchangeState: MacCanaryProtectedBroker.Exchange
    init(_ exchangeState: MacCanaryProtectedBroker.Exchange) { self.exchangeState = exchangeState }

    func exchange(_ request: Data, reply: @escaping @Sendable (Data?) -> Void) {
        Task { [exchangeState] in
            reply(try? await exchangeState.accept(request, now: { MacPreReadyXPC.Time.current.unixMS }))
        }
    }
}

extension MacCanaryProtectedBroker {
    /// An independent control-plane grant, with its issuer pinned by the
    /// separate operator-approved runner configuration (not by the envelope).
    /// The API's independently approved ephemeral witness key is a different
    /// key; the configuration has no default authority.
    struct RunGrant {
        let workflowSHA: String
        let checkRunID: String
        let privateOrigin: String
        let issuedAtMS: Int64
        let expiresAtMS: Int64

        func facts(approval: Approval) throws -> [String: Any] {
            guard approval.valid, Wire.hex(workflowSHA, count: 40),
                  checkRunID.range(of: #"\A[1-9][0-9]{0,15}\z"#, options: .regularExpression) != nil,
                  let c = URLComponents(string: privateOrigin), c.scheme == "https",
                  let host = c.host, !host.isEmpty, host.lowercased() != "api.djconnect.dev",
                  c.path.isEmpty, c.port == nil, c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
                  c.url?.absoluteString == privateOrigin,
                  issuedAtMS > 0, expiresAtMS > issuedAtMS, expiresAtMS <= approval.scope.expiresAtMS,
                  expiresAtMS - issuedAtMS <= 600_000 else { throw Wire.Failure.closed }
            let facts: [String: Any] = [
                "version": 1, "scope": Wire.scope, "role": Wire.brokerID, "architecture": "arm64",
                "target_device": "macmini", "ha_environment": "ha-dev", "apns_environment": "sandbox",
                "approval_id": approval.scope.approvalID, "ha_install_sha256": approval.scope.installationSHA256,
                "credential_id": approval.credentialID, "pairing_epoch": approval.pairingEpoch,
                "pair_binding": approval.pairBinding, "core_key_thumbprint": approval.coreKeyThumbprint,
                "operation_id": approval.scope.operationID, "host_binding": approval.hostBinding,
                "runtime_run_id": approval.scope.runID, "runtime_run_attempt": approval.scope.runAttempt,
                "runtime_workflow_sha": workflowSHA, "runtime_check_run_id": checkRunID, "private_origin": privateOrigin,
                "catalog_run_id": approval.release.runID, "catalog_run_attempt": approval.release.runAttempt,
                "candidate_sha": approval.release.candidateSHA, "signed_build": approval.release.build,
                "core_manifest_sha256": approval.coreManifestSHA256,
                "distribution_receipt_sha256": approval.release.distributionReceiptSHA256,
                "signed_executable_sha256": approval.release.signedExecutableSHA256, "app_cdhash": approval.appCDHash,
                "broker_cdhash": approval.scope.brokerCDHash, "broker_leaf_sha1": approval.scope.brokerCertificateSHA1,
                "witness_public_key_sha256": Wire.digest(approval.approvedWitnessPublicKey),
                "issued_at_ms": issuedAtMS, "expires_at_ms": expiresAtMS,
            ]
            return facts
        }

        func signingBytes(approval: Approval) throws -> Data {
            try MacRuntimeWitness.canonical(["DJC-MACOS-PROTECTED-RUN-MOUNT-V1", facts(approval: approval)])
        }

        func verifies(signature: Data, issuerPublicKey: Data, trustedIssuerSHA256: String,
                      approval: Approval, nowMS: Int64) -> Bool {
            guard issuedAtMS <= nowMS, nowMS < expiresAtMS, signature.count == 64,
                  Wire.hex(trustedIssuerSHA256, count: 64), Wire.digest(issuerPublicKey) == trustedIssuerSHA256,
                  issuerPublicKey != approval.approvedWitnessPublicKey,
                  let payload = try? signingBytes(approval: approval),
                  let issuer = try? P256.Signing.PublicKey(x963Representation: issuerPublicKey),
                  let proof = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
            return issuer.isValidSignature(proof, for: payload)
        }
    }

    /// This capability must be manufactured only by the independently trusted
    /// protected-run loader. No environment flag, self-reported approval or
    /// fixture can manufacture it. No loader is wired to normal distribution.
    struct ProtectedMount {
        fileprivate let approval: Approval
        fileprivate let verified: MacPreReadyXPC.VerifiedPins
        fileprivate let exchange: Exchange

        private init(approval: Approval, verified: MacPreReadyXPC.VerifiedPins, exchange: Exchange) {
            self.approval = approval
            self.verified = verified
            self.exchange = exchange
        }

        static func requireVerifiedMount() throws -> Self { throw Wire.Failure.closed }

        /// Called only by the future protected loader. The signature is
        /// verified against an independently pinned key; the witness signing
        /// key, local pins and trusted direct adapter must cover that same
        /// run. This does not register or start any Mach service.
        static func bind(approval: Approval, grant: RunGrant, signature: Data, issuerPublicKey: Data,
                         trustedIssuerSHA256: String, trustedPrivateOrigin: String,
                         receiptIssuerPublicKey: Data, trustedReceiptIssuerSHA256: String,
                         verified: MacPreReadyXPC.VerifiedPins, witnessKey: P256.Signing.PrivateKey,
                         sender: MacCanaryProtectedSender, nowMS: Int64) async throws -> Self {
            guard grant.privateOrigin == trustedPrivateOrigin, sender.uses(approvedOrigin: trustedPrivateOrigin),
                  grant.verifies(signature: signature, issuerPublicKey: issuerPublicKey,
                      trustedIssuerSHA256: trustedIssuerSHA256, approval: approval, nowMS: nowMS),
                  // No code identity may be obtained from the XPC peer or
                  // caller JSON. Both static pins must already be measured.
                  verified.requirements.app.codeDirectoryHash == approval.appCDHash,
                  verified.requirements.broker.codeDirectoryHash == approval.scope.brokerCDHash
                  else { throw Wire.Failure.closed }
            let controlPlane = try MacCanaryProtectedPhases(approval: approval, grant: grant, grantSignature: signature,
                receiptIssuerPublicKey: receiptIssuerPublicKey, trustedReceiptIssuerSHA256: trustedReceiptIssuerSHA256,
                grantIssuerSHA256: trustedIssuerSHA256, sender: sender, clock: { MacPreReadyXPC.Time.current.unixMS })
            let exchange = try Exchange(approval: approval, requirements: verified.requirements,
                key: witnessKey, controlPlane: controlPlane)
            try await controlPlane.ready()
            return .init(approval: approval, verified: verified, exchange: exchange)
        }
    }

    /// The future run-bound listener receives exactly one OS-validated app
    /// connection. It is not a publicly mountable service or a fixture grant.
    final class ListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
        private let protected: ProtectedMount
        private let source: NSXPCListener
        private let lock = NSLock()
        private var accepted = false

        init(listener: NSXPCListener, protected: ProtectedMount) {
            self.protected = protected
            source = listener
            super.init()
            listener.setConnectionCodeSigningRequirement(protected.verified.requirements.app.requirement)
            listener.delegate = self
        }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            guard listener === source, protected.approval.scope.expiresAtMS > MacPreReadyXPC.Time.current.unixMS,
                  lock.withLock({ if accepted { return false }; accepted = true; return true }) else { return false }
            connection.setCodeSigningRequirement(protected.verified.requirements.app.requirement)
            connection.exportedInterface = NSXPCInterface(with: DJConnectMacCanaryBrokerXPC.self)
            connection.exportedObject = MacCanaryBrokerExport(protected.exchange)
            let retire: @Sendable () -> Void = { [exchange = protected.exchange] in Task { await exchange.retire() } }
            connection.interruptionHandler = retire
            connection.invalidationHandler = retire
            connection.resume() // Kernel checks the exact running peer before exporting any operation.
            return true
        }
    }
}
