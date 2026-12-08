import CryptoKit
import Darwin
import Foundation
import Security

// UNMOUNTED, non-shipping prototype. No installed XPC/launchd target,
// App Attest invocation, provider operation or network dispatch exists here.
enum MacPreReadyXPC {
    static let group = "group.dev.djconnect"
    static let serviceName = group + ".mac-push-witness-v1"
    static let brokerID = "dev.djconnect.mac.runtime-broker" // reserved for a future approved signed broker
    static let purpose = "djconnect-native-macos-pre-ready"
    static let maxBytes = 1_536
    static let maxInterval: UInt64 = 120_000

    enum Failure: Error, Equatable { case invalidContext, invalidFrame, invalidStaticIdentity, closed, unavailable }

    /// The namespace only limits where this could be mounted; neither the
    /// name nor group is proof that the connecting process is the broker.
    static func usesExpectedNamespace(_ name: String, signedGroup: String) -> Bool {
        signedGroup == group && name == serviceName
    }

    struct Time: Sendable {
        let unixMS: Int64
        let monotonicMS: UInt64

        static var current: Self {
            .init(unixMS: Int64(Date().timeIntervalSince1970 * 1000),
                  monotonicMS: DispatchTime.now().uptimeNanoseconds / 1_000_000)
        }
    }

    enum Kind: String, Sendable {
        case request = "pre_ready_probe"
        case response = "pre_ready_no_activation"
    }

    /// Immutable data from the exact already-authenticated server original.
    /// No peer-supplied path, PID, identity, release digest, or key appears.
    struct Context: Sendable {
        private let credential: String
        private let operation: String
        private let epoch: String
        private let transcript: String
        private let serverNonce: String
        private let probeNonce: String
        private let expiresAt: Int64
        private let captured: Time

        init(original: MacRuntimeWitness.Challenge, probeNonce: Data, captured: Time, expiresAt: Int64) throws {
            guard probeNonce.count == 32, original.receivedAt <= captured.unixMS,
                  captured.unixMS < expiresAt, expiresAt <= original.challengeExpiresAt,
                  expiresAt - captured.unixMS <= MacPreReadyXPC.maxInterval else { throw Failure.invalidContext }
            credential = original.credentialID
            operation = original.operationID
            epoch = original.pairingEpoch
            transcript = original.transcriptSHA256
            serverNonce = original.serverNonce
            self.probeNonce = probeNonce.base64EncodedString()
            self.expiresAt = expiresAt
            self.captured = captured
        }

        func remainingMS(at now: Time) -> UInt64? {
            guard now.unixMS >= captured.unixMS, now.unixMS < expiresAt,
                  now.monotonicMS >= captured.monotonicMS else { return nil }
            let elapsed = now.monotonicMS - captured.monotonicMS
            let lifetime = UInt64(expiresAt - captured.unixMS)
            guard elapsed < lifetime else { return nil }
            return min(lifetime - elapsed, UInt64(expiresAt - now.unixMS))
        }

        func isCurrent(at now: Time) -> Bool { remainingMS(at: now) != nil }

        func frame(_ kind: Kind) throws -> Data {
            let frame = try MacRuntimeWitness.canonical([
                "version": 1, "purpose": MacPreReadyXPC.purpose, "kind": kind.rawValue,
                "credential_id": credential, "operation_id": operation, "pairing_epoch": epoch,
                "transcript_sha256": transcript, "server_nonce": serverNonce, "probe_nonce_b64": probeNonce,
                "expires_at_ms": expiresAt,
            ])
            guard frame.count <= MacPreReadyXPC.maxBytes else { throw Failure.invalidContext }
            return frame
        }

        /// Comparing to the byte-exact expected canonical frame rejects
        /// unknown fields, duplicates, types, key/proof data, and foreign roles
        /// without allocating a general-purpose decoder for peer input.
        func accepts(_ raw: Data, kind: Kind) -> Bool {
            raw.count <= MacPreReadyXPC.maxBytes && (try? frame(kind)) == raw
        }
    }

    enum Result: Equatable, Sendable {
        case preReadyWithoutActivation
        case closed
    }

    /// Retires the whole original on loss, denial or stale context. One
    /// lock-protected state machine serves exactly one role and one exchange.
    final class OneShot: @unchecked Sendable {
        enum Role: Sendable { case broker, app }
        private enum State { case fresh, waiting, terminal }
        private let role: Role
        private let context: Context
        private let lock = NSLock()
        private var state: State = .fresh

        init(_ role: Role, context: Context) {
            self.role = role
            self.context = context
        }

        func beginBroker(at now: Time, pairingCurrent: Bool) throws -> Data {
            try lock.withLock {
                guard role == .broker, state == .fresh else { throw Failure.closed }
                guard pairingCurrent, context.isCurrent(at: now) else { state = .terminal; throw Failure.closed }
                // Claim before returning a request to the transport.
                state = .waiting
                do { return try context.frame(.request) }
                catch { state = .terminal; throw error }
            }
        }

        func acceptApp(_ input: Data, at now: Time, pairingCurrent: Bool) -> Data? {
            lock.withLock {
                guard role == .app, state == .fresh else { return nil }
                state = .terminal
                guard pairingCurrent, context.isCurrent(at: now),
                      context.accepts(input, kind: .request) else { return nil }
                return try? context.frame(.response)
            }
        }

        func completeBroker(_ input: Data?, at now: Time, pairingCurrent: Bool) -> Result? {
            lock.withLock {
                guard role == .broker, state == .waiting else { return nil }
                state = .terminal
                guard pairingCurrent, context.isCurrent(at: now), let input,
                      context.accepts(input, kind: .response) else { return .closed }
                return .preReadyWithoutActivation
            }
        }

        func retire() -> Result? {
            lock.withLock {
                let report = role == .broker && state == .waiting
                state = .terminal
                return report ? .closed : nil
            }
        }
    }

    /// Independently prepared from private approved artifacts, never sent by
    /// the peer. Keep the byte and static-signing checks separate from the
    /// XPC code requirement, which will enforce the running peer when mounted.
    struct StaticArtifactPin {
        fileprivate let peer: MacRuntimeWitness.PeerIdentity

        private init(_ peer: MacRuntimeWitness.PeerIdentity) { self.peer = peer }

        static func crossCheck(
            protectedBundle: URL, installedBundle: URL, identifier: String,
            signingLeafSHA1: String, executableSHA256: String
        ) throws -> StaticArtifactPin {
            #if arch(arm64)
            guard protectedBundle.resolvingSymlinksInPath().standardizedFileURL !=
                    installedBundle.resolvingSymlinksInPath().standardizedFileURL
                else { throw Failure.invalidStaticIdentity }
            let staged = try measure(bundle: protectedBundle, identifier: identifier, leafSHA1: signingLeafSHA1,
                                     executableSHA256: executableSHA256)
            let installed = try measure(bundle: installedBundle, identifier: identifier, leafSHA1: signingLeafSHA1,
                                         executableSHA256: executableSHA256)
            guard staged == installed else { throw Failure.invalidStaticIdentity }
            return .init(try MacRuntimeWitness.PeerIdentity(identifier: identifier, certificateSHA1: signingLeafSHA1,
                codeDirectoryHash: staged, architecture: .arm64))
            #else
            throw Failure.invalidStaticIdentity
            #endif
        }

        private static func measure(bundle: URL, identifier: String, leafSHA1: String,
                                    executableSHA256: String) throws -> String {
            // Validate identifier/leaf grammar with the same requirement builder
            // before interpolating literals. The dummy hash is NOT an expected
            // code directory value and is never passed into Security.
            _ = try MacRuntimeWitness.PeerIdentity(identifier: identifier, certificateSHA1: leafSHA1,
                codeDirectoryHash: String(repeating: "0", count: 40), architecture: .arm64)
            guard canonicalHex(executableSHA256, length: 64), bundle.isFileURL,
                  bundle.pathExtension == "app", bundle.absoluteURL.standardizedFileURL == bundle
                    .resolvingSymlinksInPath().standardizedFileURL else { throw Failure.invalidStaticIdentity }
            var code: SecStaticCode?
            let architecture = [kSecCodeAttributeArchitecture as String: "arm64"] as CFDictionary
            guard SecStaticCodeCreateWithPathAndAttributes(bundle as CFURL, [], architecture, &code) == errSecSuccess,
                  let code else { throw Failure.invalidStaticIdentity }
            let requirement = """
                anchor apple generic and identifier "\(identifier)" and certificate leaf[subject.OU] = "\(MacRuntimeWitness.team)" and certificate leaf = H"\(leafSHA1)"
                """
            var compiled: SecRequirement?
            guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess,
                  let compiled,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), compiled) == errSecSuccess
                  else { throw Failure.invalidStaticIdentity }
            var information: CFDictionary?
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
                  let info = information as? [String: Any],
                  let unique = info[kSecCodeInfoUnique as String] as? Data, unique.count == 20,
                  let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
                  let groups = entitlements["com.apple.security.application-groups"] as? [String],
                  groups.contains(MacPreReadyXPC.group),
                  let main = info[kSecCodeInfoMainExecutable as String] as? URL,
                  main.pathComponents.starts(with: bundle.pathComponents),
                  main.resolvingSymlinksInPath().standardizedFileURL == main.standardizedFileURL,
                  try digestExecutable(main) == executableSHA256 else { throw Failure.invalidStaticIdentity }
            return unique.map { String(format: "%02x", $0) }.joined()
        }

        private static func canonicalHex(_ value: String, length: Int) -> Bool {
            value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        private static func digestExecutable(_ url: URL) throws -> String {
            let expected = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard expected.isRegularFile == true, let size = expected.fileSize,
                  (32...256 * 1024 * 1024).contains(size) else { throw Failure.invalidStaticIdentity }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            // Current private Mac releases are thin arm64. Do not silently
            // take a script, another architecture, or an unqualified fat slice.
            let expectedHeader = Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1])
            guard let header = try file.read(upToCount: expectedHeader.count),
                  header == expectedHeader else { throw Failure.invalidStaticIdentity }
            var hashed = SHA256()
            hashed.update(data: header)
            var remaining = size - header.count
            while remaining > 0 {
                guard let chunk = try file.read(upToCount: min(remaining, 64 * 1024)), !chunk.isEmpty
                else { throw Failure.invalidStaticIdentity }
                remaining -= chunk.count
                hashed.update(data: chunk)
            }
            guard (try file.read(upToCount: 1) ?? Data()).isEmpty else { throw Failure.invalidStaticIdentity }
            return hashed.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    /// The transport cannot be initialized with an unmeasured PeerIdentity.
    /// Both sides' expected code requirements come from inert static checks
    /// of protected release bytes vs deployment bytes, not a peer payload.
    struct VerifiedPins {
        let requirements: MacRuntimeWitness.ProtectedPeerRequirements

        init(app: StaticArtifactPin, broker: StaticArtifactPin) throws {
            guard broker.peer.identifier == MacPreReadyXPC.brokerID else { throw Failure.invalidStaticIdentity }
            requirements = try .init(app: app.peer, broker: broker.peer)
        }
    }
}

/// Foundation accepts only Data on this single endpoint. It never accepts a
/// user object or proves a role based on fields sent by an XPC peer.
@objc private protocol MacPreReadyWire {
    func preReady(_ data: Data, withReply reply: @escaping @Sendable (Data?) -> Void)
}

private final class MacPreReadyAppExport: NSObject, MacPreReadyWire, @unchecked Sendable {
    private let operation: MacPreReadyXPC.OneShot
    private let pairingCurrent: @Sendable () -> Bool

    init(operation: MacPreReadyXPC.OneShot, pairingCurrent: @escaping @Sendable () -> Bool) {
        self.operation = operation
        self.pairingCurrent = pairingCurrent
    }

    func preReady(_ data: Data, withReply reply: @escaping @Sendable (Data?) -> Void) {
        reply(operation.acceptApp(data, at: .current, pairingCurrent: pairingCurrent()))
    }
}

final class MacPreReadyAppListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let pin: MacRuntimeWitness.ProtectedPeerRequirements
    private let operation: MacPreReadyXPC.OneShot
    private let pairingCurrent: @Sendable () -> Bool
    private let listener: NSXPCListener
    private let lock = NSLock()
    private var acceptedConnection = false

    /// A future protected composition supplies the privately registered
    /// listener; this prototype does not create, register or resume it.
    init(listener: NSXPCListener, namespace: String, signedGroup: String,
         verified: MacPreReadyXPC.VerifiedPins,
         context: MacPreReadyXPC.Context, pairingCurrent: @escaping @Sendable () -> Bool) throws {
        guard MacPreReadyXPC.usesExpectedNamespace(namespace, signedGroup: signedGroup)
        else { throw MacPreReadyXPC.Failure.unavailable }
        self.listener = listener
        self.pin = verified.requirements
        self.operation = .init(.app, context: context)
        self.pairingCurrent = pairingCurrent
        try verified.requirements.prepareAppListener(listener) // Fails BEFORE installing any delegate or listener requirement.
        super.init()
        listener.delegate = self // caller retains the delegate; no mount occurs here
    }

    func listener(_ source: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard source === listener, pairingCurrent(), (try? pin.requireLiveProtectedAuthority()) != nil,
              lock.withLock({ if acceptedConnection { return false }; acceptedConnection = true; return true })
            else { return false }
        connection.setCodeSigningRequirement(pin.broker.requirement)
        connection.exportedInterface = NSXPCInterface(with: MacPreReadyWire.self)
        connection.exportedObject = MacPreReadyAppExport(operation: operation, pairingCurrent: pairingCurrent)
        connection.interruptionHandler = { [operation] in _ = operation.retire() }
        connection.invalidationHandler = { [operation] in _ = operation.retire() }
        connection.resume()
        return true
    }
}

/// Configuration is single-threaded before resume. Once handed off, this
/// wrapper only owns one lock-protected take/invalidate operation.
private final class MacPreReadyConnectionLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?

    init(_ connection: NSXPCConnection) { self.connection = connection }

    func close() {
        let retired = lock.withLock {
            let retired = connection
            connection = nil
            return retired
        }
        retired?.invalidate()
    }
}

enum MacPreReadyBroker {
    /// This route is not callable successfully without an approved authority.
    /// Even a future successful pre-ready reply confers no activation or key.
    static func probe(namespace: String, signedGroup: String, verified: MacPreReadyXPC.VerifiedPins?,
                      context: MacPreReadyXPC.Context, pairingCurrent: @escaping @Sendable () -> Bool,
                      finish: @escaping @Sendable (MacPreReadyXPC.Result) -> Void) throws {
        guard MacPreReadyXPC.usesExpectedNamespace(namespace, signedGroup: signedGroup), pairingCurrent(),
              let pin = verified?.requirements else { throw MacPreReadyXPC.Failure.unavailable }
        try pin.requireLiveProtectedAuthority() // Fails BEFORE allocating a Mach service connection.
        let operation = MacPreReadyXPC.OneShot(.broker, context: context)
        let started = MacPreReadyXPC.Time.current
        guard let remaining = context.remainingMS(at: started) else { throw MacPreReadyXPC.Failure.closed }
        let request = try operation.beginBroker(at: started, pairingCurrent: pairingCurrent())
        let connection = NSXPCConnection(machServiceName: namespace)
        try pin.prepareBrokerConnection(connection)
        connection.remoteObjectInterface = NSXPCInterface(with: MacPreReadyWire.self)
        let lifetime = MacPreReadyConnectionLifetime(connection)
        let abandon: @Sendable () -> Void = {
            if let result = operation.retire() { finish(result) }
            lifetime.close()
        }
        // Keep invalidation separate from abandon: do not invalidate from
        // inside its own invalidation handler.
        connection.invalidationHandler = { [operation] in
            if let result = operation.retire() { finish(result) }
        }
        connection.interruptionHandler = abandon
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int(remaining)), execute: abandon)
        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in abandon() }) as? MacPreReadyWire else {
            abandon()
            return
        }
        proxy.preReady(request) { raw in
            if let result = operation.completeBroker(raw, at: .current, pairingCurrent: pairingCurrent()) {
                finish(result)
            }
            lifetime.close()
        }
    }
}
