import CryptoKit
import Darwin
import Foundation
import Security
#if os(iOS) && !targetEnvironment(simulator)
@preconcurrency import ActivityKit
import DeviceCheck
import UIKit
#elseif os(macOS)
import AppKit
import DeviceCheck
#endif

extension Data.WritingOptions {
    static var pushEnrollmentJournal: Self {
        #if os(macOS)
        // Use the macOS volume-key protection class for ordinary Mac accounts.
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        [.atomic, .completeFileProtection]
        #endif
    }
}

/// A closed policy selector, not evidence that the SDK returned a specific
/// AAGUID. Only the API can verify that from the original Apple proof.
enum NeutralPairedTransportAttestationProfile: String {
    case macProjectRelease = "macos_project_release_v1"

    static func permits(_ profile: Self?, clientType: String, apnsEnvironment: String) -> Bool {
        switch (clientType, apnsEnvironment, profile) {
        case ("ios", "sandbox", nil), ("ios", "production", nil),
             ("macos", "sandbox", .macProjectRelease): return true
        default: return false
        }
    }

    /// Missing signed App Attest environment is not shorthand for production.
    /// The closed profile admits only the known native Mac signing shape.
    static func nativeMacSigningShape(bundleID: String?, applicationID: String?, teamID: String?,
                                      aps: String?, optIn: [String]?, appAttestEnvironmentPresent: Bool,
                                      releaseProfile: String?) -> Bool {
        bundleID == "dev.djconnect.mac" && teamID == "ZEML4LPXH4" &&
            applicationID == "ZEML4LPXH4.dev.djconnect.mac" &&
            aps == "development" && optIn == ["CDhash"] &&
            !appAttestEnvironmentPresent && releaseProfile == Self.macProjectRelease.rawValue
    }

    static func matches(_ object: [String: DirectRichWireJSON], profile: Self?) -> Bool {
        object["attestation_profile"] == profile.map { .string($0.rawValue) }
    }

    static func fields(_ base: Set<String>, profile: Self?) -> Set<String> {
        profile == nil ? base : base.union(["attestation_profile"])
    }

    static func selector(apnsEnvironment: String, profile: Self?, operationID: String? = nil,
                         expiredPredecessorID: String? = nil) -> DirectRichWireJSON {
        var fields: [String: DirectRichWireJSON] = [
            "version": .integer(1), "apns_environment": .string(apnsEnvironment),
        ]
        if let profile { fields["attestation_profile"] = .string(profile.rawValue) }
        if let operationID { fields["operation_id"] = .string(operationID) }
        if let expiredPredecessorID { fields["expired_predecessor_id"] = .string(expiredPredecessorID) }
        return .object(fields)
    }
}

/// Closed wire for the neutral installation transport. None of its replies
/// grants a delivery role, a channel preference or a native surface lease.
struct NeutralPairedTransportChallenge {
    static let path = "/api/djconnect/v1/push/native/paired-transport/"
    static let audience = "djconnect-installation-paired-transport"

    let reply: Data
    let operationID: String
    let clientDataHash: Data
    private let receiptBinding: [String: DirectRichWireJSON]
    private let pairing: [String: DirectRichWireJSON]
    private let deadline: ContinuousClock.Instant
    let expiresAt: Int64
    private let metadataOnly: Bool

    init(reply: Data, installation: String, clientType: String, environment: String,
         profile: NeutralPairedTransportAttestationProfile? = nil, started: ContinuousClock.Instant,
         now: Int64 = Self.wallMilliseconds, metadataOnly: Bool = false) throws {
        typealias Profile = NeutralPairedTransportAttestationProfile
        guard Profile.permits(profile, clientType: clientType, apnsEnvironment: environment),
              let envelope = try DirectRichWireJSON.parse(reply, maximumBytes: 4_096).object,
              Set(envelope.keys) == ["version", "challenge", "original"], envelope["version"] == .integer(1),
              let challenge = envelope["challenge"]?.object, let original = envelope["original"]?.object,
              Set(challenge.keys) == Profile.fields(["version", "audience", "operation_id", "ha_install_id",
                "install_credential_id", "challenge_id", "challenge_nonce", "expires_at_ms"], profile: profile),
              Set(original.keys) == Profile.fields(["version", "operation_id", "pairing_generation", "pair_binding",
                "owner_binding", "device_binding", "core_key_thumbprint", "client_type", "apns_environment"], profile: profile),
              Profile.matches(challenge, profile: profile), Profile.matches(original, profile: profile),
              challenge["version"] == .integer(1), original["version"] == .integer(1),
              challenge["audience"] == .string(Self.audience), challenge["ha_install_id"] == .string(installation),
              original["client_type"] == .string(clientType), original["apns_environment"] == .string(environment),
              let operation = original["operation_id"]?.string, Self.validID(operation),
              challenge["operation_id"] == .string(operation),
              ["ha_install_id", "install_credential_id", "challenge_id"].allSatisfy({ Self.validID(challenge[$0]?.string) }),
              Self.validID(original["pairing_generation"]?.string),
              ["pair_binding", "owner_binding", "device_binding", "core_key_thumbprint"].allSatisfy({
                Self.matches(original[$0]?.string, "[a-f0-9]{64}")
              }),
              let nonce = challenge["challenge_nonce"]?.string, Self.validNonce(nonce),
              let expiry = challenge["expires_at_ms"]?.integer, expiry > 0,
              metadataOnly || (expiry > now && expiry <= now + 120_000)
        else { throw DJConnectError.invalidResponse }

        let transcript = try DirectRichWireJSON.array([
            .string("DJC-INSTALLATION-PAIRED-TRANSPORT-V1"), .string("POST"),
            .string("/v1/push/native/installation/transport/register"), .object(challenge), .object(original),
        ]).canonicalData()
        let hash = Data(SHA256.hash(data: transcript))
        self.reply = reply
        operationID = operation
        clientDataHash = hash
        expiresAt = expiry
        self.metadataOnly = metadataOnly
        pairing = original.filter { $0.key != "operation_id" }
        deadline = metadataOnly ? .now
            : min(started.advanced(by: .seconds(120)), ContinuousClock.now.advanced(by: .milliseconds(expiry - now)))
        var binding: [String: DirectRichWireJSON] = [
            "version": .integer(1), "state": .string("registered"), "audience": .string(Self.audience),
            "operation_id": .string(operation), "ha_install_id": .string(installation),
            "install_credential_id": challenge["install_credential_id"]!,
            "pairing_generation": original["pairing_generation"]!, "core_key_thumbprint": original["core_key_thumbprint"]!,
            "client_type": .string(clientType), "apns_environment": .string(environment),
            "transcript_sha256": .string(hash.map { String(format: "%02x", $0) }.joined()),
        ]
        binding["attestation_profile"] = profile.map { .string($0.rawValue) }
        receiptBinding = binding
    }

    var isCurrent: Bool { !metadataOnly && ContinuousClock.now < deadline && Self.wallMilliseconds < expiresAt }

    func isSuccessor(of predecessor: Self) -> Bool {
        isCurrent && operationID != predecessor.operationID && pairing == predecessor.pairing &&
            receiptBinding["install_credential_id"] == predecessor.receiptBinding["install_credential_id"] &&
            receiptBinding["ha_install_id"] == predecessor.receiptBinding["ha_install_id"]
    }

    func registration(key: String, proof: Data) throws -> Data {
        guard let bytes = Data(base64Encoded: key), bytes.count == 32, bytes.base64EncodedString() == key,
              (1...10_000).contains(proof.count) else { throw DJConnectError.invalidResponse }
        return try DirectRichWireJSON.object([
            "version": .integer(1), "operation_id": .string(operationID),
            "apple_proof": .object(["key_id_b64": .string(key), "proof_b64": .string(proof.base64EncodedString())]),
        ]).canonicalData()
    }

    func receiptRecoveryRegistration(key: String, proof: Data, established: (operation: String, key: String)?) throws -> Data {
        if let established {
            guard established.operation == operationID, established.key == key else { throw DJConnectError.invalidResponse }
        }
        return try registration(key: key, proof: proof)
    }

    func validateReceipt(_ bytes: Data, now: Int64 = Self.wallMilliseconds, forCustodyOnly: Bool = false) throws {
        guard var reply = try DirectRichWireJSON.parse(bytes, maximumBytes: 4_096).object,
              let expiry = reply.removeValue(forKey: "evidence_expires_at_ms")?.integer,
              expiry > 0, (forCustodyOnly || expiry > now), reply == receiptBinding else {
            throw DJConnectError.invalidResponse
        }
    }

    func recoveredReceipt(_ response: Data, now: Int64 = Self.wallMilliseconds) throws -> Data {
        guard let fields = try DirectRichWireJSON.parse(response, maximumBytes: 4_096).object,
              Set(fields.keys) == ["version", "state", "expires_at_ms", "receipt"],
              fields["version"] == .integer(1), fields["state"] == .string("retained"),
              let expiry = fields["expires_at_ms"]?.integer,
              let receipt = fields["receipt"]?.object,
              receipt["evidence_expires_at_ms"] == .integer(expiry) else {
            throw DJConnectError.invalidResponse
        }
        let bytes = try DirectRichWireJSON.object(receipt).canonicalData()
        try validateReceipt(bytes, now: now)
        return bytes
    }

    func refreshedReceipt(_ original: Data, expiresAt: Int64, now: Int64 = Self.wallMilliseconds) throws -> Data {
        try validateReceipt(original, forCustodyOnly: true)
        guard expiresAt > now else { throw DJConnectError.invalidResponse }
        var current = receiptBinding
        current["evidence_expires_at_ms"] = .integer(expiresAt)
        return try DirectRichWireJSON.object(current).canonicalData()
    }

    func hostWakePairing(from receipt: Data, now: Int64 = Self.wallMilliseconds) throws -> OrdinaryHostWakeWire.Pairing {
        try validateReceipt(receipt, now: now)
        guard let fields = try DirectRichWireJSON.parse(receipt, maximumBytes: 4096).object,
              let installation = fields["ha_install_id"]?.string, let credential = fields["install_credential_id"]?.string,
              let generation = fields["pairing_generation"]?.string, let thumbprint = fields["core_key_thumbprint"]?.string,
              let expiresAt = fields["evidence_expires_at_ms"]?.integer else { throw DJConnectError.invalidResponse }
        return .init(installation: installation, credential: credential, generation: generation, operation: operationID,
            coreThumbprint: thumbprint, expiresAt: expiresAt)
    }

    private static var wallMilliseconds: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    private static func validID(_ value: String?) -> Bool { matches(value, "[A-Za-z0-9_-]{1,128}") }
    private static func matches(_ value: String?, _ expression: String) -> Bool {
        guard let value else { return false }
        return DirectRichRequest.matches(value, expression)
    }
    private static func validNonce(_ nonce: String) -> Bool {
        guard matches(nonce, "[A-Za-z0-9_-]{43}"),
              let data = Data(base64Encoded: nonce.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + "="), data.count == 32 else { return false }
        return data.base64EncodedString().dropLast().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_") == nonce
    }
}

enum NeutralPairedTransportBootstrapReply: Equatable {
    case ready, pending, proofRequired

    init(body: Data, isProofRequiredStatus: Bool) throws {
        guard let fields = try DirectRichWireJSON.parse(body, maximumBytes: 512).object else {
            throw DJConnectError.invalidResponse
        }
        if isProofRequiredStatus {
            guard fields == ["error": .string("native_transport_bootstrap_proof_required")] else {
                throw DJConnectError.invalidResponse
            }
            self = .proofRequired
        } else {
            switch fields {
            case ["version": .integer(1), "state": .string("ready")]: self = .ready
            case ["version": .integer(1), "state": .string("pending")]: self = .pending
            default: throw DJConnectError.invalidResponse
            }
        }
    }
}

/// Server status is comparison data for this one original. It cannot confer
/// SDK, assertion or push authority. An unknown response must remain closed.
struct NeutralPairedTransportStatus {
    // Core and Relay independently enforce the server-side renewal window.
    private static let renewalLeadMilliseconds: Int64 = 300_000

    enum State: String {
        case absent, pending, registered, expired, stale, retired
        case expiredUnregistered = "expired_unregistered"
        case expiredAppleEvidence = "expired_apple_evidence"
    }
    let state: State
    let expiry: Int64?
    private let profile: NeutralPairedTransportAttestationProfile?

    init(body: Data, profile: NeutralPairedTransportAttestationProfile? = nil) throws {
        typealias Profile = NeutralPairedTransportAttestationProfile
        guard let fields = try DirectRichWireJSON.parse(body, maximumBytes: 512).object,
              Set(fields.keys) == Profile.fields(["version", "state", "expires_at_ms"], profile: profile),
              Profile.matches(fields, profile: profile),
              fields["version"] == .integer(1), let label = fields["state"]?.string,
              let state = State(rawValue: label) else { throw DJConnectError.invalidResponse }
        if state == .absent {
            guard fields["expires_at_ms"] == .null else { throw DJConnectError.invalidResponse }
            expiry = nil
        } else {
            guard let expiry = fields["expires_at_ms"]?.integer, expiry > 0 else {
                throw DJConnectError.invalidResponse
            }
            self.expiry = expiry
        }
        self.state = state
        self.profile = profile
    }

    /// A signed Core renewal can change the lifetime of the exact retained
    /// receipt. A status read cannot create missing proof or authorize a new key.
    func refreshedMacProjectReceipt(_ saved: Data, original: NeutralPairedTransportChallenge,
                                    now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> Data {
        guard profile == .macProjectRelease, state == .registered, let expiry,
              try DirectRichWireJSON.parse(saved, maximumBytes: 4096).object?["attestation_profile"]
                == .string(NeutralPairedTransportAttestationProfile.macProjectRelease.rawValue)
        else { throw DJConnectError.invalidResponse }
        return try original.refreshedReceipt(saved, expiresAt: expiry, now: now)
    }

    func permitsExpiredEvidenceRecovery(clientType: String, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Bool {
        guard clientType == "ios", state == .expiredAppleEvidence, let expiry else { return false }
        return expiry <= now
    }

    func needsLostReceiptRecovery(clientType: String, hasSavedReceipt: Bool) -> Bool {
        clientType == "ios" && !hasSavedReceipt && (state == .registered || state == .stale)
    }

    @MainActor func restoreEvidenceReply<Reply>(hasRetainedEvidence: @autoclosure () throws -> Bool,
                                               now: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
                                               exchange: @MainActor () async throws -> Reply) async throws -> Reply? {
        if state == .stale {
            // An expired server receipt can only be used after verified recovery.
            return try await exchange()
        }
        guard state == .registered, let expiry else { return nil }
        let renewalDue = expiry - max(0, now) <= Self.renewalLeadMilliseconds
        guard try !hasRetainedEvidence() || renewalDue else { return nil }
        do {
            return try await exchange()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            // An already registered receipt keeps its original expiry.
            return nil
        }
    }

    func permitsNewChallenge(predecessorExpiry: Int64, submitted: Bool, hasReceipt: Bool,
                             hasEstablishedKey: Bool) -> Bool {
        guard expiry == predecessorExpiry, !hasReceipt, !hasEstablishedKey else { return false }
        // Only the explicit unregistered state resolves an ambiguous staged submission.
        return state == .expiredUnregistered || (state == .expired && !submitted)
    }
}

/// Extracts public key material from a retained App Attest object. The
/// server's signed attestation verification and registration are separate.
enum NeutralAppAttestPublicEvidence {
    static func publicKey(attestation: Data, keyID: String) throws -> Data {
        guard (1...10_000).contains(attestation.count),
              let identifier = Data(base64Encoded: keyID), identifier.count == 32,
              identifier.base64EncodedString() == keyID else { throw DJConnectError.invalidResponse }
        var reader = Reader(bytes: Array(attestation))
        guard try reader.length(major: 5) == 3 else { throw DJConnectError.invalidResponse }
        var fields = Set<String>()
        var certificate: Data?
        for _ in 0..<3 {
            let field = try reader.text(maximum: 16)
            guard fields.insert(field).inserted else { throw DJConnectError.invalidResponse }
            switch field {
            case "fmt":
                guard try reader.text(maximum: 16) == "apple-appattest" else { throw DJConnectError.invalidResponse }
            case "authData":
                _ = try reader.contents(major: 2, maximum: 2048)
            case "attStmt":
                certificate = try reader.leafCertificate()
            default:
                throw DJConnectError.invalidResponse
            }
        }
        guard reader.isAtEnd, let certificate,
              let leaf = SecCertificateCreateWithData(nil, certificate as CFData),
              let key = SecCertificateCopyKey(leaf),
              let point = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              point.count == 65, Data(SHA256.hash(data: point)) == identifier else {
            throw DJConnectError.invalidResponse
        }
        return try P256.Signing.PublicKey(x963Representation: point).derRepresentation
    }

    private struct Reader {
        let bytes: [UInt8]
        private var position = 0
        var isAtEnd: Bool { position == bytes.count }

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func length(major: UInt8) throws -> Int {
            let first = try read()
            guard first >> 5 == major else { throw DJConnectError.invalidResponse }
            let additional = first & 31
            if additional < 24 { return Int(additional) }
            guard (24...26).contains(additional) else { throw DJConnectError.invalidResponse }
            var value = 0
            for _ in 0..<(1 << Int(additional - 24)) {
                value = (value << 8) | Int(try read())
            }
            return value
        }

        mutating func contents(major: UInt8, maximum: Int) throws -> Data {
            let count = try length(major: major)
            guard (1...maximum).contains(count), count <= bytes.count - position else {
                throw DJConnectError.invalidResponse
            }
            defer { position += count }
            return Data(bytes[position..<(position + count)])
        }

        mutating func text(maximum: Int) throws -> String {
            let raw = try contents(major: 3, maximum: maximum)
            guard let text = String(data: raw, encoding: .utf8) else { throw DJConnectError.invalidResponse }
            return text
        }

        mutating func leafCertificate() throws -> Data {
            guard try length(major: 5) == 2 else { throw DJConnectError.invalidResponse }
            var fields = Set<String>()
            var leaf: Data?
            for _ in 0..<2 {
                let field = try text(maximum: 8)
                guard fields.insert(field).inserted else { throw DJConnectError.invalidResponse }
                switch field {
                case "x5c":
                    guard try length(major: 4) == 2 else { throw DJConnectError.invalidResponse }
                    leaf = try contents(major: 2, maximum: 8192)
                    _ = try contents(major: 2, maximum: 8192)
                case "receipt":
                    _ = try contents(major: 2, maximum: 10_000)
                default:
                    throw DJConnectError.invalidResponse
                }
            }
            guard let leaf else { throw DJConnectError.invalidResponse }
            return leaf
        }

        private mutating func read() throws -> UInt8 {
            guard position < bytes.count else { throw DJConnectError.invalidResponse }
            defer { position += 1 }
            return bytes[position]
        }
    }
}

/// Holds the only effect sequence. The challenge supplier runs before the
/// durable claim and the SDK. No recorded bytes select a fresh SDK operation.
@MainActor enum NeutralPairedTransportOperation {
    static func run(
        challenge: () async throws -> NeutralPairedTransportChallenge,
        claim: (NeutralPairedTransportChallenge) throws -> Void,
        generate: () async throws -> String,
        attest: (String, Data) async throws -> Data,
        register: (NeutralPairedTransportChallenge, String, Data) async throws -> Void,
        isCurrent: () -> Bool
    ) async throws {
        func check(_ original: NeutralPairedTransportChallenge) throws {
            try Task.checkCancellation()
            guard isCurrent(), original.isCurrent else { throw CancellationError() }
        }
        let original = try await challenge()
        try check(original)
        try claim(original)
        try check(original)
        let key = try await generate()
        try check(original)
        guard let keyBytes = Data(base64Encoded: key), keyBytes.count == 32,
              keyBytes.base64EncodedString() == key else { throw DJConnectError.invalidResponse }
        let proof = try await attest(key, original.clientDataHash)
        try check(original)
        try await register(original, key, proof)
        try check(original)
    }
}

#if (os(iOS) && !targetEnvironment(simulator)) || os(macOS)
/// App-private, backup-excluded storage. An occupied claim is never hidden
/// or removed on an uncertain OS outcome. app Sandbox and file protection
/// keep the original credential and proof out of application-group storage.
struct NeutralPairedTransportJournal {
    private let root: URL
    private let scope: String
    private let name: String
    private var directory: URL { root.appendingPathComponent(name, isDirectory: true) }

    init(name: String, supportDirectory: URL? = nil) throws {
        let support = try supportDirectory ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        var root = support.appendingPathComponent("DJConnectNeutralPairedTransport-v1", isDirectory: true)
        guard mkdir(root.path, 0o700) == 0 || errno == EEXIST else {
            throw DJConnectError.invalidResponse
        }
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw DJConnectError.invalidResponse }
        defer { close(descriptor) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        self.init(root: root, scope: name, name: name)
    }

    private init(root: URL, scope: String, name: String) {
        self.root = root
        self.scope = scope
        self.name = name
    }

    private func withRoot<Result>(_ work: (Int32) throws -> Result) throws -> Result {
        let folder = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard folder >= 0 else { throw DJConnectError.invalidResponse }
        defer { close(folder) }
        return try work(folder)
    }

    /// The lock spans status selection and SDK entry for this exact local pair.
    /// No second process can claim a successor while the first is recording it.
    func lock() throws -> Int32 {
        try withRoot { root in
            let handle = openat(root, "lock-" + scope, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard handle >= 0 else { throw DJConnectError.invalidResponse }
            guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
                close(handle)
                throw DJConnectError.invalidResponse
            }
            return handle
        }
    }

    func isOccupied() throws -> Bool {
        try withRoot { root in
            var info = stat()
            if fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
            guard errno == ENOENT else { throw DJConnectError.invalidResponse }
            return false
        }
    }

    private func journal(for operation: String) -> Self {
        let hash = SHA256.hash(data: Data(operation.utf8)).map { String(format: "%02x", $0) }.joined()
        return .init(root: root, scope: scope, name: scope + "-" + hash)
    }

    func current() throws -> (journal: Self, successor: String?) {
        guard let pointer = try read("current-operation", maximum: 128) else { return (self, nil) }
        guard let operation = String(data: pointer, encoding: .utf8),
              DirectRichRequest.matches(operation, "[A-Za-z0-9_-]{1,128}") else { throw DJConnectError.invalidResponse }
        let selected = journal(for: operation)
        guard try selected.isOccupied() else { throw DJConnectError.invalidResponse }
        return (selected, operation)
    }

    func claim(original: Data) throws {
        try withRoot { root in
            guard mkdirat(root, name, 0o700) == 0, fsync(root) == 0 else { throw DJConnectError.invalidResponse }
        }
        try persist(original, at: "original.json")
    }

    func claimSuccessor(_ challenge: NeutralPairedTransportChallenge, expiredEvidencePredecessor: String? = nil) throws -> Self {
        let candidate = journal(for: challenge.operationID)
        if try candidate.isOccupied() {
            guard try candidate.original() == challenge.reply else { throw DJConnectError.invalidResponse }
        } else {
            try candidate.claim(original: challenge.reply)
        }
        if let expiredEvidencePredecessor {
            guard challenge.operationID != expiredEvidencePredecessor,
                  DirectRichRequest.matches(expiredEvidencePredecessor, "[A-Za-z0-9_-]{1,128}")
            else { throw DJConnectError.invalidResponse }
            if let existing = try candidate.expiredEvidencePredecessor() {
                guard existing == expiredEvidencePredecessor else { throw DJConnectError.invalidResponse }
            } else {
                try candidate.persist(Data(expiredEvidencePredecessor.utf8), at: "expired-evidence-predecessor")
            }
        } else if try candidate.expiredEvidencePredecessor() != nil {
            throw DJConnectError.invalidResponse
        }
        // The verified original and exclusive claim are durable before this
        // exact SDK operation becomes the current one for the local pair.
        try persist(Data(challenge.operationID.utf8), at: "current-operation")
        return candidate
    }

    func expiredEvidencePredecessor() throws -> String? {
        guard let raw = try read("expired-evidence-predecessor", maximum: 128) else { return nil }
        guard let operation = String(data: raw, encoding: .utf8),
              DirectRichRequest.matches(operation, "[A-Za-z0-9_-]{1,128}") else { throw DJConnectError.invalidResponse }
        return operation
    }

    func original() throws -> Data {
        guard let value = try read("original.json", maximum: 4_096) else { throw DJConnectError.invalidResponse }
        return value
    }

    struct Pending: Codable {
        let original: Data
        let key: String
        let proof: Data
    }

    func pending() throws -> Pending? {
        guard let raw = try read("registration.json", maximum: 20_000) else { return nil }
        let pending = try JSONDecoder().decode(Pending.self, from: raw)
        guard try pending.original == original() else { throw DJConnectError.invalidResponse }
        return pending
    }

    func stage(_ value: Pending) throws {
        try persist(JSONEncoder().encode(value), at: "registration.json")
    }

    func retainReceipt(_ receipt: Data) throws {
        try persist(receipt, at: "registered.json")
    }

    func savedReceipt() throws -> Data? {
        try read("renewed-receipt.json", maximum: 4_096) ?? read("registered.json", maximum: 4_096)
    }

    func retainRefreshedReceipt(_ receipt: Data) throws {
        try persist(receipt, at: "renewed-receipt.json")
    }

    func hasRetainedRenewalEvidence() throws -> Bool {
        try read("renewal-evidence", maximum: 1) == Data([1])
    }

    func retainRenewalEvidenceConfirmation() throws {
        try persist(Data([1]), at: "renewal-evidence")
    }

    private func inside<Result>(_ work: (Int32) throws -> Result) throws -> Result {
        try withRoot { root in
            let folder = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard folder >= 0 else { throw DJConnectError.invalidResponse }
            defer { close(folder) }
            return try work(folder)
        }
    }

    private func read(_ file: String, maximum: Int) throws -> Data? {
        try inside { folder in
            let descriptor = openat(folder, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if descriptor < 0 && errno == ENOENT { return nil }
            guard descriptor >= 0 else { throw DJConnectError.invalidResponse }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  (1...maximum).contains(Int(info.st_size)),
                  let content = try handle.read(upToCount: maximum + 1), content.count == Int(info.st_size)
            else { throw DJConnectError.invalidResponse }
            return content
        }
    }

    private func persist(_ bytes: Data, at name: String) throws {
        try inside { folder in
            let file = directory.appendingPathComponent(name)
            try bytes.write(to: file, options: .pushEnrollmentJournal)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.synchronize()
            guard fsync(folder) == 0 else { throw DJConnectError.invalidResponse }
        }
    }
}

/// Device-only Keychain storage for the established Apple key ID through app
/// updates. This is custody of a known identifier, never current enrollment.
private struct NeutralPairedTransportEstablishedKey {
    struct Reference: Codable, Equatable {
        let operation: String
        let key: String
        let publicSPKI: Data?
    }
    let scope: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.djconnect.neutral-paired-transport.established-v1",
         kSecAttrAccount as String: scope,
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: true]
    }

    func load() throws -> Reference? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data, bytes.count <= 512,
              let reference = try? JSONDecoder().decode(Reference.self, from: bytes),
              DirectRichRequest.matches(reference.operation, "[A-Za-z0-9_-]{1,128}"),
              let key = Data(base64Encoded: reference.key), key.count == 32,
              key.base64EncodedString() == reference.key else { throw DJConnectError.invalidResponse }
        if let stored = reference.publicSPKI {
            guard let publicKey = try? P256.Signing.PublicKey(derRepresentation: stored),
                  publicKey.derRepresentation == stored,
                  Data(SHA256.hash(data: publicKey.x963Representation)) == key else {
                throw DJConnectError.invalidResponse
            }
        }
        return reference
    }

    func retain(operation: String, key: String, attestation: Data, replacing: Reference? = nil) throws {
        let publicSPKI = try? NeutralAppAttestPublicEvidence.publicKey(attestation: attestation, keyID: key)
        let reference = Reference(operation: operation, key: key, publicSPKI: publicSPKI)
        if let original = try load() {
            if let replacing, original == replacing, original.operation != operation, original.key != key,
               publicSPKI != nil {
                let updated = [kSecValueData as String: try JSONEncoder().encode(reference)]
                guard SecItemUpdate(query as CFDictionary, updated as CFDictionary) == errSecSuccess else {
                    throw DJConnectError.invalidResponse
                }
                return
            }
            guard original.operation == operation, original.key == key else { throw DJConnectError.invalidResponse }
            if original.publicSPKI == nil, publicSPKI != nil {
                let updated = [kSecValueData as String: try JSONEncoder().encode(reference)]
                guard SecItemUpdate(query as CFDictionary, updated as CFDictionary) == errSecSuccess else {
                    throw DJConnectError.invalidResponse
                }
            } else if let publicSPKI, original.publicSPKI != publicSPKI {
                throw DJConnectError.invalidResponse
            }
            return
        }
        var attributes = query
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecValueData as String] = try JSONEncoder().encode(reference)
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecSuccess { return }
        guard status == errSecDuplicateItem,
              let original = try load(), original.operation == operation, original.key == key,
              original.publicSPKI == publicSPKI else {
            throw DJConnectError.invalidResponse
        }
    }
}
#endif

public extension DJConnectClient {
    /// The ordinary pairing keeps its original custody. A separate verified
    /// Activity transport lifetime can select only an isolated mobile journal.
    @MainActor func enrollNeutralPairedTransport(
        expectedInstallation: String,
        alertTransportEpoch: String? = nil,
        installationProof: @escaping @MainActor @Sendable (DJConnectPushEnvironment) async throws -> String,
        reportPhase: @MainActor (String) -> Void = { _ in },
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        #if (os(iOS) && !targetEnvironment(simulator)) || os(macOS)
        #if os(macOS)
        guard #available(macOS 27.0, *), let route = DJConnectMacCanaryConnection.hostRoute()
        else { throw DJConnectError.invalidResponse }
        #endif
        guard !DJConnectLocalization.isQualificationProcess,
              let environment = Self.neutralPhysicalHostEnvironment(identity.clientType),
              let token = try tokenStore.loadToken(), !token.isEmpty, isCurrent(),
              DJConnectHybridTransport.trustedOrigin(baseURL),
              DirectRichRequest.matches(expectedInstallation, "[A-Za-z0-9_-]{1,128}")
        else { throw DJConnectError.invalidResponse }
        let current: @MainActor @Sendable () -> Bool = {
            isCurrent() && Self.neutralPhysicalHostEnvironment(self.identity.clientType) == environment &&
                (try? self.tokenStore.loadToken()) == token
        }
        let clientType = identity.clientType.rawValue
        let profile: NeutralPairedTransportAttestationProfile? = identity.clientType == .macos ? .macProjectRelease : nil
        guard NeutralPairedTransportAttestationProfile.permits(profile, clientType: clientType,
                                                              apnsEnvironment: environment) else {
            throw DJConnectError.invalidResponse
        }
        let scopeDigest = try neutralPairedKeyScope(installation: expectedInstallation, environment: environment,
            token: token, profile: profile, alertTransportEpoch: alertTransportEpoch)
        reportPhase("key custody")
        let journal = try NeutralPairedTransportJournal(name: scopeDigest)
        let lock = try journal.lock()
        defer { close(lock) }
        let custody = NeutralPairedTransportEstablishedKey(scope: scopeDigest)
        let established = try custody.load()
        #if os(macOS)
        let canary: DJConnectMacCanaryConnection?
        switch route {
        case .projectRelease:
            // Same paired challenge and App Attest flow. Only Relay can bind
            // the Apple evidence to both ordinary roles in the signed catalog.
            canary = nil
        case .protectedCanary:
            // A marked binary is broker-only, including on loss or rejection.
            if try journal.isOccupied() {
                guard established != nil else { throw DJConnectMacCanaryWire.Failure.closed }
                return
            }
            guard established == nil,
                  let broker = try DJConnectMacCanaryConnection(installation: expectedInstallation)
            else { throw DJConnectMacCanaryWire.Failure.closed }
            canary = broker
        }
        defer { canary?.close() }
        try await canary?.preReady()
        guard current(), DJConnectMacCanaryConnection.hostRoute() == route else { throw CancellationError() }
        #endif
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel() }

        func readChallenge(_ data: Data, started: ContinuousClock.Instant,
                           metadataOnly: Bool = false) throws -> NeutralPairedTransportChallenge {
            try .init(reply: data, installation: expectedInstallation, clientType: clientType,
                      environment: environment, profile: profile, started: started, metadataOnly: metadataOnly)
        }

        func exchange(_ action: String, payload: Data, requestsRestoreReceipt: Bool = false,
                      requestsExpiredEvidenceStatus: Bool = false) async throws -> DJConnectBoundedHTTPTransport.Response {
            try Task.checkCancellation()
            guard current(), var origin = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
                  ["", "/"].contains(origin.percentEncodedPath) else { throw CancellationError() }
            origin.percentEncodedPath = NeutralPairedTransportChallenge.path + action
            guard let url = origin.url else { throw DJConnectError.invalidResponse }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            request.httpMethod = "POST"
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(identity.deviceID, forHTTPHeaderField: "X-DJConnect-Device-ID")
            request.setValue(clientType, forHTTPHeaderField: "X-DJConnect-Client-Type")
            try bindActivityTransportEpoch(to: &request, action: action, alertTransportEpoch: alertTransportEpoch)
            if action == "status" {
                request.setValue(requestsExpiredEvidenceStatus ? "3" : "2", forHTTPHeaderField: "X-DJConnect-Paired-Transport-Status")
            }
            if requestsRestoreReceipt, action == "restore-evidence", clientType == "ios" {
                request.setValue("1", forHTTPHeaderField: "X-DJConnect-Paired-Transport-Restore-Receipt")
            }
            reportPhase(action)
            let reply = try await DJConnectBoundedHTTPTransport.send(
                request, using: transport, maximumBytes: 4_096, beforeDispatch: {
                    guard current() else { throw CancellationError() }
                }, validateResponse: { response in
                    guard response.mimeType?.lowercased() == "application/json",
                          response.value(forHTTPHeaderField: "Cache-Control") == "no-store" else {
                        throw DJConnectError.invalidResponse
                    }
                    if response.statusCode == 428 && action == "bootstrap" { return "proof-required" }
                    guard response.statusCode == 200 else {
                        throw DJConnectError.server(statusCode: response.statusCode, message: nil)
                    }
                    return "application/json"
                },
            )
            guard current() else { throw CancellationError() }
            return reply
        }

        func bootstrap(_ proof: String? = nil) async throws -> NeutralPairedTransportBootstrapReply {
            var fields: [String: DirectRichWireJSON] = ["version": .integer(1)]
            if let proof {
                guard DirectRichRequest.matches(proof, "djcboot_[A-Za-z0-9_-]{43}") else {
                    throw DJConnectError.invalidResponse
                }
                fields["bootstrap_proof"] = .string(proof)
            }
            let response = try await exchange("bootstrap", payload: DirectRichWireJSON.object(fields).canonicalData())
            return try .init(body: response.data, isProofRequiredStatus: response.mime == "proof-required")
        }

        func submit(_ challenge: NeutralPairedTransportChallenge, key: String, proof: Data,
                    to journal: NeutralPairedTransportJournal,
                    replacing: NeutralPairedTransportEstablishedKey.Reference? = nil) async throws {
            guard challenge.isCurrent, current() else { throw CancellationError() }
            let receipt = try await exchange("register", payload: challenge.registration(key: key, proof: proof))
            reportPhase("registration receipt")
            try challenge.validateReceipt(receipt.data)
            guard current() else { throw CancellationError() }
            try custody.retain(operation: challenge.operationID, key: key, attestation: proof, replacing: replacing)
            try journal.retainReceipt(receipt.data)
        }

        func requestChallenge(recovering expiredOperation: String?) async throws -> NeutralPairedTransportChallenge {
            let payload = try NeutralPairedTransportAttestationProfile.selector(apnsEnvironment: environment,
                profile: profile, expiredPredecessorID: expiredOperation).canonicalData()
            let started = ContinuousClock.now
            let reply = try await exchange("challenge", payload: payload)
            return try readChallenge(reply.data, started: started)
        }

        var selected = journal
        var predecessor: NeutralPairedTransportChallenge?
        var expiredEvidencePredecessor: String?
        var replacing: NeutralPairedTransportEstablishedKey.Reference?
        if try journal.isOccupied() {
            let selection = try journal.current()
            selected = selection.journal
            let original = try selected.original()
            let statusSent = ContinuousClock.now
            let prior = try readChallenge(original, started: statusSent, metadataOnly: true)
            let recoveredFrom = try selected.expiredEvidencePredecessor()
            if let established, clientType == "ios", established.operation == recoveredFrom {
                replacing = established
            }
            guard selection.successor == nil || selection.successor == prior.operationID,
                  established == nil || established?.operation == prior.operationID || replacing != nil else {
                throw DJConnectError.invalidResponse
            }
            let selector = NeutralPairedTransportAttestationProfile.selector(apnsEnvironment: environment,
                profile: profile, operationID: prior.operationID)
            let reply = try await exchange("status", payload: selector.canonicalData(),
                                           requestsExpiredEvidenceStatus: clientType == "ios" && established != nil)
            let status = try NeutralPairedTransportStatus(body: reply.data, profile: profile)
            let pending = try selected.pending()
            let saved = try selected.savedReceipt()
            #if os(macOS)
            if status.state == .registered {
                guard case .projectRelease = route, let saved, let pending,
                      established == nil || established?.key == pending.key, current()
                else { throw DJConnectError.invalidResponse }
                let refreshed = try status.refreshedMacProjectReceipt(saved, original: prior)
                try custody.retain(operation: prior.operationID, key: pending.key, attestation: pending.proof)
                if refreshed != saved { try selected.retainRefreshedReceipt(refreshed) }
                return
            }
            guard status.state == .pending || status.state == .expired || status.state == .expiredUnregistered,
                  saved == nil, established == nil else { throw DJConnectError.invalidResponse }
            #endif
            if status.state == .expiredAppleEvidence {
                guard status.permitsExpiredEvidenceRecovery(clientType: clientType),
                      let established, established.operation == prior.operationID,
                      let saved, let pending, pending.key == established.key
                else { throw DJConnectError.invalidResponse }
                try prior.validateReceipt(saved, forCustodyOnly: true)
                predecessor = prior
                expiredEvidencePredecessor = prior.operationID
                replacing = established
            } else if status.needsLostReceiptRecovery(clientType: clientType, hasSavedReceipt: saved != nil) {
                // The original was accepted remotely. Recover its receipt using
                // the staged key and proof, without submitting registration again.
                guard let pending else { throw DJConnectError.invalidResponse }
                let payload = try prior.receiptRecoveryRegistration(key: pending.key, proof: pending.proof,
                    established: replacing == nil ? established.map { ($0.operation, $0.key) } : nil)
                let reply = try await exchange("restore-evidence", payload: payload, requestsRestoreReceipt: true)
                reportPhase("restore registration receipt")
                let receipt = try prior.recoveredReceipt(reply.data)
                guard current() else { throw CancellationError() }
                try custody.retain(operation: prior.operationID, key: pending.key, attestation: pending.proof,
                                   replacing: replacing)
                try selected.retainReceipt(receipt)
                try selected.retainRenewalEvidenceConfirmation()
                return
            }
            if predecessor == nil {
                if status.state == .stale, saved == nil || pending == nil {
                    throw DJConnectError.invalidResponse
                }
                if let saved, let pending, status.state == .registered || status.state == .stale {
                    try prior.validateReceipt(saved, forCustodyOnly: true)
                    let payload = try prior.registration(key: pending.key, proof: pending.proof)
                    guard current() else { throw CancellationError() }
                    try custody.retain(operation: prior.operationID, key: pending.key, attestation: pending.proof)
                    if clientType == "ios" {
                        var observedExpiry = status.state == .registered ? status.expiry : nil
                        let restoredReply = try await status.restoreEvidenceReply(
                            hasRetainedEvidence: selected.hasRetainedRenewalEvidence(),
                            exchange: { try await exchange("restore-evidence", payload: payload) })
                        if let reply = restoredReply {
                            guard let restored = try DirectRichWireJSON.parse(reply.data, maximumBytes: 512).object,
                                  Set(restored.keys) == ["version", "state", "expires_at_ms"],
                                  restored["version"] == .integer(1), restored["state"] == .string("retained"),
                                  let expiry = restored["expires_at_ms"]?.integer, current()
                            else { throw DJConnectError.invalidResponse }
                            observedExpiry = expiry
                            try selected.retainRenewalEvidenceConfirmation()
                        }
                        guard current() else { throw CancellationError() }
                        if let observedExpiry {
                            let refreshed = try prior.refreshedReceipt(saved, expiresAt: observedExpiry)
                            if refreshed != saved {
                                try selected.retainRefreshedReceipt(refreshed)
                            }
                        }
                    }
                }
                guard established == nil || replacing != nil, saved == nil else { return }
                if let pending, status.state == .pending || status.state == .registered {
                    let fresh: NeutralPairedTransportChallenge
                    if let recoveredFrom, replacing != nil {
                        fresh = try await requestChallenge(recovering: recoveredFrom)
                        guard fresh.reply == original else { throw DJConnectError.invalidResponse }
                    } else {
                        fresh = try readChallenge(original, started: statusSent)
                    }
                    try await submit(fresh, key: pending.key, proof: pending.proof, to: selected, replacing: replacing)
                    return
                }
                guard status.permitsNewChallenge(predecessorExpiry: prior.expiresAt, submitted: pending != nil,
                                                 hasReceipt: saved != nil, hasEstablishedKey: established != nil && replacing == nil),
                      current() else { return }
                predecessor = prior
                expiredEvidencePredecessor = recoveredFrom
            }
        } else {
            guard established == nil else { return }
            var installation = try await bootstrap()
            if installation == .proofRequired {
                guard let signedEnvironment = DJConnectPushEnvironment(rawValue: environment), current() else {
                    throw CancellationError()
                }
                reportPhase("installation proof")
                let proof = try await installationProof(signedEnvironment)
                guard current() else { throw CancellationError() }
                installation = try await bootstrap(proof)
            }
            guard installation == .ready, current() else { throw CancellationError() }
        }
        try await NeutralPairedTransportOperation.run(challenge: {
            let challenge = try await requestChallenge(recovering: expiredEvidencePredecessor)
            if let predecessor, !challenge.isSuccessor(of: predecessor) {
                throw DJConnectError.invalidResponse
            }
            #if os(macOS)
            // Pre-ready is separate; pin the actual server original before
            // the SDK is allowed to create/attest the first key.
            try await canary?.admit(challenge)
            guard current(), challenge.isCurrent else { throw CancellationError() }
            #endif
            return challenge
        }, claim: { challenge in
            if predecessor != nil {
                selected = try journal.claimSuccessor(challenge, expiredEvidencePredecessor: expiredEvidencePredecessor)
            } else {
                try selected.claim(original: challenge.reply)
            }
        }, generate: {
            reportPhase("generate key")
            return try await DCAppAttestService.shared.generateKey()
        }, attest: { key, hash in
            reportPhase("attest key")
            return try await DCAppAttestService.shared.attestKey(key, clientDataHash: hash)
        }, register: { challenge, key, proof in
            _ = try challenge.registration(key: key, proof: proof)
            #if os(macOS)
            // Only the attested key's public identifier and original transcript
            // go to the peer. Keep raw Apple proof solely on App→Core register.
            guard current(), challenge.isCurrent else { throw CancellationError() }
            try await canary?.seal(key: key, original: challenge)
            guard current(), challenge.isCurrent else { throw CancellationError() }
            #endif
            // The original proof is retained only inside the protected host
            // journal for exact status recovery and future public-key readback.
            try selected.stage(.init(original: challenge.reply, key: key, proof: proof))
            try await submit(challenge, key: key, proof: proof, to: selected, replacing: replacing)
        }, isCurrent: current)
        #else
        throw DJConnectError.invalidResponse
        #endif
    }

    @MainActor var supportsNeutralPairedTransport: Bool {
        #if (os(iOS) && !targetEnvironment(simulator)) || os(macOS)
        Self.neutralPhysicalHostEnvironment(identity.clientType) != nil
        #else
        false
        #endif
    }

    #if (os(iOS) && !targetEnvironment(simulator)) || os(macOS)
    @MainActor private static func neutralPhysicalHostEnvironment(_ clientType: DJConnectClientType) -> String? {
        #if os(macOS)
        guard clientType == .macos, DJConnectMacCanaryConnection.hostRoute() != nil else { return nil }
        // Signed App entitlement, not an App Attest AAGUID claim.
        return DJConnectPushEnvironment(signedAppleEnvironment: "development")?.rawValue
        #else
        guard UIApplication.shared.applicationState == .active,
              UIApplication.shared.isProtectedDataAvailable else { return nil }
        return pairedIOSHostEnvironment(clientType)
        #endif
    }
    #endif

    #if os(iOS) && !targetEnvironment(simulator)
    @MainActor private static func pairedIOSHostEnvironment(_ clientType: DJConnectClientType) -> String? {
        guard clientType == .ios, Bundle.main.bundleIdentifier == "dev.djconnect.ios",
              [UIUserInterfaceIdiom.phone, .pad].contains(UIDevice.current.userInterfaceIdiom),
              DCAppAttestService.shared.isSupported else { return nil }
        return DJConnectPushEnvironment(signedAppleEnvironment: DJConnectPushEnvironment.internalSigningEnvironment)?.rawValue
    }
    #endif
}

/// Exact native placement evidence. The shipping caller must keep both its
/// live owner and the actual ActivityKit object current through the operation.
public struct DJConnectOrdinaryLiveActivityTarget: Sendable {
    let observation: DJConnectActivityPushToken
    let presentationGeneration: String
    let attributesUTF8: Data

    public init(observation: DJConnectActivityPushToken, presentationGeneration: String, attributesUTF8: Data) {
        self.observation = observation
        self.presentationGeneration = presentationGeneration
        self.attributesUTF8 = attributesUTF8
    }
}

public enum DJConnectOrdinaryLiveActivityUpdateScope: String, Sendable {
    case neutralExistingActivity = "neutral_existing_activity_v1"
    case privateExistingActivityPlayback = "private_existing_activity_playback_v1"

    public static var privatePlaybackDeclaredByHost: Bool {
        Bundle.main.object(forInfoDictionaryKey:"DJConnectOrdinaryActivityPlaybackUpdateScope") as? String ==
            Self.privateExistingActivityPlayback.rawValue
    }

    public static var declaredByHost: Bool {
        Bundle.main.object(forInfoDictionaryKey: "DJConnectOrdinaryActivityKitUpdateScope") as? String ==
            Self.neutralExistingActivity.rawValue
    }
}

public struct DJConnectOrdinaryLiveActivityRegistration: Sendable {
    public let operationID: String
    public let expiresAtMilliseconds: Int64
    public let updateScope: DJConnectOrdinaryLiveActivityUpdateScope?

    public func isCurrent(updateScope expected: DJConnectOrdinaryLiveActivityUpdateScope?,
                          nowMilliseconds: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Bool {
        updateScope == expected && nowMilliseconds < expiresAtMilliseconds
    }

    init(operationID: String, expiresAtMilliseconds: Int64, updateScope: DJConnectOrdinaryLiveActivityUpdateScope? = nil) {
        self.operationID = operationID
        self.expiresAtMilliseconds = expiresAtMilliseconds
        self.updateScope = updateScope
    }
}

/// The app compares every locally known native and consent coordinate before
/// the platform SDK can sign the API's exact, domain-separated transcript.
struct OrdinaryLiveActivityTargetProof: Sendable {
    static let path = "/api/djconnect/v1/push/native/live-activity/target/"
    private static let apiConfirmPath = "/v1/push/live-activity/ordinary/target/confirm"
    private static let role = "live_activity_update"
    private static let hashPattern = "[a-f0-9]{64}"
    private static let idPattern = "[A-Za-z0-9_-]{1,128}"
    private static let uuidPattern = "[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}"

    let challengeID: String
    let clientDataHash: Data
    private let expectedReceipt: DirectRichWireJSON
    private let monotonicDeadline: ContinuousClock.Instant
    private let wallDeadline: Int64
    var isCurrent: Bool {
        ContinuousClock.now < monotonicDeadline && Self.wallMilliseconds < wallDeadline
    }

    struct Expected {
        let sessionID: String
        let purposeID: String
        let authorizationSHA256: String
        let purposeExpiresAt: Int64
        let consentRevision: Int64
        let consentGeneration: String
        let transportOperation: String
        let platform: String
        let environment: String
        let target: DJConnectOrdinaryLiveActivityTarget
        let previousOperation: String?
        var updateScope: DJConnectOrdinaryLiveActivityUpdateScope? = nil

        fileprivate var comparedOriginal: [String: DirectRichWireJSON] {
            var fields: [String: DirectRichWireJSON] = [
             "version": .integer(1), "token_role": .string(OrdinaryLiveActivityTargetProof.role),
             "transport_operation_id": .string(transportOperation), "platform": .string(platform),
             "apns_environment": .string(environment), "consent_generation": .string(consentGeneration),
             "original_authorize_request_sha256": .string(authorizationSHA256),
             "activity_id": .string(target.observation.activityID), "presentation_id": .string(target.observation.presentationID),
             "presentation_generation": .string(target.presentationGeneration),
             "attributes_utf8_sha256": .string(OrdinaryLiveActivityTargetProof.hash(target.attributesUTF8)),
             "native_token_sha256": .string(OrdinaryLiveActivityTargetProof.hash(target.observation.token)),
             "expected_registration_operation_id": previousOperation.map(DirectRichWireJSON.string) ?? .null]
            if let updateScope { fields["update_scope"] = .string(updateScope.rawValue) }
            return fields
        }

        func challengeRequest(now: Int64 = OrdinaryLiveActivityTargetProof.wallMilliseconds) throws -> Data {
            let observation = target.observation
            let activityID = observation.activityID
            let attributeValues = try DirectRichWireJSON.parse(target.attributesUTF8, maximumBytes: 1024)
            guard (16...2048).contains(observation.token.count),
                  (1...200).contains(activityID.unicodeScalars.count),
                  activityID.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value != 127 }),
                  [sessionID, purposeID, transportOperation, observation.presentationID, target.presentationGeneration]
                    .allSatisfy({ DirectRichRequest.matches($0, OrdinaryLiveActivityTargetProof.idPattern) }),
                  DirectRichRequest.matches(authorizationSHA256, OrdinaryLiveActivityTargetProof.hashPattern),
                  DirectRichRequest.matches(consentGeneration, OrdinaryLiveActivityTargetProof.uuidPattern),
                  previousOperation.map({ DirectRichRequest.matches($0, OrdinaryLiveActivityTargetProof.uuidPattern) }) ?? true,
                  ["ios", "ipados"].contains(platform), ["sandbox", "production"].contains(environment),
                  consentRevision > 0, purposeExpiresAt > now,
                  attributeValues == .object(["presentationID": .string(observation.presentationID)])
            else { throw DJConnectError.invalidResponse }
            var fields: [String: DirectRichWireJSON] = [
                "contract_version": .integer(1), "session_id": .string(sessionID), "purpose_id": .string(purposeID),
                "original_authorize_request_sha256": .string(authorizationSHA256), "consent_revision": .integer(consentRevision),
                "transport_operation_id": .string(transportOperation), "activity_id": .string(activityID),
                "presentation_id": .string(observation.presentationID), "presentation_generation": .string(target.presentationGeneration),
                "apns_environment": .string(environment), "platform": .string(platform),
                "attributes_utf8_b64u": .string(OrdinaryLiveActivityTargetProof.base64URL(target.attributesUTF8)),
                "native_token_sha256": .string(OrdinaryLiveActivityTargetProof.hash(observation.token)),
                "expected_registration_operation_id": previousOperation.map(DirectRichWireJSON.string) ?? .null,
            ]
            if let updateScope { fields["update_scope"] = .string(updateScope.rawValue) }
            return try DirectRichWireJSON.object(fields).canonicalData()
        }
    }

    static func validateTerminalReadiness(_ response: Data, installation: String, session: String,
        consentRevision: Int64, platform: String, environment: String) throws {
        guard try DirectRichWireJSON.parse(response, maximumBytes: 512) == .object([
            "contract_version": .integer(1), "ready": .bool(true), "installation_id": .string(installation),
            "session_id": .string(session), "consent_revision": .integer(consentRevision),
            "platform": .string(platform), "apns_environment": .string(environment),
            "token_role": .string(Self.role), "terminal_end_only": .bool(true),
        ]) else { throw DJConnectError.invalidResponse }
    }

    init(reply: Data, expected: Expected, started: ContinuousClock.Instant,
         now: Int64 = Self.wallMilliseconds) throws {
        let local = expected.comparedOriginal
        let hashes = ["role_core_key_thumbprint", "owner_binding_sha256", "device_binding_sha256",
                      "source_binding_sha256", "session_binding_sha256"]
        let originalFields = Set(local.keys).union(hashes).union(
            ["operation_id", "issued_at_ms", "expires_at_ms", "original_activity_expires_at_ms"])
        guard let envelope = try DirectRichWireJSON.parse(reply, maximumBytes: 4096).object,
              envelope.keys.count == 3, envelope["contract_version"] == .integer(1),
              let original = envelope["original"]?.object, Set(original.keys) == originalFields,
              local.allSatisfy({ original[$0.key] == $0.value }),
              hashes.allSatisfy({ Self.matches(original[$0]?.string, Self.hashPattern) }),
              let operation = original["operation_id"]?.string, Self.matches(operation, Self.uuidPattern),
              operation != expected.previousOperation,
              let issued = original["issued_at_ms"]?.integer, let expires = original["expires_at_ms"]?.integer,
              let activityEnd = original["original_activity_expires_at_ms"]?.integer,
              issued >= 0, issued <= now + 1000, now < expires, expires > issued, expires - issued <= 15_000,
              expires <= activityEnd, activityEnd <= expected.purposeExpiresAt, activityEnd - issued <= 28_800_000,
              let challenge = envelope["challenge"]?.object,
              Set(challenge.keys) == ["version", "challenge_id", "nonce_b64url", "first_role", "original_sha256", "deadline_ms"],
              challenge["version"] == .integer(1), let id = challenge["challenge_id"]?.string,
              Self.matches(id, Self.uuidPattern),
              [.bool(true), .bool(false)].contains(challenge["first_role"] ?? .null),
              let nonce = challenge["nonce_b64url"]?.string, Self.validNonce(nonce),
              challenge["original_sha256"] == .string(try DirectRichWireJSON.object(original).digest()),
              let end = challenge["deadline_ms"]?.integer, now < end, end <= min(now + 5000, expires)
        else { throw DJConnectError.invalidResponse }
        let bytes = try DirectRichWireJSON.array([
            .string("DJC-ORDINARY-ACTIVITY-TARGET-V1"), .string("POST"), .string(Self.apiConfirmPath),
            .object(challenge), .object(original),
        ]).canonicalData()
        clientDataHash = Data(SHA256.hash(data: bytes))
        challengeID = id
        monotonicDeadline = min(started.advanced(by: .seconds(15)), ContinuousClock.now.advanced(by: .milliseconds(end - now)))
        wallDeadline = end
        var receipt: [String: DirectRichWireJSON] = [
            "version": .integer(1), "state": .string("registered"), "token_role": .string(Self.role),
            "activity_id": .string(expected.target.observation.activityID),
            "presentation_id": .string(expected.target.observation.presentationID),
            "presentation_generation": .string(expected.target.presentationGeneration),
            "registration_operation_id": .string(operation), "consent_generation": .string(expected.consentGeneration),
            "apns_environment": .string(expected.environment), "expires_at_ms": .integer(activityEnd),
        ]
        if let scope = expected.updateScope { receipt["update_scope"] = .string(scope.rawValue) }
        expectedReceipt = .object(receipt)
    }

    func registration(from response: Data) throws -> DJConnectOrdinaryLiveActivityRegistration {
        let received = try DirectRichWireJSON.parse(response, maximumBytes: 2048)
        guard received == expectedReceipt, let fields = received.object,
              let id = fields["registration_operation_id"]?.string,
              let expires = fields["expires_at_ms"]?.integer else { throw DJConnectError.invalidResponse }
        return .init(operationID: id, expiresAtMilliseconds: expires,
            updateScope: fields["update_scope"]?.string.flatMap(DJConnectOrdinaryLiveActivityUpdateScope.init(rawValue:)))
    }

    static var wallMilliseconds: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    static func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
    private static func hash(_ bytes: Data) -> String { hex(Data(SHA256.hash(data: bytes))) }
    private static func matches(_ value: String?, _ expression: String) -> Bool {
        value.map { DirectRichRequest.matches($0, expression) } ?? false
    }
    private static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func validNonce(_ nonce: String) -> Bool {
        guard matches(nonce, "[A-Za-z0-9_-]{43}"),
              let bytes = Data(base64Encoded: nonce.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + "=") else { return false }
        return bytes.count == 32 && base64URL(bytes) == nonce
    }
}

extension DJConnectClient {
    private func checkedActivityTransportEpoch() throws -> String? {
        guard let epoch = activityTransportEpoch else { return nil }
        guard identity.clientType == .ios, Self.isWidgetConsentEpoch(epoch) else {
            throw DJConnectError.invalidResponse
        }
        return epoch
    }

    private func checkedAlertTransportEpoch(_ epoch: String?) throws -> String? {
        guard let epoch else { return nil }
        guard activityTransportEpoch == nil, [.ios, .macos].contains(identity.clientType),
              Self.isWidgetConsentEpoch(epoch) else { throw DJConnectError.invalidResponse }
        return epoch
    }

    func bindActivityTransportEpoch(to request: inout URLRequest, action: String,
                                    alertTransportEpoch: String? = nil) throws {
        let alert = try checkedAlertTransportEpoch(alertTransportEpoch)
        guard let epoch = try checkedActivityTransportEpoch() ?? alert else { return }
        guard ["bootstrap", "challenge", "status", "register", "retire", "restore-evidence", "renew"].contains(action),
              request.url?.path == NeutralPairedTransportChallenge.path + action,
              request.value(forHTTPHeaderField: "X-DJConnect-Activity-Transport-Epoch") == nil,
              request.value(forHTTPHeaderField: OrdinaryAlertConsent.epochHeader) == nil else {
            throw DJConnectError.invalidResponse
        }
        request.setValue(epoch, forHTTPHeaderField: alert == nil
            ? "X-DJConnect-Activity-Transport-Epoch" : OrdinaryAlertConsent.epochHeader)
    }

    func neutralPairedKeyScope(installation: String, environment: String, token: String,
                               profile: NeutralPairedTransportAttestationProfile? = nil,
                               alertTransportEpoch: String? = nil) throws -> String {
        let alert = try checkedAlertTransportEpoch(alertTransportEpoch)
        var identityFields = [installation, identity.deviceID, identity.clientType.rawValue, environment, token]
        if let profile { identityFields.append(profile.rawValue) }
        #if os(macOS)
        // Keep the new project audience separate from all existing canary journals.
        if profile == .macProjectRelease, Bundle.main.infoDictionary?[DJConnectMacCanaryWire.marker] == nil {
            identityFields.append("ordinary-project-release")
        }
        #endif
        if let epoch = try checkedActivityTransportEpoch() ?? alert {
            guard identity.clientType == .ios ? profile == nil : profile == .macProjectRelease
            else { throw DJConnectError.invalidResponse }
            // One neutral original per physical generation. Keep the existing
            // mobile journal name, including when Activity is disabled.
            let name = identity.clientType == .ios ? "live-activity-transport-v2" : "mac-alert-transport-v2"
            identityFields.append(contentsOf: [name, epoch])
        }
        let scope = identityFields.map { "\($0.utf8.count):\($0)" }.joined()
        return OrdinaryLiveActivityTargetProof.hex(Data(SHA256.hash(data: Data(scope.utf8))))
    }
}

public struct DJConnectOrdinaryLiveActivityTerminalReadiness: Sendable {
    fileprivate let installation: String
    fileprivate let session: String
    fileprivate let revision: Int64
    fileprivate let transportOperation: String
    fileprivate let environment: String
    fileprivate let expiresAt: ContinuousClock.Instant

    @MainActor static func readWithAvailabilityRetry(
        isCurrent: () -> Bool,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        exchange: () async throws -> Data
    ) async throws -> Data {
        // Every attempt is a fresh read. Registration and confirmation are single-use.
        for delay: Duration in [.milliseconds(400), .seconds(1), .seconds(2)] {
            guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
            do {
                return try await exchange()
            } catch DJConnectError.server(statusCode: 503, message: _) {
                try await sleep(delay)
            }
        }
        guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
        return try await exchange()
    }
}

public struct DJConnectLiveActivityRecovery: Sendable {
    let fields: [String: DirectRichWireJSON]

    public init(target: DJConnectOrdinaryLiveActivityTarget,
                readiness: DJConnectOrdinaryLiveActivityTerminalReadiness, consentGeneration: UUID) throws {
        guard ContinuousClock.now < readiness.expiresAt else { throw CancellationError() }
        fields = ["activity_id": .string(target.observation.activityID),
                  "presentation_id": .string(target.observation.presentationID),
                  "presentation_generation": .string(target.presentationGeneration),
                  "transport_operation_id": .string(readiness.transportOperation),
                  "apns_environment": .string(readiness.environment),
                  "consent_revision": .integer(readiness.revision),
                  "consent_generation": .string(consentGeneration.uuidString.lowercased())]
    }
}

extension DJConnectClient {
    @MainActor public func readOrdinaryLiveActivityTerminalReadiness(installation: String, session: String,
        consentRevision: Int64, isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws
        -> DJConnectOrdinaryLiveActivityTerminalReadiness {
        #if os(iOS) && !targetEnvironment(simulator)
        guard !DJConnectLocalization.isQualificationProcess, DJConnectHybridTransport.trustedOrigin(baseURL),
              DirectRichRequest.matches(installation, "[A-Za-z0-9_-]{1,128}"),
              DirectRichRequest.matches(session, "[A-Za-z0-9_-]{1,128}"), consentRevision > 0,
              let environment = Self.neutralPhysicalHostEnvironment(identity.clientType),
              let token = try tokenStore.loadToken(), !token.isEmpty, isCurrent() else {
            throw DJConnectError.invalidResponse
        }
        let platform = UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        let keyStore = NeutralPairedTransportEstablishedKey(
            scope: try neutralPairedKeyScope(installation: installation, environment: environment, token: token))
        guard let pairedKey = try keyStore.load(), pairedKey.publicSPKI != nil else { throw DJConnectError.invalidResponse }
        let current: @MainActor @Sendable () -> Bool = {
            isCurrent() && Self.neutralPhysicalHostEnvironment(self.identity.clientType) == environment &&
                (try? self.tokenStore.loadToken()) == token
        }
        let transport = Self.ordinaryActivitySession()
        defer { transport.invalidateAndCancel() }
        let expiry = ContinuousClock.now.advanced(by: .seconds(30))
        let query = [URLQueryItem(name: "session_id", value: session),
            URLQueryItem(name: "consent_revision", value: String(consentRevision)),
            URLQueryItem(name: "platform", value: platform), URLQueryItem(name: "apns_environment", value: environment),
            URLQueryItem(name: "transport_operation_id", value: pairedKey.operation)]
        let response = try await DJConnectOrdinaryLiveActivityTerminalReadiness.readWithAvailabilityRetry(
            isCurrent: { current() && ContinuousClock.now < expiry }
        ) {
            try await ordinaryActivityExchange("readiness", body: nil, token: token, transport: transport,
                query: query, current: current)
        }
        guard current(), ContinuousClock.now < expiry else { throw CancellationError() }
        try OrdinaryLiveActivityTargetProof.validateTerminalReadiness(response, installation: installation,
            session: session, consentRevision: consentRevision, platform: platform, environment: environment)
        return .init(installation: installation, session: session, revision: consentRevision,
            transportOperation: pairedKey.operation, environment: environment, expiresAt: expiry)
        #else
        throw DJConnectError.invalidResponse
        #endif
    }

    @MainActor func registerOrdinaryLiveActivity(target: DJConnectOrdinaryLiveActivityTarget, installation: String,
        session: String, purpose: String, authorizationSHA256: String, purposeExpiresAt: Int64,
        readiness: DJConnectOrdinaryLiveActivityTerminalReadiness, consentRevision: Int64, consentGeneration: String,
        previousOperation: String?, updateScope: DJConnectOrdinaryLiveActivityUpdateScope? = nil,
        claimBeforeSigning: @escaping @MainActor @Sendable () throws -> Void,
        isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectOrdinaryLiveActivityRegistration {
        #if os(iOS) && !targetEnvironment(simulator)
        guard !DJConnectLocalization.isQualificationProcess, DJConnectHybridTransport.trustedOrigin(baseURL),
              DirectRichRequest.matches(installation, "[A-Za-z0-9_-]{1,128}"),
              let environment = Self.neutralPhysicalHostEnvironment(identity.clientType),
              let token = try tokenStore.loadToken(), !token.isEmpty, isCurrent(),
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              DirectRichRequest.matches(build, "[1-9][0-9]{0,15}") else { throw DJConnectError.invalidResponse }
        let platform = UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        let keyStore = NeutralPairedTransportEstablishedKey(
            scope: try neutralPairedKeyScope(installation: installation, environment: environment, token: token))
        guard let pairedKey = try keyStore.load(), let publicSPKI = pairedKey.publicSPKI,
              readiness.installation == installation, readiness.session == session, readiness.revision == consentRevision,
              readiness.transportOperation == pairedKey.operation, readiness.environment == environment,
              updateScope == nil || DJConnectOrdinaryLiveActivityUpdateScope.declaredByHost,
              ContinuousClock.now < readiness.expiresAt else { throw DJConnectError.invalidResponse }
        let transport = Self.ordinaryActivitySession()
        defer { transport.invalidateAndCancel() }
        let expected = OrdinaryLiveActivityTargetProof.Expected(sessionID: session, purposeID: purpose,
            authorizationSHA256: authorizationSHA256, purposeExpiresAt: purposeExpiresAt,
            consentRevision: consentRevision, consentGeneration: consentGeneration,
            transportOperation: pairedKey.operation, platform: platform, environment: environment,
            target: target, previousOperation: previousOperation, updateScope: updateScope)
        let current: @MainActor @Sendable () -> Bool = {
            guard isCurrent(), ContinuousClock.now < readiness.expiresAt,
                  Self.neutralPhysicalHostEnvironment(self.identity.clientType) == environment,
                  (try? self.tokenStore.loadToken()) == token, ActivityAuthorizationInfo().areActivitiesEnabled else {
                return false
            }
            let candidates = Activity<DJConnectSessionLiveActivityAttributes>.activities.filter {
                $0.id == target.observation.activityID
            }
            guard candidates.count == 1, let activity = candidates.first,
                  activity.activityState == .active || activity.activityState == .stale,
                  activity.attributes.presentationID == target.observation.presentationID,
                  (try? JSONEncoder().encode(activity.attributes)) == target.attributesUTF8,
                  activity.pushToken == target.observation.token else { return false }
            return true
        }
        let requestBody = try expected.challengeRequest()
        let started = ContinuousClock.now
        let reply = try await ordinaryActivityExchange("challenge", body: requestBody, token: token,
            transport: transport, current: current)
        let challenge = try OrdinaryLiveActivityTargetProof(reply: reply, expected: expected, started: started)
        return try await RendezvousAppKeyOperations.shared.perform(keyIdentifier: pairedKey.key) {
            try await self.confirmOrdinaryLiveActivity(challenge, target: target, transport: transport,
                token: token, key: pairedKey.key, publicSPKI: publicSPKI, build: build,
                claimBeforeSigning: claimBeforeSigning, current: current)
        }
        #else
        throw DJConnectError.invalidResponse
        #endif
    }

    @MainActor private func alertExchange(_ path: String, body: Data?, origin: URL, token: String,
        epoch: String?, pairedCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 35
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var target = URLComponents(url: origin, resolvingAgainstBaseURL: false)
        target?.percentEncodedPath = path
        guard let url = target?.url else { throw DJConnectError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 35)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(self.identity.deviceID, forHTTPHeaderField: "X-DJConnect-Device-ID")
        request.setValue(self.identity.clientType.rawValue, forHTTPHeaderField: "X-DJConnect-Client-Type")
        try OrdinaryAlertConsent.bind(&request, epoch: epoch)
        let reply = try await DJConnectBoundedHTTPTransport.send(
            request, using: session, maximumBytes: 4096,
            beforeDispatch: { guard pairedCurrent() else { throw CancellationError() } },
            validateResponse: { response in
                guard [200, 409].contains(response.statusCode), response.mimeType?.lowercased() == "application/json",
                      response.value(forHTTPHeaderField: "Cache-Control") == "no-store"
                else { throw DJConnectError.invalidResponse }
                return "application/json"
            })
        guard pairedCurrent() else { throw CancellationError() }
        if reply.statusCode == 409 {
            let fields = try DirectRichWireJSON.parse(reply.data, maximumBytes: 4096).object
            if let fields, Set(fields.keys) == ["error", "operation_id"],
               fields["error"] == .string("ordinary_alert_not_dispatched"),
               let operation = fields["operation_id"]?.string {
                throw OrdinaryAlertConsent.Failure.notDispatched(operation)
            }
            throw DJConnectError.invalidResponse
        }
        return reply.data
    }

    /// The caller has verified this TLS origin against the paired installation.
    /// Discovery identifies a transport generation only. It never authorizes an alert.
    @MainActor public func discoverAlertTransportEpoch(
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> String? {
        guard activityTransportEpoch == nil, supportsNeutralPairedTransport,
              !DJConnectLocalization.isQualificationProcess, let origin = Self.neutralPairedHTTPSOrigin(baseURL),
              let token = try tokenStore.loadToken(), !token.isEmpty, isCurrent()
        else { throw DJConnectError.invalidResponse }
        let data = try await alertExchange(OrdinaryAlertConsent.path, body: nil, origin: origin, token: token,
            epoch: nil, pairedCurrent: {
                !Task.isCancelled && isCurrent() && (try? self.tokenStore.loadToken()) == token
            })
        return try OrdinaryAlertConsent.discovery(data)
    }

    /// Reconcile visible app-alert choices on the original verified Apple pairing.
    @MainActor public func reconcileOrdinaryAlertConsent(askDJ: Bool, moments: Bool, nativeToken: Data?,
        registrationID: String?, installation: String,
        isCurrent: @escaping @MainActor @Sendable () -> Bool,
        recoveredChoices: (String?, Set<DJConnectPushChannel>) throws -> Set<DJConnectPushChannel> = { _, _ in [] },
        reportPartialFailure: (DJConnectPushChannel, any Error) -> Void = { _, _ in }) async throws -> DJConnectOrdinaryAlertConfirmation {
        guard activityTransportEpoch == nil else { throw DJConnectError.invalidResponse }
        #if (os(iOS) && !targetEnvironment(simulator)) || os(macOS)
        guard !DJConnectLocalization.isQualificationProcess, let origin = Self.neutralPairedHTTPSOrigin(baseURL),
              let environment = Self.neutralPhysicalHostEnvironment(identity.clientType),
              identity.clientType != .macos || environment == "sandbox",
              let token = try tokenStore.loadToken(), !token.isEmpty, isCurrent()
        else { throw DJConnectError.invalidResponse }
        try await validateNeutralTransportOrigin(expectedInstallationID: installation, isCurrent: isCurrent)
        let epoch = try await discoverAlertTransportEpoch(isCurrent: isCurrent)
        guard isCurrent(), try tokenStore.loadToken() == token else { throw CancellationError() }
        // A prior receipt can still be awaiting withdrawal. Recheck the
        // current choice for every recovered ON before selecting a key.
        let wanted = Set<OrdinaryAlertConsent.Channel>([askDJ ? .askDJ : nil, moments ? .moments : nil].compactMap { $0 })
        let requested = Set(wanted.map(\.pushChannel))
        let admitted = try recoveredChoices(epoch, requested)
        guard isCurrent(), epoch == nil || admitted == requested else { throw CancellationError() }
        let profile: NeutralPairedTransportAttestationProfile? = identity.clientType == .macos ? .macProjectRelease : nil
        let neutralScope = try neutralPairedKeyScope(installation: installation, environment: environment,
                                               token: token, profile: profile, alertTransportEpoch: epoch)
        let established = NeutralPairedTransportEstablishedKey(scope: neutralScope)
        guard let key = try established.load(), key.publicSPKI != nil else { throw DJConnectError.invalidResponse }
        let (journal, _) = try NeutralPairedTransportJournal(name: neutralScope).current()
        guard let receipt = try journal.savedReceipt() else { throw DJConnectError.invalidResponse }
        let pairedOriginal = try journal.original()
        let original = try NeutralPairedTransportChallenge(reply: pairedOriginal, installation: installation,
            clientType: identity.clientType.rawValue, environment: environment, profile: profile, started: .now, metadataOnly: true)
        let pairing = try original.hostWakePairing(from: receipt)
        guard pairing.operation == key.operation,
              let fields = try DirectRichWireJSON.parse(pairedOriginal, maximumBytes: 4096).object?["original"]?.object,
              let owner = fields["owner_binding"]?.string else { throw DJConnectError.invalidResponse }
        let scope = try DirectRichWireJSON.array([
            .string("DJC-ORDINARY-ALERT-CUSTODY-V1"), .string(neutralScope),
            .string(pairing.credential), .string(pairing.generation), .string(owner), .string(environment),
        ]).digest()
        let pairedCurrent: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && isCurrent() && Int64(Date().timeIntervalSince1970 * 1000) < pairing.expiresAt
                && Self.neutralPhysicalHostEnvironment(self.identity.clientType) == environment
                && (try? self.tokenStore.loadToken()) == token && (try? established.load()) == key
        }
        let channels = try await OrdinaryAlertConsent.reconcile(wanted: wanted, nativeToken: nativeToken, registrationID: registrationID,
            scope: scope, transport: pairing.operation, pairingGeneration: pairing.generation, environment: environment,
            storage: .keychain(scope: scope), isCurrent: pairedCurrent, reportPartialFailure: reportPartialFailure) { path, body in
                try await alertExchange(path, body: body, origin: origin, token: token, epoch: epoch, pairedCurrent: pairedCurrent)
            }
        guard pairedCurrent() else { throw CancellationError() }
        return .init(channels: channels, expiresAtMilliseconds: pairing.expiresAt)
        #else
        throw DJConnectError.invalidResponse
        #endif
    }

    /// The caller retains the original active Live Activity purpose and its
    /// explicit opt-in. The result is a short-lived first-role receipt only.
    @MainActor func verifyOrdinaryHostWakeRole(installation: String, purpose: DirectRichReadCustody.OriginalPurposeContext,
        consentRevision: Int64, consentGeneration: UUID, isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws
        -> OrdinaryHostWakeWire.VerifiedRole {
        #if os(iOS) && !targetEnvironment(simulator)
        guard !DJConnectLocalization.isQualificationProcess, DJConnectHybridTransport.trustedOrigin(baseURL),
              purpose.pairedOrigin == baseURL, purpose.pairedIdentity == identity,
              let environment = Self.neutralPhysicalHostEnvironment(identity.clientType),
              let token = try tokenStore.loadToken(), !token.isEmpty, purpose.isActive, isCurrent(),
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
            throw DJConnectError.invalidResponse
        }
        let scope = try neutralPairedKeyScope(installation: installation, environment: environment, token: token)
        let material = try ordinaryHostWakePairingMaterial(scope: scope, installation: installation, environment: environment)
        let (keyStore, pairedKey, publicSPKI, binding) = material
        let expected = OrdinaryHostWakeWire.Expected(pairing: binding, selectedOrigin: baseURL,
            session: purpose.sessionID, purpose: purpose.purposeID,
            authorizationDigest: purpose.originalAuthorizationSHA256, purposeExpiresAt: purpose.expiresMS,
            consentRevision: consentRevision, consentGeneration: consentGeneration.uuidString.lowercased(),
            platform: UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios", environment: environment, build: build)
        let body = try expected.request()
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && purpose.isActive && isCurrent() && ActivityAuthorizationInfo().areActivitiesEnabled &&
                OrdinaryHostWakeWire.wallNow < binding.expiresAt &&
                Self.neutralPhysicalHostEnvironment(self.identity.clientType) == environment &&
                (try? self.tokenStore.loadToken()) == token && (try? keyStore.load()) == pairedKey
        }
        let claimScope = try DirectRichWireJSON.array([.string(scope), .string(binding.operation)]).digest()
        let keyClaim = OrdinaryHostWakeNativeKeyClaim(scope: claimScope)
        let transport = Self.ordinaryActivitySession()
        defer { transport.invalidateAndCancel() }
        return try await RendezvousAppKeyOperations.shared.performHostWakeProof(keyIdentifier: pairedKey.key) { @MainActor in
            guard current() else { throw CancellationError() }
            // Only a missing item admits the existing first-key path. Locked,
            // malformed and uncertain claims never fall back to attestation.
            let reference = try keyClaim.load()
            guard reference?.key != pairedKey.key else { throw DJConnectError.invalidResponse }
            func exchange(_ phase: OrdinaryHostWakeWire.Phase, _ body: Data,
                          whileLive: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
                try await self.ordinaryActivityExchange(phase.rawValue, body: body, token: token, transport: transport,
                    path: OrdinaryHostWakeWire.path, current: whileLive)
            }
            let start = ContinuousClock.now
            let reply = try await exchange(.witnessChallenge, body, whileLive: current)
            let witness = try OrdinaryHostWakeWire.Witness(reply, expected: expected, started: start, resume: reference)
            let witnessLive: @MainActor @Sendable () -> Bool = { current() && witness.deadline.isCurrent }
            guard witnessLive() else { throw CancellationError() }
            let proof = try await DCAppAttestService.shared.generateAssertion(pairedKey.key, clientDataHash: witness.clientDataHash)
            let confirmed = try await exchange(.witnessConfirm, witness.confirm(key: pairedKey.key, publicSPKI: publicSPKI, assertion: proof),
                whileLive: witnessLive)
            let offer = try OrdinaryHostWakeWire.Offer(confirmed, witness: witness)
            let offerLive: @MainActor @Sendable () -> Bool = { current() && offer.deadline.isCurrent }
            let nativeKey: String
            let nativeInstallation: String
            if let reference {
                guard offerLive(), try keyClaim.load() == reference else { throw CancellationError() }
                nativeKey = reference.key
                nativeInstallation = reference.installation
            } else {
                nativeKey = try await RendezvousAppKeyOperations.shared.performHostWakeFirstKey { @MainActor in
                    guard offerLive(), try keyClaim.load() == nil else { throw CancellationError() }
                    return try await DCAppAttestService.shared.generateKey()
                }
                nativeInstallation = UUID().uuidString.lowercased()
            }
            guard offerLive(), OrdinaryHostWakeWire.validKey(nativeKey), nativeKey != pairedKey.key else {
                throw CancellationError()
            }
            let roleReply = try await exchange(.roleChallenge,
                offer.request(nativeKey: nativeKey, neutralKey: pairedKey.key, hostInstallation: nativeInstallation), whileLive: offerLive)
            let role = try OrdinaryHostWakeWire.Role(roleReply, offer: offer, nativeKey: nativeKey, hostInstallation: nativeInstallation)
            let roleLive: @MainActor @Sendable () -> Bool = { current() && role.deadline.isCurrent }
            guard roleLive() else { throw CancellationError() }
            if let reference {
                // Both distinct keys cover the same new purpose, consent and
                // paired origin. Keep each assertion serialized to submission.
                return try await RendezvousAppKeyOperations.shared.performHostWakeProof(keyIdentifier: nativeKey) { @MainActor in
                    let stillCurrent: @MainActor @Sendable () -> Bool = {
                        roleLive() && (try? keyClaim.load()) == reference
                    }
                    guard stillCurrent() else { throw CancellationError() }
                    let native = try await DCAppAttestService.shared.generateAssertion(nativeKey, clientDataHash: role.clientDataHash)
                    guard stillCurrent() else { throw CancellationError() }
                    let assertion = try await DCAppAttestService.shared.generateAssertion(pairedKey.key, clientDataHash: role.clientDataHash)
                    guard stillCurrent() else { throw CancellationError() }
                    let payload = try role.resume(key: pairedKey.key, publicSPKI: publicSPKI,
                        assertion: assertion, nativeAssertion: native)
                    let completed = try await self.ordinaryActivityExchange(OrdinaryHostWakeWire.Phase.roleComplete.rawValue,
                        body: payload, token: token, transport: transport, path: OrdinaryHostWakeWire.path, current: stillCurrent)
                    guard stillCurrent() else { throw CancellationError() }
                    return try role.verify(completed)
                }
            }
            try keyClaim.consume(key: nativeKey, installation: nativeInstallation)
            guard roleLive() else { throw CancellationError() }
            let attestation = try await DCAppAttestService.shared.attestKey(nativeKey, clientDataHash: role.clientDataHash)
            guard roleLive() else { throw CancellationError() }
            let assertion = try await DCAppAttestService.shared.generateAssertion(pairedKey.key, clientDataHash: role.clientDataHash)
            let completed = try await exchange(.roleComplete,
                role.complete(key: pairedKey.key, publicSPKI: publicSPKI, assertion: assertion, attestation: attestation), whileLive: roleLive)
            return try role.verify(completed)
        }
        #else
        throw DJConnectError.invalidResponse
        #endif
    }

    /// Verify the paired origin for one current role. This receipt owns no target or send authority.
    @MainActor func verifyOrdinaryHostWakeOrigin(purpose: DirectRichReadCustody.OriginalPurposeContext,
        role: OrdinaryHostWakeWire.VerifiedRole, isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws
        -> OrdinaryHostWakeWire.VerifiedOrigin {
        #if os(iOS) && !targetEnvironment(simulator)
        guard let token = try tokenStore.loadToken(), !token.isEmpty else { throw DJConnectError.invalidResponse }
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && isCurrent() && (try? self.tokenStore.loadToken()) == token
        }
        let proof = try await prepareOrdinaryHostWakeOriginProof(purpose: purpose, role: role, isCurrent: current)
        let transport = Self.ordinaryActivitySession()
        defer { transport.invalidateAndCancel() }
        // Keep this key's counter ordered through the confirm, as in role enrollment.
        return try await RendezvousAppKeyOperations.shared.performHostWakeProof(keyIdentifier: proof.neutralKeyID) { @MainActor in
            try await proof.verify { phase, body, live in
                try await self.ordinaryActivityExchange(phase.rawValue, body: body, token: token, transport: transport,
                    path: OrdinaryHostWakeWire.path, current: live)
            }
        }
        #else
        throw DJConnectError.invalidResponse
        #endif
    }

    @MainActor func registerOrdinaryLiveActivityWake(purpose: DirectRichReadCustody.OriginalPurposeContext,
        role: OrdinaryHostWakeWire.VerifiedRole, origin: OrdinaryHostWakeWire.VerifiedOrigin, hostToken: Data,
        isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> OrdinaryHostWakeWire.RegisteredTarget {
        #if os(iOS) && !targetEnvironment(simulator)
        guard !DJConnectLocalization.isQualificationProcess, DJConnectHybridTransport.trustedOrigin(baseURL),
              purpose.pairedOrigin == baseURL, purpose.pairedIdentity == identity, purpose.purposeID == role.expected.purpose,
              purpose.sessionID == role.expected.session, purpose.originalAuthorizationSHA256 == role.expected.authorizationDigest,
              try OrdinaryHostWakeWire.OriginWitness.originDigest(baseURL) == origin.originSHA256,
              let bearer = try tokenStore.loadToken(), !bearer.isEmpty else { throw DJConnectError.invalidResponse }
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && purpose.isActive && isCurrent() && ActivityAuthorizationInfo().areActivitiesEnabled &&
                role.deadline.isCurrent && origin.deadline.isCurrent &&
                Self.neutralPhysicalHostEnvironment(self.identity.clientType) == role.expected.environment &&
                (try? self.tokenStore.loadToken()) == bearer
        }
        let transport = Self.ordinaryActivitySession()
        defer { transport.invalidateAndCancel() }
        return try await RendezvousAppKeyOperations.shared.performHostWakeProof(keyIdentifier: role.nativeKeyID) { @MainActor in
            guard current() else { throw CancellationError() }
            let reply = try await self.ordinaryActivityExchange(OrdinaryHostWakeWire.Phase.targetChallenge.rawValue,
                body: role.targetChallengeRequest(token: hostToken, retainSession: true), token: bearer, transport: transport,
                path: OrdinaryHostWakeWire.path, current: current)
            let target = try OrdinaryHostWakeWire.TargetProof(reply, role: role, origin: origin,
                generation: purpose.generation, token: hostToken, retainSession: true)
            let targetCurrent: @MainActor @Sendable () -> Bool = { current() && target.deadline.isCurrent }
            guard targetCurrent() else { throw CancellationError() }
            let proof = try await DCAppAttestService.shared.generateAssertion(role.nativeKeyID, clientDataHash: target.clientDataHash)
            guard targetCurrent() else { throw CancellationError() }
            let confirmed = try await self.ordinaryActivityExchange(OrdinaryHostWakeWire.Phase.targetConfirm.rawValue,
                body: target.confirm(token: hostToken, assertion: proof), token: bearer, transport: transport,
                path: OrdinaryHostWakeWire.path, current: targetCurrent)
            guard targetCurrent() else { throw CancellationError() }
            return try target.verify(confirmed, localWorkEnd: purpose.localWorkEnd)
        }
        #else
        throw DJConnectError.invalidResponse
        #endif
    }

    /// Retain the same paired TLS source before receiving a bilateral origin
    /// challenge. The initial role and neutral paired key remain independent.
    @MainActor private func prepareOrdinaryHostWakeOriginProof(purpose: DirectRichReadCustody.OriginalPurposeContext,
        role: OrdinaryHostWakeWire.VerifiedRole, isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws
        -> OrdinaryHostWakeOriginProof {
        #if os(iOS) && !targetEnvironment(simulator)
        let expected = role.expected
        guard !DJConnectLocalization.isQualificationProcess, let origin = Self.neutralPairedHTTPSOrigin(baseURL),
              Self.neutralPairedHTTPSOrigin(purpose.pairedOrigin) == origin,
              Self.neutralPairedHTTPSOrigin(expected.selectedOrigin) == origin,
              purpose.pairedIdentity == identity, purpose.isActive, isCurrent(), role.deadline.isCurrent,
              purpose.purposeID == expected.purpose, purpose.sessionID == expected.session,
              purpose.originalAuthorizationSHA256 == expected.authorizationDigest,
              let token = try tokenStore.loadToken(), !token.isEmpty,
              let environment = Self.neutralPhysicalHostEnvironment(identity.clientType), environment == expected.environment
        else { throw DJConnectError.invalidResponse }
        let installation = expected.pairing.installation
        let scope = try neutralPairedKeyScope(installation: installation, environment: environment, token: token)
        let (keyStore, pairedKey, publicSPKI, binding) = try ordinaryHostWakePairingMaterial(scope: scope,
            installation: installation, environment: environment)
        guard binding == expected.pairing else { throw DJConnectError.invalidResponse }
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && purpose.isActive && isCurrent() && role.deadline.isCurrent &&
                ActivityAuthorizationInfo().areActivitiesEnabled &&
                Self.neutralPhysicalHostEnvironment(self.identity.clientType) == environment &&
                (try? self.tokenStore.loadToken()) == token && (try? keyStore.load()) == pairedKey
        }
        try await validateNeutralTransportOrigin(expectedInstallationID: installation, isCurrent: current)
        guard current() else { throw CancellationError() }
        return .init(role: role, origin: origin, neutralKeyID: pairedKey.key, publicSPKI: publicSPKI, current: current) { hash in
            try await DCAppAttestService.shared.generateAssertion(pairedKey.key, clientDataHash: hash)
        }
        #else
        throw DJConnectError.invalidResponse
        #endif
    }

    @MainActor public func currentActivityCover(_ frame: DJConnectDirectActivityPlayback, activity: String,
        operation: String, isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectActivityPlaybackCover {
        #if os(iOS) && !targetEnvironment(simulator)
        // The authorized cover read can run on a registered background wake.
        guard isCurrent(), !DJConnectLocalization.isQualificationProcess, DJConnectHybridTransport.trustedOrigin(baseURL),
              let environment = Self.pairedIOSHostEnvironment(identity.clientType),
              let token = try tokenStore.loadToken(), !token.isEmpty else { throw CancellationError() }
        let current: @MainActor @Sendable () -> Bool = {
            isCurrent() && Self.pairedIOSHostEnvironment(self.identity.clientType) == environment &&
                (try? self.tokenStore.loadToken()) == token
        }
        let transport = Self.ordinaryActivitySession()
        defer { transport.invalidateAndCancel() }
        let request = DJConnectActivityPlaybackCover.request(frame, activity: activity, operation: operation)
        let reply = try await ordinaryActivityExchange("cover-v1", body: DirectRichWireJSON.object(request).canonicalData(),
            token: token, transport: transport, current: current)
        let cover = try await Task.detached {
            try DJConnectActivityPlaybackCover(reply: reply, frame: frame, activity: activity, operation: operation, now: Date())
        }.value
        guard current() else { throw CancellationError() }
        return cover
        #else
        throw CancellationError()
        #endif
    }

    #if os(iOS) && !targetEnvironment(simulator)
    @MainActor private func ordinaryHostWakePairingMaterial(scope: String, installation: String, environment: String) throws
        -> (NeutralPairedTransportEstablishedKey, NeutralPairedTransportEstablishedKey.Reference, Data, OrdinaryHostWakeWire.Pairing) {
        let keyStore = NeutralPairedTransportEstablishedKey(scope: scope)
        guard let pairedKey = try keyStore.load(), let publicSPKI = pairedKey.publicSPKI else {
            throw DJConnectError.invalidResponse
        }
        let (journal, _) = try NeutralPairedTransportJournal(name: scope).current()
        guard let receipt = try journal.savedReceipt() else { throw DJConnectError.invalidResponse }
        let original = try NeutralPairedTransportChallenge(reply: journal.original(), installation: installation,
            clientType: identity.clientType.rawValue, environment: environment, started: .now, metadataOnly: true)
        let binding = try original.hostWakePairing(from: receipt)
        guard binding.operation == pairedKey.operation else { throw DJConnectError.invalidResponse }
        return (keyStore, pairedKey, publicSPKI, binding)
    }

    @MainActor private func confirmOrdinaryLiveActivity(_ challenge: OrdinaryLiveActivityTargetProof,
        target: DJConnectOrdinaryLiveActivityTarget, transport: URLSession, token: String, key: String,
        publicSPKI: Data, build: String, claimBeforeSigning: @escaping @MainActor @Sendable () throws -> Void,
        current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> DJConnectOrdinaryLiveActivityRegistration {
        let live: @MainActor @Sendable () -> Bool = { current() && challenge.isCurrent }
        try Task.checkCancellation()
        guard live() else { throw CancellationError() }
        try claimBeforeSigning()
        let assertion = try await DCAppAttestService.shared.generateAssertion(key, clientDataHash: challenge.clientDataHash)
        try Task.checkCancellation()
        guard live(), (1...2048).contains(assertion.count) else { throw CancellationError() }
        let body = try DirectRichWireJSON.object([
            "contract_version": .integer(1), "challenge_id": .string(challenge.challengeID),
            "apple_proof": .object(["key_id_b64": .string(key), "public_key_spki_b64": .string(publicSPKI.base64EncodedString()),
                "assertion_b64": .string(assertion.base64EncodedString()), "bundle_version": .string(build)]),
            "apns_token": .string(OrdinaryLiveActivityTargetProof.hex(target.observation.token)),
        ]).canonicalData()
        let receipt = try await ordinaryActivityExchange("confirm", body: body, token: token, transport: transport, current: live)
        return try challenge.registration(from: receipt)
    }

    private static func ordinaryActivitySession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        return URLSession(configuration: config)
    }

    @MainActor private func ordinaryActivityExchange(_ action: String, body: Data?, token: String,
        transport: URLSession, query: [URLQueryItem] = [], path: String = OrdinaryLiveActivityTargetProof.path,
        current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        guard current(), var origin = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              ["", "/"].contains(origin.percentEncodedPath) else { throw CancellationError() }
        origin.percentEncodedPath = path + action
        if !query.isEmpty { origin.queryItems = query }
        guard let url = origin.url else { throw DJConnectError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = body == nil ? "GET" : "POST"
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(identity.deviceID, forHTTPHeaderField: "X-DJConnect-Device-ID")
        request.setValue(identity.clientType.rawValue, forHTTPHeaderField: "X-DJConnect-Client-Type")
        let response = try await DJConnectBoundedHTTPTransport.send(
            request, using: transport, maximumBytes: action == "cover-v1" ? 350_000 : 4096,
            networkErrors: action == "cover-v1" && path == OrdinaryLiveActivityTargetProof.path ? .includeHostFailures : .standard,
            beforeDispatch: { guard current() else { throw CancellationError() } },
            validateResponse: { response in
                guard response.statusCode == 200 else {
                    throw DJConnectError.server(statusCode: response.statusCode, message: nil)
                }
                guard response.mimeType?.lowercased() == "application/json",
                      response.value(forHTTPHeaderField: "Cache-Control") == "no-store" else {
                    throw DJConnectError.invalidResponse
                }
                return "application/json"
            })
        guard current() else { throw CancellationError() }
        return response.data
    }
    #endif
}

/// A single-use exchange from a live paired TLS purpose and role.
@MainActor final class OrdinaryHostWakeOriginProof {
    let neutralKeyID: String
    private let role: OrdinaryHostWakeWire.VerifiedRole
    private let origin: URL
    private let publicSPKI: Data
    private let current: @MainActor @Sendable () -> Bool
    private let sign: @MainActor @Sendable (Data) async throws -> Data
    private var consumed = false

    init(role: OrdinaryHostWakeWire.VerifiedRole, origin: URL, neutralKeyID: String, publicSPKI: Data,
         current: @escaping @MainActor @Sendable () -> Bool, sign: @escaping @MainActor @Sendable (Data) async throws -> Data) {
        self.role = role
        self.origin = origin
        self.neutralKeyID = neutralKeyID
        self.publicSPKI = publicSPKI
        self.current = current
        self.sign = sign
    }

    func verify(exchange: (OrdinaryHostWakeWire.Phase, Data, @escaping @MainActor @Sendable () -> Bool) async throws -> Data)
        async throws -> OrdinaryHostWakeWire.VerifiedOrigin {
        guard !consumed, current() else { throw CancellationError() }
        consumed = true
        // Completing a role consumes the paired counter. Bind a new assertion
        // to the same Session before asking Core to verify the HTTPS origin.
        let request = try role.originChallengeRequest()
        let renewal = try await exchange(.renewChallenge, request, current)
        guard current() else { throw CancellationError() }
        let fresh = try OrdinaryHostWakeWire.Successor(renewal, role: role)
        let renewing: @MainActor @Sendable () -> Bool = { self.current() && fresh.deadline.isCurrent }
        guard renewing() else { throw CancellationError() }
        let assertion = try await sign(fresh.clientDataHash)
        guard renewing() else { throw CancellationError() }
        let receipt = try await exchange(.renewConfirm,
            fresh.confirm(key: neutralKeyID, publicSPKI: publicSPKI, assertion: assertion), renewing)
        guard renewing() else { throw CancellationError() }
        let successor = try fresh.verify(receipt)
        let ready: @MainActor @Sendable () -> Bool = { self.current() && successor.deadline.isCurrent }
        guard ready() else { throw CancellationError() }
        let reply = try await exchange(.originChallenge, request, ready)
        guard current() else { throw CancellationError() }
        let witness = try OrdinaryHostWakeWire.OriginWitness(reply, role: role, selectedOrigin: origin)
        let live: @MainActor @Sendable () -> Bool = { ready() && witness.deadline.isCurrent }
        guard live() else { throw CancellationError() }
        let proof = try await sign(witness.clientDataHash)
        guard live() else { throw CancellationError() }
        let ack = try await exchange(.originConfirm, witness.confirm(key: neutralKeyID, publicSPKI: publicSPKI, assertion: proof), live)
        guard live() else { throw CancellationError() }
        let verified = try witness.verify(ack, successor: successor)
        guard live(), verified.deadline.isCurrent else { throw CancellationError() }
        return verified
    }
}

#if os(iOS) && !targetEnvironment(simulator)
/// Irreversible evidence that the SDK may have attested this separate role key.
/// Store references only. An uncertain callback or response never frees the claim.
private struct OrdinaryHostWakeNativeKeyClaim: Sendable {
    let scope: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.djconnect.ordinary-host-wake.native-attestation-v1",
         kSecAttrAccount as String: scope,
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: true]
    }

    func load() throws -> OrdinaryHostWakeWire.NativeReference? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let saved = item as? Data else { throw DJConnectError.invalidResponse }
        return try OrdinaryHostWakeWire.NativeReference(saved: saved)
    }

    func consume(key: String, installation: String) throws {
        var attributes = query
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = try DirectRichWireJSON.array([.string(installation), .string(key)]).canonicalData()
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw DJConnectError.invalidResponse }
    }
}
#endif

#if os(macOS)
/// The signed project marker is mandatory. A present canary marker, even a
/// malformed one, can never select ordinary project enrollment.
enum DJConnectMacPushHostRoute: Equatable {
    case projectRelease
    case protectedCanary(DJConnectMacCanaryWire.Pin)

    static func select(signedProfile: String?, marker: Any?) -> Self? {
        guard signedProfile == NeutralPairedTransportAttestationProfile.macProjectRelease.rawValue else { return nil }
        guard let marker else { return .projectRelease }
        guard let propertyList = marker as? [String: Any], JSONSerialization.isValidJSONObject(propertyList),
              let bytes = try? JSONSerialization.data(withJSONObject: propertyList, options: [.sortedKeys, .withoutEscapingSlashes]),
              let pin = try? DJConnectMacCanaryWire.decode(DJConnectMacCanaryWire.Pin.self, bytes), pin.valid else { return nil }
        return .protectedCanary(pin)
    }
}

/// An explicitly approved private host may gain admission from its signed
/// manifest and protected broker only. Standard builds have no instance of
/// this scope and never allocate a broker connection.
@objc(DJConnectMacCanaryXPC) private protocol DJConnectMacCanaryXPC {
    func exchange(_ request: Data, reply: @escaping @Sendable (Data?) -> Void)
}

@MainActor private final class DJConnectMacCanaryConnection {
    private typealias Wire = DJConnectMacCanaryWire
    private let pin: Wire.Pin
    private let installation: String
    private var scope: Wire.Scope?
    private let nonce: String
    private let connection: NSXPCConnection
    private var continuation: CheckedContinuation<Data, any Error>?
    private var inFlight: UUID?
    private var timeout: Task<Void, Never>?
    private var closed = false
    private enum State { case fresh, ready, original(String), accepted }
    private var state: State = .fresh

    private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func hostPin() -> DJConnectMacCanaryWire.Pin? {
        guard case let .protectedCanary(pin)? = hostRoute() else { return nil }
        return pin
    }

    static func hostRoute() -> DJConnectMacPushHostRoute? {
        #if arch(arm64)
        guard #available(macOS 27.0, *), Bundle.main.bundleIdentifier == "dev.djconnect.mac",
              NSApplication.shared.isActive, DCAppAttestService.shared.isSupported,
              let info = Bundle.main.infoDictionary,
              let signedProfile = info["DJConnectMacNativeAttestationProfile"] as? String,
              let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) as? [String],
              groups.contains(Wire.group),
              NeutralPairedTransportAttestationProfile.nativeMacSigningShape(
                bundleID: Bundle.main.bundleIdentifier,
                applicationID: SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) as? String,
                teamID: SecTaskCopyValueForEntitlement(task, "com.apple.developer.team-identifier" as CFString, nil) as? String,
                aps: SecTaskCopyValueForEntitlement(task, "com.apple.developer.aps-environment" as CFString, nil) as? String,
                optIn: SecTaskCopyValueForEntitlement(task, "com.apple.developer.devicecheck.app-attest-opt-in" as CFString, nil) as? [String],
                appAttestEnvironmentPresent: SecTaskCopyValueForEntitlement(task,
                    "com.apple.developer.devicecheck.appattest-environment" as CFString, nil) != nil,
                releaseProfile: signedProfile)
              else { return nil }
        var code: SecCode?, requirement: SecRequirement?
        let expected = #"anchor apple generic and identifier "dev.djconnect.mac" and certificate leaf[subject.OU] = "ZEML4LPXH4""#
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expected as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return DJConnectMacPushHostRoute.select(signedProfile: signedProfile, marker: info[Wire.marker])
        #else
        return nil
        #endif
    }

    init?(installation: String) throws {
        guard let pin = Self.hostPin(), pin.permits(installation: installation) else { return nil }
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw Wire.Failure.closed }
        self.pin = pin
        self.installation = installation
        nonce = Data(random).base64EncodedString()
        let expected = """
            anchor apple generic and identifier "\(Wire.brokerID)" and certificate leaf[subject.OU] = "ZEML4LPXH4" and certificate leaf = H"\(pin.brokerCertificateSHA1)" and cdhash H"\(pin.brokerCDHash)"
            """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(expected as CFString, [], &requirement) == errSecSuccess,
              requirement != nil else { throw Wire.Failure.closed }
        connection = NSXPCConnection(machServiceName: pin.serviceName)
        connection.setCodeSigningRequirement(expected)
        connection.remoteObjectInterface = NSXPCInterface(with: DJConnectMacCanaryXPC.self)
        let lost: @Sendable () -> Void = { [weak self] in Task { @MainActor in self?.close() } }
        connection.interruptionHandler = lost
        connection.invalidationHandler = lost
        connection.resume()
    }

    func close() {
        guard !closed else { return }
        closed = true
        timeout?.cancel()
        timeout = nil
        inFlight = nil
        let pending = continuation
        continuation = nil
        pending?.resume(throwing: Wire.Failure.lost)
        connection.invalidate()
    }

    private func settle(_ data: Data?, requestID: UUID) {
        guard inFlight == requestID, let continuation else { return }
        guard let data else { close(); return }
        inFlight = nil
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        continuation.resume(returning: data)
    }

    private func sendBytes(_ bytes: Data, until expiry: Int64) async throws -> Data {
        do {
            try Task.checkCancellation()
            guard !closed, inFlight == nil, Self.hostPin() == pin, expiry > Self.now else { throw Wire.Failure.closed }
            let id = UUID()
            let data: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { pending in
                    inFlight = id
                    continuation = pending
                    timeout = Task { [weak self] in
                        do { try await Task.sleep(for: .milliseconds(max(0, min(15_000, expiry - Self.now)))) }
                        catch { return }
                        self?.settle(nil, requestID: id)
                    }
                    guard let peer = connection.remoteObjectProxyWithErrorHandler({ [weak self] _ in
                        Task { @MainActor in self?.settle(nil, requestID: id) }
                    }) as? DJConnectMacCanaryXPC else {
                        settle(nil, requestID: id)
                        return
                    }
                    peer.exchange(bytes) { [weak self] reply in
                        Task { @MainActor in self?.settle(reply, requestID: id) }
                    }
                }
            } onCancel: { [weak self] in
                Task { @MainActor in self?.close() }
            }
            try Task.checkCancellation()
            guard !closed, Self.hostPin() == pin, expiry > Self.now else { throw Wire.Failure.closed }
            return data
        } catch { close(); throw error }
    }

    private func send(_ phase: Wire.Phase, expecting status: Wire.Status, until expiry: Int64,
                      original: Data? = nil, transcript: String? = nil, key: String? = nil) async throws {
        do {
            guard let scope, scope.permits(installation: installation, now: Self.now) else { throw Wire.Failure.closed }
            let request = Wire.Request(version: 1, phase: phase, approvalID: scope.approvalID,
                operationID: scope.operationID, probeNonce: nonce, originalB64: original?.base64EncodedString(),
                transcriptSHA256: transcript, keyID: key)
            guard request.valid else { throw Wire.Failure.invalid }
            let data = try await sendBytes(Wire.encode(request), until: expiry)
            let ack = try Wire.decode(Wire.Ack.self, data)
            guard ack.matches(request, status: status, now: Self.now, maxExpiry: expiry) else { throw Wire.Failure.closed }
        } catch { close(); throw error }
    }

    func preReady() async throws {
        do {
            guard case .fresh = state else { throw Wire.Failure.closed }
            let discovery = Wire.Discovery(version: 1, scope: Wire.scope,
                installationSHA256: pin.installationSHA256, probeNonce: nonce)
            let reply = try await sendBytes(Wire.encode(discovery), until: Self.now + 15_000)
            let offer = try Wire.decode(Wire.Offer.self, reply)
            guard offer.matches(discovery, pin: pin, installation: installation, now: Self.now) else { throw Wire.Failure.closed }
            scope = offer.readyScope // Accepted only from kernel-pinned protected broker, never local prefs.
            try await send(.preReady, expecting: .ready, until: offer.readyScope.expiresAtMS)
            state = .ready
        } catch { close(); throw error }
    }

    func admit(_ original: NeutralPairedTransportChallenge) async throws {
        guard case .ready = state, let scope, original.operationID == scope.operationID, original.isCurrent else {
            close(); throw Wire.Failure.closed
        }
        let canonical = try DirectRichWireJSON.parse(original.reply, maximumBytes: 4_096).canonicalData()
        let digest = original.clientDataHash.map { String(format: "%02x", $0) }.joined()
        try await send(.admitOriginal, expecting: .originalAdmitted, until: min(scope.expiresAtMS, original.expiresAt),
            original: canonical, transcript: digest)
        state = .original(digest)
    }

    func seal(key: String, original: NeutralPairedTransportChallenge) async throws {
        guard case .original(let digest) = state, let scope, original.operationID == scope.operationID,
              original.clientDataHash.map({ String(format: "%02x", $0) }).joined() == digest,
              original.isCurrent else { close(); throw Wire.Failure.closed }
        try await send(.sealKey, expecting: .witnessRecorded, until: min(scope.expiresAtMS, original.expiresAt),
            transcript: digest, key: key)
        state = .accepted
    }
}
#endif
