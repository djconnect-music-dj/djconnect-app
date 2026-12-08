import CoreFoundation
import CryptoKit
import Foundation

/// Unmounted runner-only adapter for the API's authenticated pre-challenge
/// readiness, pending comparison and final one-shot retention. Not the XPC
/// probe nonce or a new route on the ordinary app or on Home Assistant.
actor MacCanaryProtectedPhases: MacCanaryProtectedBroker.ApprovedControlPlane {
    typealias Broker = MacCanaryProtectedBroker
    typealias Wire = DJConnectMacCanaryWire
    static let readyPath = Broker.path + "/ready"
    static let reservePath = Broker.path + "/reserve-pending-original"
    static let domain = "DJC-MACOS-PROTECTED-PHASE-RECEIPT-V1"

    private enum State {
        case fresh, inFlight, ready(VerifiedReceipt, count: Int), reserved(VerifiedReceipt), terminal
    }
    private var state: State = .fresh
    private let approval: Broker.Approval
    private let grant: Broker.RunGrant
    private let grantBytes: Data
    private let grantSignatureB64: String
    private let grantSHA: String
    private let cohortSHA: String
    private let nonce: String
    private let issuer: P256.Signing.PublicKey
    private let sender: MacCanaryProtectedSender
    private let clock: @Sendable () -> Int64

    init(approval: Broker.Approval, grant: Broker.RunGrant, grantSignature: Data,
         receiptIssuerPublicKey: Data, trustedReceiptIssuerSHA256: String,
         grantIssuerSHA256: String, sender: MacCanaryProtectedSender, clock: @escaping @Sendable () -> Int64) throws {
        guard grantSignature.count == 64, grant.expiresAtMS == approval.scope.expiresAtMS,
              sender.uses(approvedOrigin: grant.privateOrigin),
              Wire.hex(trustedReceiptIssuerSHA256, count: 64),
              Wire.digest(receiptIssuerPublicKey) == trustedReceiptIssuerSHA256,
              trustedReceiptIssuerSHA256 != grantIssuerSHA256,
              receiptIssuerPublicKey != approval.approvedWitnessPublicKey
        else { throw Wire.Failure.closed }
        self.approval = approval
        self.grant = grant
        self.sender = sender
        self.clock = clock
        self.issuer = try .init(x963Representation: receiptIssuerPublicKey)
        var facts = try grant.facts(approval: approval)
        self.grantBytes = try MacRuntimeWitness.canonical(facts)
        self.grantSHA = Wire.digest(grantBytes)
        facts.removeValue(forKey: "issued_at_ms")
        facts.removeValue(forKey: "expires_at_ms")
        self.cohortSHA = Wire.digest(try MacRuntimeWitness.canonical(facts))
        self.grantSignatureB64 = Self.b64url(grantSignature)
        var random = SystemRandomNumberGenerator()
        self.nonce = Self.b64url(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &random) }))
    }

    private func live() throws -> Int64 {
        try Task.checkCancellation()
        let at = clock()
        guard grant.issuedAtMS <= at, at < grant.expiresAtMS,
              approval.scope.permits(installation: approval.installationID, now: at) else { throw Wire.Failure.closed }
        return at
    }

    private func base(_ phase: String) throws -> [String: Any] {
        let facts = try JSONSerialization.jsonObject(with: grantBytes)
        return ["version":1,"phase":phase,"probe_nonce":nonce,"grant":facts,"grant_signature_b64url":grantSignatureB64]
    }

    func ready() async throws {
        let count: Int
        switch state {
        case .fresh: count = 1
        case .ready(_, 1): count = 2 // Binder preflight then foreground XPC discovery.
        default: throw Wire.Failure.closed
        }
        state = .inFlight
        do {
            _ = try live()
            let response = try await sender.sendPhase(path: Self.readyPath, body: MacRuntimeWitness.canonical(base("ready")))
            let ready = try verify(response, phase: "ready", after: grant.issuedAtMS, expires: grant.expiresAtMS,
                                   transcript: nil, at: live())
            guard case .inFlight = state else { throw Wire.Failure.closed }
            state = .ready(ready, count: count)
        } catch { state = .terminal; throw error }
    }

    func reservePendingOriginal(_ original: MacRuntimeWitness.Challenge) async throws {
        guard case .ready(let ready, _) = state,
              original.credentialID == approval.credentialID, original.installationID == approval.installationID,
              original.operationID == approval.scope.operationID, original.pairingEpoch == approval.pairingEpoch,
              original.pairBinding == approval.pairBinding, original.coreKeyThumbprint == approval.coreKeyThumbprint,
              original.challengeExpiresAt - 120_000 >= ready.issuedAtMS
        else { state = .terminal; throw Wire.Failure.closed }
        state = .inFlight
        do {
            let at = try live()
            guard at < original.challengeExpiresAt else { throw Wire.Failure.closed }
            var body = try base("reserve_pending_original")
            body["pending"] = [
                "ha_install_id": original.installationID, "credential_id": original.credentialID,
                "operation_id": original.operationID, "pairing_generation": original.pairingEpoch,
                "pair_binding": original.pairBinding, "core_key_thumbprint": original.coreKeyThumbprint,
                "challenge_nonce": original.serverNonce, "transcript_sha256": original.transcriptSHA256,
                "challenge_expires_at_ms": original.challengeExpiresAt,
            ]
            body["ready_receipt"] = try ready.object()
            body["ready_receipt_signature_b64url"] = ready.signature
            let raw = try await sender.sendPhase(path:Self.reservePath,body:MacRuntimeWitness.canonical(body))
            let receipt = try verify(raw, phase:"reserved", after:original.challengeExpiresAt - 120_000,
                expires:min(ready.expiresAtMS,original.challengeExpiresAt),transcript:original.transcriptSHA256,at:live())
            guard case .inFlight = state else { throw Wire.Failure.closed }
            state = .reserved(receipt)
        } catch { state = .terminal; throw error }
    }

    func submit(path: String, oidcAudience: String, sealedBody: Data) async throws -> Data {
        guard case .reserved(let held) = state else { throw Wire.Failure.closed }
        state = .terminal // An uncertain final result never permits retransmission.
        let at = try live()
        guard path == Broker.path, at < held.expiresAtMS,
              var wrapper = try JSONSerialization.jsonObject(with: sealedBody) as? [String: Any],
              try MacRuntimeWitness.canonical(wrapper) == sealedBody,
              Set(wrapper.keys) == ["binding","witness","signature_b64url"],
              let binding = wrapper["binding"] as? [String: Any],
              binding["credential_id"] as? String == approval.credentialID,
              binding["operation_id"] as? String == approval.scope.operationID,
              binding["transcript_sha256"] as? String == held.transcript,
              let observed = Self.integer(binding["observed_at_ms"]), observed <= at,
              observed >= held.issuedAtMS, observed < held.expiresAtMS else { throw Wire.Failure.closed }
        wrapper["reservation_receipt"] = try held.object()
        wrapper["reservation_receipt_signature_b64url"] = held.signature
        let result = try await sender.send(path:path,oidcAudience:oidcAudience,sealedBody:MacRuntimeWitness.canonical(wrapper))
        guard try live() < held.expiresAtMS else { throw Wire.Failure.closed }
        return result
    }

    private struct VerifiedReceipt: Sendable {
        let bytes: Data
        let signature: String
        let issuedAtMS: Int64
        let expiresAtMS: Int64
        let transcript: String?
        func object() throws -> Any { try JSONSerialization.jsonObject(with: bytes) }
    }

    private func verify(_ raw: Data, phase: String, after: Int64, expires: Int64,
                        transcript: String?, at: Int64) throws -> VerifiedReceipt {
        let wrapper = try Self.strictReply(raw)
        let outer = Set(["version","state","probe_nonce","expires_at_ms","receipt","receipt_signature_b64url"])
        let inner = Set(["version","phase","approval_id","cohort_sha256","grant_sha256","probe_nonce","issued_at_ms","expires_at_ms"])
        let transcriptKey = transcript == nil ? Set<String>() : ["transcript_sha256"]
        guard Set(wrapper.keys) == outer.union(transcriptKey), Self.integer(wrapper["version"]) == 1,
              wrapper["state"] as? String == phase, wrapper["probe_nonce"] as? String == nonce,
              Self.integer(wrapper["expires_at_ms"]) == expires, wrapper["transcript_sha256"] as? String == transcript,
              let payload = wrapper["receipt"] as? [String: Any], Set(payload.keys) == inner.union(transcriptKey),
              Self.integer(payload["version"]) == 1, payload["phase"] as? String == phase,
              payload["approval_id"] as? String == approval.scope.approvalID, payload["cohort_sha256"] as? String == cohortSHA,
              payload["grant_sha256"] as? String == grantSHA, payload["probe_nonce"] as? String == nonce,
              payload["transcript_sha256"] as? String == transcript,
              let issued = Self.integer(payload["issued_at_ms"]), after <= issued, issued <= at,
              Self.integer(payload["expires_at_ms"]) == expires, at < expires,
              expires - issued <= (phase == "ready" ? 600_000 : 120_000),
              let signed = wrapper["receipt_signature_b64url"] as? String, let bytes = Self.unb64(signed,count:64),
              issuer.isValidSignature(try .init(rawRepresentation:bytes),
                for:try MacRuntimeWitness.canonical([Self.domain,payload])) else { throw Wire.Failure.closed }
        return .init(bytes:try MacRuntimeWitness.canonical(payload),signature:signed,
                     issuedAtMS:issued,expiresAtMS:expires,transcript:transcript)
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let result = Int64(number.stringValue), (1...9_007_199_254_740_991).contains(result) else { return nil }
        return result
    }

    static func b64url(_ value: Data) -> String {
        value.base64EncodedString().replacingOccurrences(of:"+",with:"-")
             .replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
    }

    private static func unb64(_ value: String,count: Int) -> Data? {
        guard value.utf8.count == (count*8+5)/6, value.utf8.allSatisfy({ byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
        }) else { return nil }
        let padded = value.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/") +
            String(repeating:"=",count:(4-value.utf8.count%4)%4)
        guard let decoded = Data(base64Encoded:padded), decoded.count == count, b64url(decoded) == value else { return nil }
        return decoded
    }

    /// The closed API reply contains only two levels of objects with ASCII
    /// string/positive-integer values. Check keys before Foundation can erase
    /// duplicates (including in the unsigned top-level convenience fields).
    private static func strictReply(_ raw: Data) throws -> [String: Any] {
        guard (1...1_024).contains(raw.count) else { throw Wire.Failure.invalid }
        let bytes = Array(raw)
        var at = 0
        func space() { while at<bytes.count && [9,10,13,32].contains(bytes[at]) { at += 1 } }
        func take(_ byte: UInt8) throws {
            space(); guard at<bytes.count, bytes[at] == byte else { throw Wire.Failure.invalid }; at += 1
        }
        func string() throws -> String {
            try take(34)
            let start=at
            while at<bytes.count, (65...90).contains(bytes[at]) || (97...122).contains(bytes[at]) ||
                (48...57).contains(bytes[at]) || bytes[at] == 45 || bytes[at] == 95 { at += 1 }
            guard at>start, at<bytes.count, bytes[at] == 34 else { throw Wire.Failure.invalid }
            defer { at += 1 }
            return String(decoding: bytes[start..<at],as:UTF8.self)
        }
        func object(_ depth:Int) throws {
            try take(123)
            var seen=Set<String>()
            while true {
                guard seen.insert(try string()).inserted else { throw Wire.Failure.invalid }
                try take(58); space()
                guard at<bytes.count else { throw Wire.Failure.invalid }
                if bytes[at] == 34 { _ = try string() }
                else if depth == 0 && bytes[at] == 123 { try object(1) }
                else {
                    let start=at
                    while at<bytes.count, (48...57).contains(bytes[at]) { at += 1 }
                    guard at>start, bytes[start] != 48 else { throw Wire.Failure.invalid }
                }
                space()
                if at<bytes.count, bytes[at] == 125 { at += 1; return }
                try take(44)
            }
        }
        try object(0); space()
        guard at == bytes.count, let fields = try JSONSerialization.jsonObject(with:raw) as? [String:Any]
        else { throw Wire.Failure.invalid }
        return fields
    }
}
