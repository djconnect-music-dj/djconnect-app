import Foundation
#if canImport(DeviceCheck)
import DeviceCheck
#endif
import CryptoKit
import Testing
@testable import DJConnectCore

// Modeled SDK/server callbacks, not Apple attestation, a signed installation,
// an enrolled principal or a positive native permission. The shipping driver
// is exercised through actual serialized journal reloads and suspended awaits.
@MainActor final class WidgetFirstKeyLatch {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var finished = false
    func wait() async {
        entered = true; let callbacks = entryWaiters; entryWaiters = []; callbacks.forEach { $0.resume() }
        await withCheckedContinuation { continuation = $0 }
    }
    func awaitEntry() async {
        if entered || finished { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }
    func finish() {
        finished = true; let callbacks = entryWaiters; entryWaiters = []; callbacks.forEach { $0.resume() }
    }
    func release() { continuation?.resume(); continuation = nil }
}
@MainActor final class WidgetFirstKeyFixture {
    enum Stage: String, CaseIterable { case challenge, generate, attest, register, status }
    enum Injected: Error { case unavailable, write }
    var bytes: Data?
    var owner = true
    var currentWall: Int64 = 1_800_000_000_000
    var uptime: TimeInterval = 101
    var challengeWall: Int64 = 1_800_000_000_000
    var operationID = "12345678-1234-4234-8234-123456789abc"
    var replaceExpiredUnsubmittedAttempt = false
    var pairingBinding = Data(repeating: 2, count: 32)
    var generation = "model-pair"
    var credential = "model-credential"
    var thumbprint = String(repeating: "4", count: 64)
    var hold: Stage?
    var failure: Stage?
    var statusConflict = false
    var failedWrite: WidgetFirstKeyOperation.Phase?
    let latch = WidgetFirstKeyLatch()
    var events: [String] = []
    var key = Data(repeating: 7, count: 32).base64EncodedString()
    var proof = Data("explicit-model-sdk-proof-not-Apple-evidence".utf8)
    let receipt = Data("modeled-original-receipt-DATA-not-authority".utf8)
    var records: [WidgetFirstKeyOperation.Phase] = []
    var calls: [Stage: Int] = [:]
    private func called(_ stage: Stage) async throws {
        calls[stage, default: 0] += 1; events.append("effect." + stage.rawValue)
        if hold == stage { await latch.wait() }
        if stage == .status && statusConflict { throw DJConnectError.server(statusCode: 409, message: nil) }
        if failure == stage { throw Injected.unavailable }
    }
    func record() throws -> WidgetFirstKeyOperation.Record? {
        try bytes.map { try JSONDecoder().decode(WidgetFirstKeyOperation.Record.self, from: $0) }
    }
    func challenge() throws -> DJConnectClient.WidgetFirstKeyChallenge {
        let op = operationID, audience = "djc-native-push/1"
        let nonce = String(repeating: "A", count: 43), expiry = challengeWall + 60_000
        let ids = ["model-install", credential, "model-challenge", generation]
        let digests = (1...3).map { String(repeating: String($0), count: 64) } + [thumbprint]
        let transcript: [Any] = ["djc-native-pair-witness/1", audience, "POST", "/v1/push/native/key/register", "widget-first-key", op,
            ids[0], ids[1], ids[2], nonce, expiry, 0, ids[3]] + digests
        let hash = Data(SHA256.hash(data: try JSONSerialization.data(withJSONObject: transcript, options: [.withoutEscapingSlashes])))
        let object: [String: Any] = ["contract_version": 1, "api_audience": audience, "operation_id": op,
            "challenge_nonce": nonce, "expires_at_ms": expiry, "expected_key_revision": 0, "client_data_hash_b64": hash.base64EncodedString(),
            "api_installation_id": ids[0], "install_credential_id": ids[1], "challenge_id": ids[2], "pairing_generation": ids[3],
            "pair_binding": digests[0], "owner_binding": digests[1], "device_binding": digests[2], "core_key_thumbprint": digests[3]]
        return try DJConnectClient.WidgetFirstKeyChallenge.parse(JSONSerialization.data(withJSONObject: object),
            nowMS: challengeWall, requestedUptime: 100, uptime: 101, pairingBinding: pairingBinding)
    }
    func ports() -> WidgetFirstKeyOperation.Ports {
        .init(load: { try self.record() }, save: { record in
            if self.failedWrite == record.phase { throw Injected.write }
            self.bytes = try JSONEncoder().encode(record)
            self.records.append(record.phase); self.events.append("store." + record.phase.rawValue)
        }, challenge: { try await self.called(.challenge); return try self.challenge() }, ownerCurrent: { self.owner },
        current: { self.owner && $0.isCurrent(nowMS: self.currentWall, uptime: self.uptime) },
        canReplaceExpiredUnsubmittedAttempt: { _, retryAfter in
            self.owner && self.replaceExpiredUnsubmittedAttempt && self.currentWall >= retryAfter
        },
        generateKey: { try await self.called(.generate); return self.key },
        attestKey: { key, hash in
            #expect(key == self.key && hash.count == 32)
            try await self.called(.attest); return self.proof
        }, register: { challenge, key, proof in
            #expect(challenge.operationID == self.operationID && key == self.key && proof == self.proof)
            try await self.called(.register); return self.receipt
        }, status: { challenge in
            #expect(challenge.operationID == "12345678-1234-4234-8234-123456789abc")
            try await self.called(.status); return self.receipt
        })
    }
}
#if canImport(DeviceCheck)
@Test(.isolatedClientResources, arguments: [DCError.serverUnavailable.rawValue, DCError.invalidKey.rawValue])
@MainActor func widgetFirstKeyOnlyResumesTheExactKeyAfterAppleServerUnavailable(_ code: Int) async throws {
    let source = WidgetFirstKeyFixture()
    let unavailable = NSError(domain: DCErrorDomain, code: code)
    let original = source.ports()
    var attestationInputs: (String, Data)?
    let failed = WidgetFirstKeyOperation.Ports(load: original.load, save: original.save, challenge: original.challenge,
        ownerCurrent: original.ownerCurrent, current: original.current, generateKey: original.generateKey,
        attestKey: { key, hash in
            attestationInputs = (key, hash)
            throw unavailable
        }, register: original.register, status: original.status)

    await #expect(throws: NSError.self) { try await WidgetFirstKeyOperation.run(failed) }
    let saved = try source.record()
    let record = try #require(saved)
    #expect(attestationInputs?.0 == record.keyIdentifier)
    #expect(attestationInputs?.1 == record.challenge.clientDataHash)
    #expect(source.calls[.register] == nil)
    let resumed = WidgetFirstKeyFixture()
    resumed.bytes = source.bytes
    if code == DCError.serverUnavailable.rawValue {
        #expect(record.phase == .attestationRetryable)
        try await WidgetFirstKeyOperation.run(resumed.ports())
        #expect(resumed.calls == [.attest: 1, .register: 1])
        #expect(try resumed.record()?.keyIdentifier == record.keyIdentifier)
    } else {
        #expect(record.phase == .attestationStarted)
        await #expect(throws: WidgetFirstKeyOperation.Failure.self) {
            try await WidgetFirstKeyOperation.run(resumed.ports())
        }
        #expect(resumed.calls.isEmpty)
    }
}
#endif

@Test(.isolatedClientResources) @MainActor
func widgetFirstKeyPreservesUnacknowledgedProofUntilRelayAdmitsExpiredSuccessor() async throws {
    let fixture = WidgetFirstKeyFixture()
    fixture.failure = .register
    await #expect(throws: WidgetFirstKeyFixture.Injected.unavailable) {
        try await WidgetFirstKeyOperation.run(fixture.ports())
    }
    let previous = try #require(try fixture.record())
    #expect(previous.phase == .registrationStarted)

    fixture.currentWall = previous.challenge.expiresAtMS + 1
    fixture.challengeWall = fixture.currentWall
    fixture.operationID = "12345678-1234-4234-8234-123456789abd"
    fixture.failure = .challenge
    var ports = fixture.ports()
    ports.canReplaceExpiredSubmittedAttempt = { record, retryAfter in
        record.challenge.operationID == previous.challenge.operationID && fixture.currentWall >= retryAfter
    }
    await #expect(throws: WidgetFirstKeyFixture.Injected.unavailable) {
        try await WidgetFirstKeyOperation.run(ports)
    }
    #expect(try fixture.record()?.challenge.operationID == previous.challenge.operationID)
    #expect(fixture.calls[.attest] == 1 && fixture.calls[.register] == 1)

    fixture.failure = nil
    try await WidgetFirstKeyOperation.run(ports)
    #expect(try fixture.record()?.phase == .registered)
    #expect(try fixture.record()?.challenge.operationID == fixture.operationID)
    #expect(fixture.calls[.attest] == 2 && fixture.calls[.register] == 2)
    #expect(fixture.calls[.status] == nil)
}

@Test(.isolatedClientResources) @MainActor func widgetFirstKeyPersistsEachOriginalPhaseBeforeSDKOrRegistration() async throws {
    let fixture = WidgetFirstKeyFixture()
    try await WidgetFirstKeyOperation.run(fixture.ports())
    #expect(fixture.records == [.generationStarted, .keyGenerated, .attestationStarted, .proofReady, .registrationStarted, .registered])
    #expect(fixture.events.firstIndex(of: "store.generationStarted")! < fixture.events.firstIndex(of: "effect.generate")!)
    #expect(fixture.events.firstIndex(of: "store.attestationStarted")! < fixture.events.firstIndex(of: "effect.attest")!)
    #expect(fixture.events.firstIndex(of: "store.registrationStarted")! < fixture.events.firstIndex(of: "effect.register")!)
    let stored = try fixture.record()
    let final = try #require(stored)
    #expect(final.phase == .registered && final.keyIdentifier == fixture.key && final.proof == nil)
}
@Test(.isolatedClientResources, arguments: [WidgetFirstKeyFixture.Stage.challenge, .generate, .attest, .register])
@MainActor func widgetFirstKeyWithdrawalDuringAwaitCannotStartTheNextEffect(_ stage: WidgetFirstKeyFixture.Stage) async throws {
    let fixture = WidgetFirstKeyFixture(); fixture.hold = stage
    let task = Task { @MainActor in
        defer { fixture.latch.finish() }
        try await WidgetFirstKeyOperation.run(fixture.ports())
    }
    await fixture.latch.awaitEntry()
    #expect(fixture.latch.entered)
    guard fixture.latch.entered else { _ = await task.result; return }
    fixture.owner = false; fixture.latch.release()
    var accepted = false
    do { try await task.value; accepted = true } catch { }
    #expect(!accepted)
    if stage == .challenge { #expect(fixture.calls[.generate] == nil && fixture.bytes == nil) }
    if stage == .generate {
        let stored = try fixture.record()
        let record = try #require(stored)
        #expect(record.keyIdentifier == fixture.key && record.phase == .keyGenerated)
        #expect(fixture.calls[.attest] == nil)
    }
    if stage == .attest {
        let stored = try fixture.record()
        let record = try #require(stored)
        #expect(record.phase == .proofReady && record.proof == fixture.proof)
        #expect(fixture.calls[.register] == nil)
    }
    if stage == .register {
        #expect(try fixture.record()?.phase == .registered)
        #expect(try fixture.record()?.receipt == fixture.receipt)
    }
}
@Test(.isolatedClientResources, arguments: [WidgetFirstKeyFixture.Stage.generate, .attest])
@MainActor func widgetFirstKeyUnknownSDKOutcomeNeverGeneratesOrAttestsAgain(_ stage: WidgetFirstKeyFixture.Stage) async throws {
    let fixture = WidgetFirstKeyFixture(); fixture.failure = stage
    do { try await WidgetFirstKeyOperation.run(fixture.ports()); Issue.record("Expected modeled SDK failure") } catch { }
    let restarted = WidgetFirstKeyFixture(); restarted.bytes = fixture.bytes
    do { try await WidgetFirstKeyOperation.run(restarted.ports()); Issue.record("Serialized phase must not restore SDK authority") } catch { }
    #expect(fixture.calls[.generate] == 1 && restarted.calls[.generate] == nil && restarted.calls[.attest] == nil)
    #expect(restarted.calls[.register] == nil && restarted.calls[.challenge] == nil)
    if stage == .attest { #expect(try restarted.record()?.keyIdentifier == fixture.key) }
}
@Test(.isolatedClientResources, arguments: [WidgetFirstKeyOperation.Phase.generationStarted, .attestationStarted, .proofReady, .registrationStarted])
@MainActor func widgetFirstKeyFailedDurablePhasePreventsItsFollowingEffect(_ phase: WidgetFirstKeyOperation.Phase) async throws {
    let fixture = WidgetFirstKeyFixture(); fixture.failedWrite = phase
    do { try await WidgetFirstKeyOperation.run(fixture.ports()); Issue.record("Expected modeled journal failure") } catch { }
    if phase == .generationStarted { #expect(fixture.calls[.generate] == nil) }
    if phase == .attestationStarted { #expect(fixture.calls[.attest] == nil) }
    if [.proofReady, .registrationStarted].contains(phase) { #expect(fixture.calls[.register] == nil) }
}
@Test(.isolatedClientResources, arguments: [WidgetFirstKeyOperation.Phase.generationStarted, .keyGenerated, .attestationStarted, .proofReady])
@MainActor func widgetFirstKeyRecoversExpiredUnsubmittedAttemptsWithCooldown(_ phase: WidgetFirstKeyOperation.Phase) async throws {
    let interrupted = WidgetFirstKeyFixture()
    if phase == .generationStarted {
        interrupted.failure = .generate
    } else if phase == .keyGenerated {
        interrupted.failedWrite = .attestationStarted
    } else if phase == .attestationStarted {
        interrupted.failure = .attest
    } else {
        interrupted.failedWrite = .registrationStarted
    }
    await #expect(throws: WidgetFirstKeyFixture.Injected.self) {
        try await WidgetFirstKeyOperation.run(interrupted.ports())
    }
    let initialRecord = try interrupted.record()
    let previous = try #require(initialRecord)
    #expect(previous.phase == phase && interrupted.calls[.register] == nil)

    let resumed = WidgetFirstKeyFixture()
    resumed.bytes = interrupted.bytes
    resumed.replaceExpiredUnsubmittedAttempt = true
    resumed.operationID = "12345678-1234-4234-8234-123456789abd"
    resumed.key = Data(repeating: 8, count: 32).base64EncodedString()
    resumed.failure = .attest
    if phase != .proofReady {
        await #expect(throws: WidgetFirstKeyOperation.Failure.self) {
            try await WidgetFirstKeyOperation.run(resumed.ports())
        }
        #expect(resumed.calls.isEmpty)
    }

    resumed.currentWall = previous.challenge.expiresAtMS
    resumed.challengeWall = resumed.currentWall
    await #expect(throws: WidgetFirstKeyFixture.Injected.self) {
        try await WidgetFirstKeyOperation.run(resumed.ports())
    }
    let replacementRecord = try resumed.record()
    let replacement = try #require(replacementRecord)
    #expect(replacement.phase == .attestationStarted)
    #expect(replacement.keyIdentifier != previous.keyIdentifier)
    #expect(replacement.replacesUnsubmittedOperationID == previous.challenge.operationID)
    #expect(resumed.calls == [.challenge: 1, .generate: 1, .attest: 1])

    resumed.currentWall = replacement.challenge.expiresAtMS
    await #expect(throws: WidgetFirstKeyOperation.Failure.self) {
        try await WidgetFirstKeyOperation.run(resumed.ports())
    }
    #expect(resumed.calls == [.challenge: 1, .generate: 1, .attest: 1])

    let finished = WidgetFirstKeyFixture()
    finished.bytes = resumed.bytes
    finished.replaceExpiredUnsubmittedAttempt = true
    finished.currentWall = replacement.challenge.expiresAtMS + 15 * 60 * 1_000
    finished.challengeWall = finished.currentWall
    finished.operationID = "12345678-1234-4234-8234-123456789abe"
    finished.key = Data(repeating: 9, count: 32).base64EncodedString()
    try await WidgetFirstKeyOperation.run(finished.ports())
    #expect(try finished.record()?.phase == .registered)
    #expect(try finished.record()?.replacesUnsubmittedOperationID == replacement.challenge.operationID)
    #expect(finished.calls == [.challenge: 1, .generate: 1, .attest: 1, .register: 1])
}

@Test(.isolatedClientResources) @MainActor
func widgetFirstKeyResumesPreparedProofAndReadsOnlyStatusAfterLostResponse() async throws {
    let interrupted = WidgetFirstKeyFixture()
    interrupted.failedWrite = .registrationStarted
    await #expect(throws: WidgetFirstKeyFixture.Injected.write) {
        try await WidgetFirstKeyOperation.run(interrupted.ports())
    }
    #expect(try interrupted.record()?.phase == .proofReady)
    #expect(interrupted.calls[.register] == nil)

    let resumed = WidgetFirstKeyFixture()
    resumed.bytes = interrupted.bytes
    resumed.owner = false
    await #expect(throws: WidgetFirstKeyOperation.Failure.closed) {
        try await WidgetFirstKeyOperation.run(resumed.ports())
    }
    #expect(resumed.calls.isEmpty)

    resumed.owner = true
    resumed.failure = .register
    await #expect(throws: WidgetFirstKeyFixture.Injected.unavailable) {
        try await WidgetFirstKeyOperation.run(resumed.ports())
    }
    #expect(resumed.events == ["store.registrationStarted", "effect.register"])
    #expect(try resumed.record()?.phase == .registrationStarted)

    resumed.failure = nil
    try await WidgetFirstKeyOperation.run(resumed.ports())
    #expect(resumed.calls == [.register: 1, .status: 1])
    #expect(try resumed.record()?.phase == .registered)
}

@Test(.isolatedClientResources) @MainActor func widgetFirstKeyLostRegistrationUsesOnlyOriginalStatusAndDeadline() async throws {
    let fixture = WidgetFirstKeyFixture(); fixture.failure = .register
    do { try await WidgetFirstKeyOperation.run(fixture.ports()); Issue.record("Expected modeled lost ACK") } catch { }
    #expect(try fixture.record()?.phase == .registrationStarted)
    let restarted = WidgetFirstKeyFixture(); restarted.bytes = fixture.bytes
    try await WidgetFirstKeyOperation.run(restarted.ports())
    #expect(restarted.calls[.status] == 1 && restarted.calls[.generate] == nil && restarted.calls[.attest] == nil && restarted.calls[.register] == nil)
    restarted.currentWall = 1_800_000_060_001
    do { try await WidgetFirstKeyOperation.run(restarted.ports()); Issue.record("Original expired challenge cannot restore an ACK") } catch { }
    #expect(restarted.calls[.status] == 1 && restarted.calls[.challenge] == nil)
}
@Test(.isolatedClientResources) @MainActor func widgetFirstKeyRegisteredMarkerNeedsFreshGenuineStatusNotColdRestoration() async throws {
    let fixture = WidgetFirstKeyFixture(); try await WidgetFirstKeyOperation.run(fixture.ports())
    let restarted = WidgetFirstKeyFixture(); restarted.bytes = fixture.bytes; restarted.failure = .status
    do { try await WidgetFirstKeyOperation.run(restarted.ports()); Issue.record("Stored registered is metadata, not a new ACK") } catch { }
    #expect(restarted.calls[.status] == 1 && restarted.calls[.generate] == nil && restarted.calls[.attest] == nil && restarted.calls[.register] == nil)
}

@Test(.isolatedClientResources, arguments: ["actual-shape", "missing-evidence", "missing-status", "bool", "unsafe", "zero", "extra", "original-expiry"])
@MainActor func widgetProductionReceiptRequiresBothOriginalAppleEvidenceDataBounds(_ mutation: String) throws {
    let fixture = WidgetFirstKeyFixture()
    let challenge = try fixture.challenge()
    var value: [String: Any] = ["contract_version":1,"operation_id":challenge.operationID,
        "api_installation_id":"model-install","install_credential_id":"model-credential",
        "pairing_generation":"model-pair","core_key_thumbprint":String(repeating:"4",count:64),
        "registry_generation":"model-registry","expires_at_ms":challenge.expiresAtMS,"key_revision":1,
        "state":"registered","transcript_sha256":challenge.clientDataHash.map { String(format:"%02x",$0) }.joined(),
        "apple_evidence_expires_at_ms":1_900_000_000_000 as Int64,
        "apple_status_expires_at_ms":1_850_000_000_000 as Int64]
    switch mutation {
    case "missing-evidence": value.removeValue(forKey:"apple_evidence_expires_at_ms")
    case "missing-status": value.removeValue(forKey:"apple_status_expires_at_ms")
    case "bool": value["apple_evidence_expires_at_ms"] = true
    case "unsafe": value["apple_status_expires_at_ms"] = 9_007_199_254_740_992 as Int64
    case "zero": value["apple_status_expires_at_ms"] = 0
    case "extra": value["native_clock_permission"] = true
    case "original-expiry": value["expires_at_ms"] = challenge.expiresAtMS + 1
    default: break
    }
    var accepted = false
    do { try challenge.validateReceipt(JSONSerialization.data(withJSONObject:value)); accepted = true } catch {}
    #expect(accepted == (mutation == "actual-shape"))
    #expect(!challenge.isCurrent(nowMS:challenge.expiresAtMS,uptime:200))
}


@Test(.isolatedClientResources, arguments: ["ipados", "ios", "macos", "watchos"])
@MainActor func widgetProjectReleaseReceiptsValidateExactRoleAndStoreOnlyFirstKey(_ platform: String) throws {
    let client: DJConnectClientType = platform == "macos" ? .macos : platform == "watchos" ? .watchos : .ios
    let release = try #require(DJConnectWidgetProjectReleaseLocator(
        build: "40625", client: client, mobilePlatform: platform, environment: .sandbox, negotiated: true))
    let challenge = try WidgetFirstKeyFixture().challenge()
    let receipt: [String: Any] = [
        "contract_version": 1, "operation_id": challenge.operationID,
        "api_installation_id": "model-install", "install_credential_id": "model-credential",
        "pairing_generation": "model-pair", "core_key_thumbprint": String(repeating: "4", count: 64),
        "registry_generation": "model-registry", "expires_at_ms": challenge.expiresAtMS,
        "key_revision": 1, "state": "registered",
        "transcript_sha256": challenge.clientDataHash.map { String(format: "%02x", $0) }.joined(),
        "apple_evidence_expires_at_ms": 1_900_000_000_000 as Int64,
        "apple_status_expires_at_ms": 1_850_000_000_000 as Int64,
    ]
    let role = [
        "role": platform == "watchos" ? "watch_smart_stack" : "widgetkit",
        "platform": platform, "project_release_build": "40625", "apns_environment": "sandbox",
        "app_attest_environment": platform == "macos" ? "production" : "development",
        "publication_operation_id": challenge.operationID,
    ]
    func wrapped(_ role: [String: String]) throws -> Data {
        try WidgetReauthorizationOperation.canonical([
            "contract_version": 1, "first_key_receipt": receipt, "project_widget_role": role,
        ])
    }
    func ready(_ role: [String: String]) throws -> Data {
        try WidgetReauthorizationOperation.canonical([
            "contract_version": 1, "operation_id": challenge.operationID,
            "state": "ready", "project_widget_role": role,
        ])
    }
    let flat = try WidgetReauthorizationOperation.canonical(receipt)
    #expect(try DJConnectClient.validateWidgetFirstKeyReceipt(
        wrapped(role), challenge: challenge, projectRelease: release) == flat)
    #expect(try DJConnectClient.validateWidgetFirstKeyReceipt(
        flat, challenge: challenge, projectRelease: nil) == flat)
    #expect(throws: DJConnectError.self) {
        try DJConnectClient.validateWidgetFirstKeyReceipt(flat, challenge: challenge, projectRelease: release)
    }
    #expect(throws: DJConnectError.self) {
        try DJConnectClient.validateWidgetFirstKeyReceipt(wrapped(role), challenge: challenge, projectRelease: nil)
    }
    try DJConnectClient.validateWidgetReauthorizationReceipt(
        ready(role), operationID: challenge.operationID, projectRelease: release)
    for (field, value) in [
        ("platform", "wrong-platform"), ("apns_environment", "production"),
        ("app_attest_environment", "wrong-realm"), ("project_release_build", "40626"),
        ("publication_operation_id", "other-operation"), ("role", "moments"),
        ("unexpected_authority", "extra"),
    ] {
        var changed = role
        changed[field] = value
        #expect(throws: DJConnectError.self) {
            try DJConnectClient.validateWidgetFirstKeyReceipt(wrapped(changed), challenge: challenge, projectRelease: release)
        }
        #expect(throws: DJConnectError.self) {
            try DJConnectClient.validateWidgetReauthorizationReceipt(
                ready(changed), operationID: challenge.operationID, projectRelease: release)
        }
    }
}

@MainActor private func reauthorizationProducer() throws -> (data:Data,receipt:Data,operation:String,expiry:Int64) {
    let path = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/native-widget-reauthorization-core.json")
    let bytes = try Data(contentsOf:path)
    #expect(SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined() == "cc405107cc66786b3ba0de21143f6a7f9fbc58fe6f8f5bfa9e235316c9777886")
    let fixture = try #require(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
    let response = try #require(fixture["challenge_response"] as? [String:Any])
    let challenge = try #require(response["challenge"] as? [String:Any])
    return (try WidgetReauthorizationOperation.canonical(response),
        try WidgetReauthorizationOperation.canonical(#require(response["first_key_receipt"] as? [String:Any])),
        try #require(response["operation_id"] as? String),try #require(challenge["expires_at_ms"] as? Int64))
}
@Test(.isolatedClientResources)
@MainActor func widgetProjectReauthorizationChallengeBindsTheSelectedPlatformAndBuild() throws {
    let fixture = try reauthorizationProducer()
    var fields = try #require(JSONSerialization.jsonObject(with: fixture.data) as? [String: Any])
    let challenge = try #require(fields["challenge"] as? [String: Any])
    let receipt = try #require(fields["first_key_receipt"] as? [String: Any])
    let delegation = try #require(fields["delegation"] as? [String: Any])
    let release = try #require(DJConnectWidgetProjectReleaseLocator(
        build: "40625", client: .ios, mobilePlatform: "ipados", environment: .sandbox, negotiated: true))
    let transcript: [Any] = ["djc-installation-widget-reauthorization/1", "POST",
        "/v1/push/native/installation/issuer/reauthorize/register", challenge, receipt, delegation,
        "djc-project-widget-role/1", "ipados", "40625"]
    fields["client_data_hash_b64"] = Data(SHA256.hash(data: try WidgetReauthorizationOperation.canonical(transcript)))
        .base64EncodedString()
    let bytes = try WidgetReauthorizationOperation.canonical(fields)
    func parse(_ release: DJConnectWidgetProjectReleaseLocator?) throws -> WidgetReauthorizationOperation.Challenge {
        try WidgetReauthorizationOperation.Challenge.parse(bytes, operationID: fixture.operation,
            receipt: fixture.receipt, nowMS: fixture.expiry - 1_000, requestedUptime: 100, uptime: 100,
            projectRelease: release)
    }
    let submitted = try parse(release)
    #expect(submitted.operationID == fixture.operation)
    #expect(throws: DJConnectError.self) { try parse(nil) }
    let wrong = try #require(DJConnectWidgetProjectReleaseLocator(
        build: "40626", client: .ios, mobilePlatform: "ipados", environment: .sandbox, negotiated: true))
    #expect(throws: DJConnectError.self) { try parse(wrong) }
    let policy = try #require(delegation["policy"] as? [String: Any])
    let end = try #require(policy["original_grant_expires_at_ms"] as? Int64)
    func comparable(_ current: DJConnectWidgetProjectReleaseLocator?, _ wall: Int64 = fixture.expiry + 1,
                    _ uptime: TimeInterval = 102, _ bytes: Data = fixture.receipt) -> Bool {
        submitted.permitsStatusComparison(receipt: bytes, projectRelease: current, nowMS: wall, uptime: uptime)
    }
    #expect(!submitted.isCurrent(nowMS: fixture.expiry + 1, uptime: 102))
    #expect(comparable(release))
    #expect(!comparable(nil))
    #expect(!comparable(wrong))
    #expect(!comparable(release, fixture.expiry - 1))
    #expect(!comparable(release, fixture.expiry, 0))
    #expect(!comparable(release, end))
    #expect(!comparable(release, fixture.expiry, 101 + Double(end - fixture.expiry) / 1000))
    #expect(!comparable(release, fixture.expiry, 102, Data("wrong receipt".utf8)))
}

@Test(.isolatedClientResources, arguments:["producer","fraction","bool-version","hash","receipt","nonce","duplicate","unsafe","late","policy","extra"])
@MainActor func widgetReauthorizationBindsActualCoreProducerAndOriginalDeadlines(_ mode:String) throws {
    let fixture = try reauthorizationProducer()
    var response = try #require(JSONSerialization.jsonObject(with:fixture.data) as? [String:Any])
    var challenge = try #require(response["challenge"] as? [String:Any])
    if mode == "fraction" { response["contract_version"] = 1.5 }
    if mode == "bool-version" { response["contract_version"] = true }
    if mode == "hash" { response["client_data_hash_b64"] = Data(repeating:0,count:32).base64EncodedString() }
    if mode == "receipt" { var r = try #require(response["first_key_receipt"] as? [String:Any]);r["key_revision"] = 2;response["first_key_receipt"] = r }
    if mode == "nonce" { challenge["challenge_nonce"] = "noncanonical";response["challenge"] = challenge }
    if mode == "unsafe" { challenge["expires_at_ms"] = 9_007_199_254_740_992 as Int64;response["challenge"] = challenge }
    if mode == "policy" { var d = try #require(response["delegation"] as? [String:Any]);var p = try #require(d["policy"] as? [String:Any]);p["original_grant_expires_at_ms"] = 1;d["policy"] = p;response["delegation"] = d }
    if mode == "extra" { response["native_clock_permission"] = true }
    var bytes = try WidgetReauthorizationOperation.canonical(response)
    if mode == "duplicate" { bytes = Data(("{\"contract_version\":1," + String(decoding:bytes.dropFirst(),as:UTF8.self)).utf8) }
    var value:WidgetReauthorizationOperation.Challenge?
    do { value = try .parse(bytes,operationID:fixture.operation,receipt:fixture.receipt,
        nowMS:fixture.expiry-(mode == "late" ? 0 : 60_000),requestedUptime:100,uptime:101) } catch {}
    #expect((value != nil) == (mode == "producer"))
    if let value {
        #expect(value.isCurrent(nowMS:fixture.expiry-1,uptime:159))
        #expect(!value.isCurrent(nowMS:fixture.expiry,uptime:160))
        #expect(!value.isCurrent(nowMS:fixture.expiry-59_000,uptime:221))
    }
}
@MainActor final class WidgetReauthorizationFixture {
    enum Stage:String { case challenge,assertion,register,status }
    enum Failure:Error { case modeled }
    let producer:(data:Data,receipt:Data,operation:String,expiry:Int64)
    let key = Data(repeating:7,count:32).base64EncodedString()
    var bytes:Data?, owner = true, expired = false
    var replacementOperation: String?
    var hold:Stage?, fail:Stage?
    let latch = WidgetFirstKeyLatch()
    var events:[String] = []
    var calls:[Stage:Int] = [:]
    init() throws { producer = try reauthorizationProducer() }
    func record() throws -> WidgetReauthorizationOperation.Record? { try bytes.map { try JSONDecoder().decode(WidgetReauthorizationOperation.Record.self,from:$0) } }
    private func called(_ stage:Stage) async throws {
        calls[stage,default:0] += 1;events.append("effect."+stage.rawValue)
        if hold == stage { await latch.wait() }
        if fail == stage { throw Failure.modeled }
    }
    func ports() -> WidgetReauthorizationOperation.Ports {
        .init(load:{try self.record()},save:{self.bytes = try JSONEncoder().encode($0);self.events.append("store."+$0.phase.rawValue)},
            ownerCurrent:{self.owner},current:{ challenge in
                let expired = self.expired && challenge.operationID == self.producer.operation
                return self.owner && challenge.isCurrent(nowMS:self.producer.expiry-(expired ? 0 : 60_000),uptime:101)
            },newOperationID:{ self.replacementOperation ?? self.producer.operation },challenge:{ operation in
                try await self.called(.challenge)
                var response = try #require(JSONSerialization.jsonObject(with:self.producer.data) as? [String:Any])
                response["operation_id"] = operation
                return try .parse(WidgetReauthorizationOperation.canonical(response),operationID:operation,
                    receipt:self.producer.receipt,nowMS:self.producer.expiry-60_000,requestedUptime:100,uptime:101)
            },
            assertion:{key,hash in #expect(key == self.key && hash.count == 32);try await self.called(.assertion);return Data("MODEL assertion NOT Apple proof".utf8)},
            register:{_,_,_ in try await self.called(.register)},status:{_ in try await self.called(.status)})
    }
    var operationTimeMS: Int64 {
        Int64(producer.operation.prefix(13).filter { $0 != "-" }, radix: 16)!
    }

    func run(nowMS: Int64? = nil) async throws {
        try await WidgetReauthorizationOperation.run(key: key, receipt: producer.receipt,
            nowMS: nowMS ?? operationTimeMS, ports: ports())
    }
}

@Test(.isolatedClientResources) @MainActor func widgetReauthorizationReopensConfirmedExpiredOperationWithExistingKey() async throws {
    let original = try WidgetReauthorizationFixture()
    try await original.run()
    let restarted = try WidgetReauthorizationFixture()
    restarted.bytes = original.bytes
    restarted.expired = true
    restarted.replacementOperation = "018e1234-5678-7abc-9123-123456789abc"
    try await restarted.run()
    #expect(restarted.calls == [.challenge:1,.assertion:1,.register:1])
    #expect(try restarted.record()?.phase == .ready)
    #expect(try restarted.record()?.operationID == restarted.replacementOperation)
    #expect(try restarted.record()?.keyIdentifier == original.key)
}

@Test(.isolatedClientResources) @MainActor func widgetReauthorizationDoesNotReplaceExpiredUncertainSubmission() async throws {
    let original = try WidgetReauthorizationFixture()
    original.fail = .register
    do { try await original.run(); Issue.record("Expected an uncertain submission") } catch {}
    let restarted = try WidgetReauthorizationFixture()
    restarted.bytes = original.bytes
    restarted.expired = true
    restarted.replacementOperation = "018e1234-5678-7abc-9123-123456789abc"
    do { try await restarted.run(); Issue.record("An expired uncertain submission must close") } catch {}
    #expect(restarted.calls.isEmpty)
    #expect(try restarted.record()?.phase == .registrationStarted)
    #expect(try restarted.record()?.operationID == original.producer.operation)
}

@Test(.isolatedClientResources, arguments: ["ready", "writeInterrupted", "statusLost", "ownerLost", "otherPublication", "expired"])
@MainActor func widgetReauthorizationAfterNonceExpiryComparesOnlyThePreviouslySubmittedOriginal(_ mode: String) async throws {
    let initial = try WidgetReauthorizationFixture()
    initial.fail = .register
    do {
        try await WidgetReauthorizationOperation.run(key: initial.key, receipt: initial.producer.receipt,
            priorProjectPublication: "predecessor", ports: initial.ports())
        Issue.record("Expected an uncertain submission")
    } catch {}
    let resumed = try WidgetReauthorizationFixture()
    resumed.bytes = initial.bytes
    resumed.expired = true
    if mode == "statusLost" { resumed.fail = .status }
    if mode == "ownerLost" { resumed.hold = .status }
    var ports = resumed.ports()
    ports.canCompareSubmittedStatus = { $0.operationID == initial.producer.operation && mode != "expired" }
    let publication = mode == "writeInterrupted" ? initial.producer.operation :
        (mode == "otherPublication" ? "unrelated" : "predecessor")
    let task = Task {
        try await WidgetReauthorizationOperation.run(key: resumed.key, receipt: resumed.producer.receipt,
            priorProjectPublication: publication, ports: ports)
    }
    if mode == "ownerLost" {
        await resumed.latch.awaitEntry()
        resumed.owner = false
        resumed.latch.release()
    }
    let success = mode == "ready" || mode == "writeInterrupted"
    do { try await task.value; #expect(success) } catch { #expect(!success) }
    if mode == "expired" || mode == "otherPublication" { #expect(resumed.calls.isEmpty) }
    else { #expect(resumed.calls == [.status: 1]) }
    let result = try #require(try resumed.record())
    #expect(result.operationID == initial.producer.operation)
    #expect(result.phase == (success ? .ready : .registrationStarted))
    #expect((result.proof == nil) == success)
    if !success { #expect(initial.bytes == resumed.bytes) }
}
@Test(.isolatedClientResources) @MainActor func widgetReauthorizationOwnsEachPhaseWithoutGeneratingAnotherKey() async throws {
    let f = try WidgetReauthorizationFixture();try await f.run()
    #expect(f.events == ["store.challengeStarted","effect.challenge","store.challengeReceived","store.assertionStarted","effect.assertion","store.assertionReady","store.registrationStarted","effect.register","store.ready"])
    #expect(f.calls[.challenge] == 1 && f.calls[.assertion] == 1 && f.calls[.register] == 1)
    let restarted = try WidgetReauthorizationFixture();restarted.bytes = f.bytes;try await restarted.run()
    #expect(restarted.calls == [.status:1])
    restarted.expired = true
    do { try await restarted.run();Issue.record("Expired original status must close") } catch {}
    #expect(restarted.calls == [.status:1])
}
@Test(.isolatedClientResources,arguments:[WidgetReauthorizationFixture.Stage.challenge,.assertion,.register])
@MainActor func widgetReauthorizationWithdrawalDuringAwaitCannotStartTheNextEffect(_ stage:WidgetReauthorizationFixture.Stage) async throws {
    let f = try WidgetReauthorizationFixture();f.hold = stage
    let task = Task { try await f.run() };await f.latch.awaitEntry();f.owner = false;f.latch.release()
    do { try await task.value;Issue.record("Withdrawn owner must close") } catch {}
    if stage == .challenge { #expect(f.calls[.assertion] == nil) }
    if stage == .assertion { #expect(f.calls[.register] == nil);#expect(try f.record()?.phase == .assertionReady) }
    let restarted = try WidgetReauthorizationFixture();restarted.bytes = f.bytes
    if stage != .register {
        do { try await restarted.run();Issue.record("Cold SDK phase must not resume") } catch {}
        #expect(restarted.calls.isEmpty)
    }
}
@Test(.isolatedClientResources,arguments:[WidgetReauthorizationFixture.Stage.challenge,.assertion,.register])
@MainActor func widgetReauthorizationUnknownOutcomeNeverRepeatsNonceAssertionOrSubmit(_ stage:WidgetReauthorizationFixture.Stage) async throws {
    let f = try WidgetReauthorizationFixture();f.fail = stage
    do { try await f.run();Issue.record("Expected modeled unknown") } catch {}
    let restarted = try WidgetReauthorizationFixture();restarted.bytes = f.bytes
    do { try await restarted.run() } catch {}
    #expect(restarted.calls[.challenge] == nil && restarted.calls[.assertion] == nil && restarted.calls[.register] == nil)
    #expect(restarted.calls[.status] == (stage == .register ? 1 : nil))
}

@Test(.isolatedClientResources)
@MainActor func widgetReauthorizationRetriesChallengeOnlyAfterReservationExpires() async throws {
    let original = try WidgetReauthorizationFixture()
    original.fail = .challenge
    await #expect(throws: WidgetReauthorizationFixture.Failure.modeled) { try await original.run() }
    #expect(try original.record()?.phase == .challengeStarted)

    let restarted = try WidgetReauthorizationFixture()
    restarted.bytes = original.bytes
    restarted.replacementOperation = "018e1234-5678-7abc-9123-123456789abc"
    await #expect(throws: WidgetReauthorizationOperation.Failure.unknown) {
        try await restarted.run(nowMS: original.operationTimeMS + 149_999)
    }
    #expect(restarted.calls.isEmpty)

    try await restarted.run(nowMS: original.operationTimeMS + 150_000)
    #expect(restarted.calls == [.challenge: 1, .assertion: 1, .register: 1])
    #expect(try restarted.record()?.phase == .ready)
    #expect(try restarted.record()?.operationID == restarted.replacementOperation)
    #expect(try restarted.record()?.keyIdentifier == original.key)
}

@Test(.isolatedClientResources, arguments: [WidgetReauthorizationOperation.Phase.challengeReceived, .assertionStarted, .assertionReady])
@MainActor func widgetReauthorizationReplacesOnlyExpiredUnsentAttempts(_ phase: WidgetReauthorizationOperation.Phase) async throws {
    let source = try WidgetReauthorizationFixture()
    source.fail = .assertion
    await #expect(throws: WidgetReauthorizationFixture.Failure.modeled) { try await source.run() }
    var record = try #require(try source.record())
    record.phase = phase
    if phase == .assertionReady { record.proof = Data("discarded model proof".utf8) }
    let retry = try WidgetReauthorizationFixture()
    retry.bytes = try JSONEncoder().encode(record)
    retry.replacementOperation = "018e1234-5678-7abc-9123-123456789abc"
    let earliest = source.operationTimeMS + 150_000

    // A live nonce, different publication or incomplete reservation never authorizes recovery.
    await #expect(throws: WidgetReauthorizationOperation.Failure.unknown) { try await retry.run(nowMS: earliest) }
    retry.expired = true
    await #expect(throws: WidgetReauthorizationOperation.Failure.unknown) { try await retry.run(nowMS: earliest - 1) }
    await #expect(throws: WidgetReauthorizationOperation.Failure.unknown) {
        try await WidgetReauthorizationOperation.run(key: retry.key, receipt: retry.producer.receipt,
            priorProjectPublication: retry.replacementOperation, nowMS: earliest, ports: retry.ports())
    }
    #expect(retry.calls.isEmpty)
    try await retry.run(nowMS: earliest)
    #expect(retry.calls == [.challenge: 1, .assertion: 1, .register: 1])
    #expect(try retry.record()?.operationID == retry.replacementOperation)
    #expect(try retry.record()?.keyIdentifier == source.key)
    #expect(try retry.record()?.phase == .ready)
    #expect(try retry.record()?.proof == nil)
}

@Test(.isolatedClientResources, arguments: ["verified", "unknown", "different", "http", "pair", "key", "credential"])
@MainActor func widgetFirstKeyNewOriginRequiresFreshChallengeAndStableServerScope(_ mode: String) async throws {
    let source = WidgetFirstKeyFixture()
    source.failedWrite = .registrationStarted
    await #expect(throws: WidgetFirstKeyFixture.Injected.write) {
        try await WidgetFirstKeyOperation.run(source.ports())
    }
    let prior = try #require(try source.record())
    #expect(prior.phase == .proofReady)
    let next = WidgetFirstKeyFixture()
    next.bytes = source.bytes
    next.pairingBinding = Data(repeating: 3, count: 32)
    next.operationID = "12345678-1234-4234-8234-123456789aba"
    next.currentWall = prior.challenge.expiresAtMS
    next.challengeWall = next.currentWall
    if mode == "pair" { next.generation = "other" }
    if mode == "key" { next.thumbprint = String(repeating: "5", count: 64) }
    if mode == "credential" { next.credential = "other" }
    let origin = try #require(URL(string: mode == "http" ? "http://new.invalid" : "https://new.invalid"))
    let verified = mode == "unknown" ? nil : (mode == "different" ? URL(string: "https://other.invalid") : origin)
    var ports = next.ports()
    ports.canReplaceExpiredUnsubmittedAttempt = { expired, retry in
        next.currentWall >= retry && expired.permitsFreshChallenge(binding: next.pairingBinding,
            clientURL: origin, verifiedOrigin: verified)
    }
    if mode == "verified" {
        try await WidgetFirstKeyOperation.run(ports)
        #expect(next.calls == [.challenge: 1, .generate: 1, .attest: 1, .register: 1])
        #expect(try next.record()?.replacesUnsubmittedOperationID == prior.challenge.operationID)
    } else {
        await #expect(throws: WidgetFirstKeyOperation.Failure.self) { try await WidgetFirstKeyOperation.run(ports) }
        #expect(next.bytes == source.bytes)
        #expect(next.calls == (["pair", "key", "credential"].contains(mode) ? [.challenge: 1] : [:]))
    }
}

@Test(.isolatedClientResources, arguments: ["expired", "same", "unknown", "sameKey", "sameOperation", "pair", "live", "corrupt"])
@MainActor func widgetReauthorizationKeepsUncertainLegacyJournalUnlessKeyWasReplaced(_ mode: String) async throws {
    let fixture = try WidgetReauthorizationFixture()
    fixture.fail = .register
    await #expect(throws: WidgetReauthorizationFixture.Failure.modeled) { try await fixture.run() }
    var prior = try #require(try fixture.record())
    #expect(prior.phase == .registrationStarted)
    var fields = try #require(JSONSerialization.jsonObject(with: prior.receipt) as? [String: Any])
    if mode != "same" && mode != "sameOperation" { fields["operation_id"] = "12345678-1234-4234-8234-123456789aba" }
    if mode == "pair" { fields["pairing_generation"] = "other" }
    let key = mode == "same" || mode == "sameKey" ? fixture.key : Data(repeating: 8, count: 32).base64EncodedString()
    let receipt = try WidgetReauthorizationOperation.canonical(fields)
    if mode == "corrupt" {
        prior = .init(operationID: prior.operationID, keyIdentifier: prior.keyIdentifier, receipt: Data(),
                      phase: prior.phase, challenge: prior.challenge, proof: prior.proof)
    }
    func load() throws -> WidgetReauthorizationOperation.Record? {
        try WidgetReauthorizationOperation.legacyRecord(prior, key: key, receipt: receipt, replaced: mode != "unknown",
            nowMS: mode == "live" ? 0 : Int64.max)
    }
    if mode == "expired" {
        #expect(try load() == nil)
    } else if mode == "same" {
        #expect(try load()?.phase == .registrationStarted)
    } else {
        #expect(throws: (any Error).self) { try load() }
    }
}

@Test(.isolatedClientResources, arguments: ["statusRecovered", "expired", "expiredUnsubmitted", "ownerGone"])
@MainActor func widgetFirstKeyStatusConflictNeverReplaysTheProof(_ mode: String) async throws {
    let source = WidgetFirstKeyFixture()
    source.failedWrite = .registrationStarted
    await #expect(throws: WidgetFirstKeyFixture.Injected.write) { try await WidgetFirstKeyOperation.run(source.ports()) }
    let prior = try #require(try source.record())
    #expect(prior.phase == .proofReady)
    let retry = WidgetFirstKeyFixture()
    retry.bytes = source.bytes
    retry.replaceExpiredUnsubmittedAttempt = true
    if mode != "expiredUnsubmitted" {
        retry.failure = .register
        await #expect(throws: WidgetFirstKeyFixture.Injected.unavailable) {
            try await WidgetFirstKeyOperation.run(retry.ports())
        }
        let spent = retry.bytes
        retry.statusConflict = true
        do {
            try await WidgetFirstKeyOperation.run(retry.ports())
            Issue.record("Expected an unavailable original operation")
        } catch DJConnectError.server(statusCode: 409, message: _) {}
        #expect(retry.bytes == spent)
        #expect(retry.calls == [.register: 1, .status: 1])
        retry.failure = nil
        retry.statusConflict = false
    }
    if mode == "statusRecovered" {
        try await WidgetFirstKeyOperation.run(retry.ports())
        #expect(try retry.record()?.phase == .registered)
        #expect(retry.calls == [.register: 1, .status: 2])
        return
    }
    retry.currentWall = prior.challenge.expiresAtMS
    retry.challengeWall = retry.currentWall
    retry.operationID = "12345678-1234-4234-8234-123456789aba"
    retry.key = Data(repeating: 9, count: 32).base64EncodedString()
    retry.owner = mode != "ownerGone"
    var ports = retry.ports()
    ports.canReplaceExpiredSubmittedAttempt = { record, retryAfter in
        retry.owner && retry.currentWall >= retryAfter && record.phase == .registrationStarted && record.receipt == nil
    }
    if mode == "ownerGone" {
        await #expect(throws: WidgetFirstKeyOperation.Failure.closed) { try await WidgetFirstKeyOperation.run(ports) }
        #expect(retry.calls == [.register: 1, .status: 1])
        return
    }
    try await WidgetFirstKeyOperation.run(ports)
    let next = try #require(try retry.record())
    #expect(next.phase == .registered && next.keyIdentifier != prior.keyIdentifier)
    #expect(next.replacesUnsubmittedOperationID == prior.challenge.operationID)
    #expect(retry.calls[.challenge] == 1 && retry.calls[.attest] == 1)
    #expect(retry.calls[.register] == (mode == "expiredUnsubmitted" ? 1 : 2))
    #expect(retry.calls[.status, default: 0] == (mode == "expiredUnsubmitted" ? 0 : 1))
}

@Test(.isolatedClientResources)
@MainActor func acknowledgedWidgetSuccessorRetainsPredecessorAfterRestart() async throws {
    let source = try WidgetReauthorizationFixture()
    let rejected = "018e1234-5678-7abc-9123-123456789abc"
    try await WidgetReauthorizationOperation.run(key: source.key, receipt: source.producer.receipt,
        priorProjectPublication: rejected, ports: source.ports())

    let restarted = try WidgetReauthorizationFixture()
    restarted.bytes = source.bytes
    restarted.expired = true
    let publication = source.producer.operation
    let acknowledged = try await WidgetReauthorizationOperation.run(key: restarted.key,
        receipt: restarted.producer.receipt, priorProjectPublication: publication,
        replacingProjectPublication: rejected, ports: restarted.ports())

    #expect(acknowledged.acknowledgedPredecessor(of: publication, key: restarted.key,
        receipt: restarted.producer.receipt) == rejected)
    #expect(restarted.events.isEmpty)
    #expect(acknowledged.acknowledgedPredecessor(of: rejected, key: restarted.key,
        receipt: restarted.producer.receipt) == nil)
    #expect(acknowledged.acknowledgedPredecessor(of: publication, key: restarted.key,
        receipt: Data("another receipt".utf8)) == nil)
    var pending = acknowledged
    pending.phase = .registrationStarted
    #expect(pending.acknowledgedPredecessor(of: publication, key: restarted.key,
        receipt: restarted.producer.receipt) == nil)
}
