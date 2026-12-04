import CryptoKit
import Darwin
import Foundation
#if os(iOS) && !targetEnvironment(simulator)
import DeviceCheck
import UIKit
#elseif os(macOS)
import AppKit
import DeviceCheck
import Security
#endif

/// Closed wire for the neutral installation transport. None of its replies
/// grants a delivery role, a channel preference or a native surface lease.
struct NeutralPairedTransportChallenge {
    static let path = "/api/djconnect/v1/push/native/paired-transport/"
    static let audience = "djconnect-installation-paired-transport"

    let reply: Data
    let operationID: String
    let clientDataHash: Data
    private let receiptBinding: [String: DirectRichWireJSON]
    private let deadline: ContinuousClock.Instant
    private let expiresAt: Int64

    init(reply: Data, installation: String, clientType: String, environment: String,
         started: ContinuousClock.Instant, now: Int64 = Self.wallMilliseconds) throws {
        guard let envelope = try DirectRichWireJSON.parse(reply, maximumBytes: 4_096).object,
              Set(envelope.keys) == ["version", "challenge", "original"], envelope["version"] == .integer(1),
              let challenge = envelope["challenge"]?.object, let original = envelope["original"]?.object,
              Set(challenge.keys) == ["version", "audience", "operation_id", "ha_install_id",
                "install_credential_id", "challenge_id", "challenge_nonce", "expires_at_ms"],
              Set(original.keys) == ["version", "operation_id", "pairing_generation", "pair_binding",
                "owner_binding", "device_binding", "core_key_thumbprint", "client_type", "apns_environment"],
              challenge["version"] == .integer(1), original["version"] == .integer(1),
              challenge["audience"] == .string(Self.audience), challenge["ha_install_id"] == .string(installation),
              original["client_type"] == .string(clientType), original["apns_environment"] == .string(environment),
              ["ios", "macos"].contains(clientType), ["sandbox", "production"].contains(environment),
              let operation = original["operation_id"]?.string, Self.validID(operation),
              challenge["operation_id"] == .string(operation),
              ["ha_install_id", "install_credential_id", "challenge_id"].allSatisfy({ Self.validID(challenge[$0]?.string) }),
              Self.validID(original["pairing_generation"]?.string),
              ["pair_binding", "owner_binding", "device_binding", "core_key_thumbprint"].allSatisfy({
                Self.matches(original[$0]?.string, "[a-f0-9]{64}")
              }),
              let nonce = challenge["challenge_nonce"]?.string, Self.validNonce(nonce),
              let expiry = challenge["expires_at_ms"]?.integer, expiry > now, expiry <= now + 120_000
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
        deadline = min(started.advanced(by: .seconds(120)), ContinuousClock.now.advanced(by: .milliseconds(expiry - now)))
        receiptBinding = [
            "version": .integer(1), "state": .string("registered"), "audience": .string(Self.audience),
            "operation_id": .string(operation), "ha_install_id": .string(installation),
            "install_credential_id": challenge["install_credential_id"]!,
            "pairing_generation": original["pairing_generation"]!, "core_key_thumbprint": original["core_key_thumbprint"]!,
            "client_type": .string(clientType), "apns_environment": .string(environment),
            "transcript_sha256": .string(hash.map { String(format: "%02x", $0) }.joined()),
        ]
    }

    var isCurrent: Bool { ContinuousClock.now < deadline && Self.wallMilliseconds < expiresAt }

    func registration(key: String, proof: Data) throws -> Data {
        guard let bytes = Data(base64Encoded: key), bytes.count == 32, bytes.base64EncodedString() == key,
              (1...10_000).contains(proof.count) else { throw DJConnectError.invalidResponse }
        return try DirectRichWireJSON.object([
            "version": .integer(1), "operation_id": .string(operationID),
            "apple_proof": .object(["key_id_b64": .string(key), "proof_b64": .string(proof.base64EncodedString())]),
        ]).canonicalData()
    }

    func validateReceipt(_ bytes: Data, now: Int64 = Self.wallMilliseconds) throws {
        guard var reply = try DirectRichWireJSON.parse(bytes, maximumBytes: 4_096).object,
              let expiry = reply.removeValue(forKey: "evidence_expires_at_ms")?.integer,
              expiry > now, reply == receiptBinding else { throw DJConnectError.invalidResponse }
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
private struct NeutralPairedTransportJournal {
    private let root: URL
    private let name: String
    private var directory: URL { root.appendingPathComponent(name, isDirectory: true) }

    init(name: String) throws {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        var root = support.appendingPathComponent("DJConnectNeutralPairedTransport-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        self.root = root
        self.name = name
    }

    private func withRoot<Result>(_ work: (Int32) throws -> Result) throws -> Result {
        let folder = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard folder >= 0 else { throw DJConnectError.invalidResponse }
        defer { close(folder) }
        return try work(folder)
    }

    func isOccupied() throws -> Bool {
        try withRoot { root in
            var info = stat()
            if fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
            guard errno == ENOENT else { throw DJConnectError.invalidResponse }
            return false
        }
    }

    func claim(original: Data) throws {
        try withRoot { root in
            guard mkdirat(root, name, 0o700) == 0, fsync(root) == 0 else { throw DJConnectError.invalidResponse }
            let folder = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard folder >= 0 else { throw DJConnectError.invalidResponse }
            defer { close(folder) }
            let file = directory.appendingPathComponent("original.json")
            try original.write(to: file, options: [.atomic, .completeFileProtection])
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.synchronize()
            guard fsync(folder) == 0 else { throw DJConnectError.invalidResponse }
        }
    }

    struct Pending: Codable {
        let original: Data
        let key: String
        let proof: Data
    }

    func pending() throws -> Pending {
        let raw = try Data(contentsOf: directory.appendingPathComponent("registration.json"))
        guard raw.count <= 20_000 else { throw DJConnectError.invalidResponse }
        let pending = try JSONDecoder().decode(Pending.self, from: raw)
        let original = try Data(contentsOf: directory.appendingPathComponent("original.json"))
        guard pending.original == original else { throw DJConnectError.invalidResponse }
        return pending
    }

    func stage(_ value: Pending) throws {
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent("registration.json"),
                                             options: [.atomic, .completeFileProtection])
    }

    func retainReceipt(_ receipt: Data) throws {
        try receipt.write(to: directory.appendingPathComponent("registered.json"), options: [.atomic, .completeFileProtection])
    }

    func savedReceipt() throws -> Data? {
        let target = directory.appendingPathComponent("registered.json")
        do { return try Data(contentsOf: target) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
}
#endif

public extension DJConnectClient {
    /// An actual signed Apple host App Attest operation. An existing Widget,
    /// Live Activity or Moments choice has no input to this enrollment.
    @MainActor func enrollNeutralPairedTransport(
        expectedInstallation: String,
        installationProof: @escaping @MainActor @Sendable (DJConnectPushEnvironment) async throws -> String,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        #if (os(iOS) && !targetEnvironment(simulator)) || os(macOS)
        #if os(macOS)
        guard #available(macOS 27.0, *) else { throw DJConnectError.invalidResponse }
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
        let identityFields = [expectedInstallation, identity.deviceID, identity.clientType.rawValue, environment, token]
        let scope = identityFields.map { "\($0.utf8.count):\($0)" }.joined()
        let journal = try NeutralPairedTransportJournal(
            name: SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined(),
        )
        let clientType = identity.clientType.rawValue
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel() }

        func readChallenge(_ data: Data, started: ContinuousClock.Instant) throws -> NeutralPairedTransportChallenge {
            try .init(reply: data, installation: expectedInstallation, clientType: clientType,
                      environment: environment, started: started)
        }

        func exchange(_ action: String, payload: Data) async throws -> DJConnectBoundedHTTPTransport.Response {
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

        func submit(_ challenge: NeutralPairedTransportChallenge, key: String, proof: Data) async throws {
            guard challenge.isCurrent, current() else { throw CancellationError() }
            let receipt = try await exchange("register", payload: challenge.registration(key: key, proof: proof))
            try challenge.validateReceipt(receipt.data)
            guard current() else { throw CancellationError() }
            try journal.retainReceipt(receipt.data)
        }

        let started = ContinuousClock.now
        if try journal.isOccupied() {
            if try journal.savedReceipt() != nil {
                // Stored ACK bytes are private evidence DATA. This return only
                // suppresses another first-key attempt, and grants no effect.
                return
            }
            // Only the exact original submission can recover a lost reply.
            // A partial/unknown SDK record remains occupied and never retries.
            let pending = try journal.pending()
            let challenge = try readChallenge(pending.original, started: started)
            try await submit(challenge, key: pending.key, proof: pending.proof)
            return
        }

        let initial = try await bootstrap()
        var installation = initial
        if initial == .proofRequired {
            guard let signedEnvironment = DJConnectPushEnvironment(rawValue: environment), current() else {
                throw CancellationError()
            }
            let proof = try await installationProof(signedEnvironment)
            guard current() else { throw CancellationError() }
            installation = try await bootstrap(proof)
        }
        guard installation == .ready, current() else { throw CancellationError() }
        let challengeSent = ContinuousClock.now
        try await NeutralPairedTransportOperation.run(challenge: {
            let payload = try DirectRichWireJSON.object(["version": .integer(1),
                                                         "apns_environment": .string(environment)]).canonicalData()
            let response = try await exchange("challenge", payload: payload)
            return try readChallenge(response.data, started: challengeSent)
        }, claim: { challenge in
            try journal.claim(original: challenge.reply)
        }, generate: {
            try await DCAppAttestService.shared.generateKey()
        }, attest: { key, hash in
            try await DCAppAttestService.shared.attestKey(key, clientDataHash: hash)
        }, register: { challenge, key, proof in
            _ = try challenge.registration(key: key, proof: proof)
            // The original proof is retained only inside the protected host
            // journal for exact status recovery and future public-key readback.
            try journal.stage(.init(original: challenge.reply, key: key, proof: proof))
            try await submit(challenge, key: key, proof: proof)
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
        let signed: String?
        #if os(macOS)
        guard #available(macOS 27.0, *), clientType == .macos, Bundle.main.bundleIdentifier == "dev.djconnect.mac",
              NSApplication.shared.isActive, DCAppAttestService.shared.isSupported,
              let task = SecTaskCreateFromSelf(nil),
              let attestation = SecTaskCopyValueForEntitlement(task,
                "com.apple.developer.devicecheck.appattest-environment" as CFString, nil) as? String,
              let notification = SecTaskCopyValueForEntitlement(task,
                "com.apple.developer.aps-environment" as CFString, nil) as? String,
              attestation == notification else { return nil }
        signed = notification
        #else
        guard clientType == .ios, Bundle.main.bundleIdentifier == "dev.djconnect.ios",
              UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
              [UIUserInterfaceIdiom.phone, .pad].contains(UIDevice.current.userInterfaceIdiom),
              DCAppAttestService.shared.isSupported else { return nil }
        signed = DJConnectPushEnvironment.internalSigningEnvironment
        #endif
        switch signed {
        case "development": return "sandbox"
        case "production": return "production"
        default: return nil
        }
    }
    #endif
}
