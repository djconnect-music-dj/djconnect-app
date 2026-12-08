import Foundation

enum TestMacPreReadyXPC {
    typealias X = MacPreReadyXPC

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        func read() -> Int { lock.withLock { value } }
    }

    private static func denied(_ label: String, _ operation: () throws -> Void) {
        do { try operation(); fatalError("accepted " + label) } catch { }
    }

    static func run(original: MacRuntimeWitness.Challenge, pin: MacRuntimeWitness.ProtectedPeerRequirements) throws {
        let start = X.Time(unixMS: original.receivedAt + 10, monotonicMS: 200)
        let end = start.unixMS + 1_000
        let now = X.Time(unixMS: start.unixMS + 10, monotonicMS: 210)
        let nonce = Data(repeating: 0x11, count: 32)
        let context = try X.Context(original: original, probeNonce: nonce, captured: start, expiresAt: end)
        precondition(context.remainingMS(at: now) == 990)
        precondition(X.usesExpectedNamespace("group.dev.djconnect.mac-push-witness-v1", signedGroup: "group.dev.djconnect"))
        for candidate in ["group.dev.djconnect", "group.other.mac-push-witness-v1",
                          "group.dev.djconnect.mac-push-witness-v1.extra", "group.dev.djconnect."] {
            precondition(!X.usesExpectedNamespace(candidate, signedGroup: "group.dev.djconnect"))
        }
        precondition(!X.usesExpectedNamespace(X.serviceName, signedGroup: "group.other"))
        denied("unapproved service activation") {
            try MacPreReadyBroker.probe(namespace: X.serviceName, signedGroup: X.group, verified: nil, context: context,
                pairingCurrent: { true }, finish: { _ in fatalError("runtime transport mounted") })
        }

        let broker = X.OneShot(.broker, context: context)
        let app = X.OneShot(.app, context: context)
        let request = try broker.beginBroker(at: now, pairingCurrent: true)
        denied("duplicate request") { _ = try broker.beginBroker(at: now, pairingCurrent: true) }
        let response = app.acceptApp(request, at: now, pairingCurrent: true)
        precondition(response != nil)
        precondition(app.acceptApp(request, at: now, pairingCurrent: true) == nil)
        precondition(broker.completeBroker(response, at: now, pairingCurrent: true) == .preReadyWithoutActivation)
        precondition(broker.completeBroker(response, at: now, pairingCurrent: true) == nil)
        precondition(broker.retire() == nil)
        guard let positive = response, let fields = try JSONSerialization.jsonObject(with: positive) as? [String: Any]
        else { fatalError("response fixture unavailable") }
        precondition(Set(fields.keys) == ["version", "purpose", "kind", "credential_id", "operation_id", "pairing_epoch",
                                        "transcript_sha256", "server_nonce", "probe_nonce_b64", "expires_at_ms"])
        precondition(fields["kind"] as? String == "pre_ready_no_activation")
        precondition(fields["server_nonce"] as? String == original.serverNonce)

        let changes: [(String, Any)] = [
            ("pairing_epoch", "foreign"), ("operation_id", "foreign"), ("credential_id", "foreign"),
            ("transcript_sha256", String(repeating: "1", count: 64)), ("server_nonce", String(repeating: "B", count: 43)),
            ("probe_nonce_b64", Data(repeating: 0x12, count: 32).base64EncodedString()),
            ("expires_at_ms", end + 1), ("kind", "pre_ready_probe"), ("version", true),
            ("key_id_b64", "unapproved"), ("attestation", "unapproved"), ("installed_cdhash", "peer-provided"),
        ]
        for (key, value) in changes {
            var foreign = fields
            foreign[key] = value
            let modified = try MacRuntimeWitness.canonical(foreign)
            let one = X.OneShot(.broker, context: context)
            _ = try one.beginBroker(at: now, pairingCurrent: true)
            precondition(one.completeBroker(modified, at: now, pairingCurrent: true) == .closed)
            precondition(one.completeBroker(response, at: now, pairingCurrent: true) == nil)
        }
        let duplicate = String(decoding: positive, as: UTF8.self)
            .replacingOccurrences(of: #""version":1"#, with: #""version":1,"version":1"#)
        for malformed in [Data(duplicate.utf8), positive + Data([32]), Data(repeating: 0x34, count: X.maxBytes + 1)] {
            let one = X.OneShot(.broker, context: context)
            _ = try one.beginBroker(at: now, pairingCurrent: true)
            precondition(one.completeBroker(malformed, at: now, pairingCurrent: true) == .closed)
        }
        let unexpectedFirst = X.OneShot(.app, context: context)
        precondition(unexpectedFirst.acceptApp(positive, at: now, pairingCurrent: true) == nil)
        precondition(unexpectedFirst.acceptApp(request, at: now, pairingCurrent: true) == nil)

        for stale in [
            X.Time(unixMS: end, monotonicMS: 210),
            X.Time(unixMS: now.unixMS, monotonicMS: 1_200),
            X.Time(unixMS: start.unixMS - 1, monotonicMS: 210),
            X.Time(unixMS: now.unixMS, monotonicMS: 199),
        ] {
            let pending = X.OneShot(.broker, context: context)
            _ = try pending.beginBroker(at: now, pairingCurrent: true)
            precondition(pending.completeBroker(response, at: stale, pairingCurrent: true) == .closed)
            precondition(pending.completeBroker(response, at: now, pairingCurrent: true) == nil)
        }
        let lost = X.OneShot(.broker, context: context)
        _ = try lost.beginBroker(at: now, pairingCurrent: true)
        precondition(lost.retire() == .closed && lost.retire() == nil)
        precondition(lost.completeBroker(response, at: now, pairingCurrent: true) == nil)
        denied("retry after loss") { _ = try lost.beginBroker(at: now, pairingCurrent: true) }
        let noReply = X.OneShot(.broker, context: context)
        _ = try noReply.beginBroker(at: now, pairingCurrent: true)
        precondition(noReply.completeBroker(nil, at: now, pairingCurrent: true) == .closed)
        let withdrawn = X.OneShot(.broker, context: context)
        _ = try withdrawn.beginBroker(at: now, pairingCurrent: true)
        precondition(withdrawn.completeBroker(response, at: now, pairingCurrent: false) == .closed)
        let withdrawnApp = X.OneShot(.app, context: context)
        precondition(withdrawnApp.acceptApp(request, at: now, pairingCurrent: false) == nil)
        precondition(withdrawnApp.acceptApp(request, at: now, pairingCurrent: true) == nil)
        denied("nonce with bad length") {
            _ = try X.Context(original: original, probeNonce: Data(), captured: start, expiresAt: end)
        }
        denied("expiry outside API original") {
            _ = try X.Context(original: original, probeNonce: nonce, captured: start,
                              expiresAt: original.challengeExpiresAt + 1)
        }

        let contest = X.OneShot(.broker, context: context)
        _ = try contest.beginBroker(at: now, pairingCurrent: true)
        let completed = Counter()
        DispatchQueue.concurrentPerform(iterations: 16) { i in
            let result = if i.isMultiple(of: 2) { contest.retire() }
                         else { contest.completeBroker(positive, at: now, pairingCurrent: true) }
            if result != nil { completed.add() }
        }
        precondition(completed.read() == 1)

        // Real Security check against unsigned synthetic fixture data only,
        // never the user's actual app, a real protected path, or a peer's path.
        let scratch = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let unsigned = scratch.appendingPathComponent("DJConnect.app", isDirectory: true)
        let installed = scratch.appendingPathComponent("Other.app", isDirectory: true)
        try FileManager.default.createDirectory(at: unsigned, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: false)
        denied("unsigned purported artifact") {
            _ = try X.StaticArtifactPin.crossCheck(protectedBundle: unsigned, installedBundle: installed,
                identifier: pin.app.identifier, signingLeafSHA1: pin.app.certificateSHA1,
                executableSHA256: String(repeating: "1", count: 64))
        }
        denied("same path presented as an independent installed check") {
            _ = try X.StaticArtifactPin.crossCheck(protectedBundle: unsigned, installedBundle: unsigned,
                identifier: pin.app.identifier, signingLeafSHA1: pin.app.certificateSHA1,
                executableSHA256: String(repeating: "1", count: 64))
        }
        print("PASS: unmounted NSXPC recipes and pre-ready single-use/loss/expiry/foreign frames")
    }
}
