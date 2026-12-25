import Foundation
import CryptoKit
import Testing
@testable import DJConnectCore
@testable import DJConnectUI

@Test(.isolatedClientResources) @MainActor func liveActivityConsentRestartBeforeFirstReadAllowsANewExplicitChoice() throws {
    let name = "activity-before-first-read-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set("synthetic-install", forKey: "DJConnectHAInstallID")
    func start() -> DJConnectAppModel {
        DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(token: "synthetic-token"),
                          startBackgroundTasks: false)
    }
    let first = start()
    first.setNativePushAllowed(true, for: .liveActivityUpdate)
    let old = try #require(first.nativePushConsentGeneration(.liveActivityUpdate))
    first.markInactiveSession()
    // No read completed and the original foreground permission is gone.
    let restored = start()
    defer { restored.markInactiveSession() }
    restored.setNativePushAllowed(false, for: .liveActivityUpdate)
    #expect(!restored.nativePushAllowed(.liveActivityUpdate))
    #expect(defaults.data(forKey: "DJConnectLiveActivityConsentIntent.v1") == nil)
    restored.setNativePushAllowed(true, for: .liveActivityUpdate)
    let replacement = try #require(restored.nativePushConsentGeneration(.liveActivityUpdate))
    #expect(replacement != old)
    let data = try #require(defaults.data(forKey: "DJConnectLiveActivityConsentIntent.v1"))
    var choice = try JSONDecoder().decode(DJConnectAppModel.LiveActivityConsentIntent.self, from: data)
    #expect(choice.enabled && choice.operationID == replacement && choice.expectedRevision == nil)
    let empty = DJConnectClient.LiveActivityPushConsent(enabled: false, revision: 0,
        epoch: String(repeating: "a", count: 64), operationID: nil, activityTransportEpoch: nil)
    let stale = choice.reconcile(empty, freshChoice: false)
    #expect(stale == .superseded)
    let current = choice.reconcile(empty, freshChoice: true)
    #expect(current == .submit)
}

@Test @MainActor func liveActivityConsentWithdrawsFromAnAlreadyEnabledBaseWhenReplacementNeverArrives() throws {
    typealias Intent = DJConnectAppModel.LiveActivityConsentIntent
    typealias Receipt = DJConnectClient.LiveActivityPushConsent
    let epoch = String(repeating: "c", count: 64), base = UUID(), on = UUID(), off = UUID()
    let observed = Receipt(enabled: true, revision: 5, epoch: epoch, operationID: base, activityTransportEpoch: nil)
    var next = Intent.choice(pairing: "pair", enabled: true, operationID: on, replacing: nil)
    let decision = next.reconcile(observed, freshChoice: true)
    #expect(decision == .submit)
    let withdrawal = Intent.choice(pairing: "pair", enabled: false, operationID: off, replacing: next)
    var retry = try JSONDecoder().decode(Intent.self, from: JSONEncoder().encode(withdrawal))
    let queued = retry.queueBehindWithdrawal(enabled: true, pairing: "pair")
    #expect(queued)
    for wrong in [
        Receipt(enabled: false, revision: 5, epoch: epoch, operationID: base, activityTransportEpoch: nil),
        Receipt(enabled: true, revision: 5, epoch: epoch, operationID: UUID(), activityTransportEpoch: nil),
        Receipt(enabled: true, revision: 4, epoch: epoch, operationID: base, activityTransportEpoch: nil),
        Receipt(enabled: true, revision: 5, epoch: epoch, operationID: base, activityTransportEpoch: epoch)
    ] {
        let rejected = retry.reconcile(wrong, freshChoice: false)
        #expect(rejected == .superseded)
    }
    let fence = retry.reconcile(observed, freshChoice: false)
    #expect(fence == .withdrawBeforeCommit && retry.operationID == off)
    let recognized = retry.reconcile(.init(enabled: false, revision: 6, epoch: epoch, operationID: off,
        activityTransportEpoch: nil), freshChoice: false)
    #expect(recognized == .confirm && retry.confirmedRevision == 6 && retry.enableAfterWithdrawal == true)
}

@Test @MainActor func liveActivityConsentLimitsAnInitialRetryToTheSameForegroundChoice() {
    let epoch = String(repeating: "e", count: 64)
    let operation = UUID(), attempt = UUID(), start = ContinuousClock.now
    let gesture = DJConnectAppModel.FreshLiveActivityChoice(pairing: "pair", attempt: attempt, operation: operation,
        expires: start.advanced(by: .seconds(90)))
    var pending = DJConnectAppModel.LiveActivityConsentIntent.choice(pairing: "pair", enabled: true,
        operationID: operation, replacing: nil)
    #expect(pending.canCancelUnsentEnable(pairing: "pair", operation: operation))
    #expect(!pending.canCancelUnsentEnable(pairing: "different", operation: operation))
    let another = DJConnectAppModel.LiveActivityConsentIntent.choice(pairing: "pair", enabled: true,
        operationID: UUID(), replacing: nil)
    #expect(!another.canCancelUnsentEnable(pairing: "pair", operation: operation))
    let legacy = DJConnectAppModel.LiveActivityConsentIntent(pairing: "pair", enabled: true, operationID: operation)
    #expect(!legacy.canCancelUnsentEnable(pairing: "pair", operation: operation))
    // The failed first GET supplied no authority. The next one must still
    // belong to this particular foreground and pairing.
    #expect(!gesture.permits(pending, attempt: UUID(), foreground: true, now: start))
    #expect(!gesture.permits(pending, attempt: attempt, foreground: false, now: start))
    #expect(!gesture.permits(pending, attempt: attempt, foreground: true, now: start.advanced(by: .seconds(90))))
    #expect(!gesture.permits(.init(pairing: "pair", enabled: true, operationID: UUID()),
                             attempt: attempt, foreground: true, now: start))
    #expect(!gesture.permits(.init(pairing: "other", enabled: true, operationID: operation),
                             attempt: attempt, foreground: true, now: start))
    let retry = gesture.permits(pending, attempt: attempt, foreground: true, now: start.advanced(by: .seconds(30)))
    let result = pending.reconcile(.init(enabled: false, revision: 0, epoch: epoch, operationID: nil,
                                         activityTransportEpoch: epoch), freshChoice: retry)
    #expect(result == .submit && pending.expectedEpoch == epoch)
    #expect(!pending.canCancelUnsentEnable(pairing: "pair", operation: operation))
    #expect(!pending.mayStartTarget(transportRequested: true, transportRunning: false))
    #expect(!pending.mayStartTarget(transportRequested: false, transportRunning: true))
    #expect(pending.mayStartTarget(transportRequested: false, transportRunning: false))
}

@Test @MainActor func liveActivityConsentWithdrawsUncertainEnableBeforeFollowingAnExplicitQueuedChoice() throws {
    typealias Intent = DJConnectAppModel.LiveActivityConsentIntent
    typealias Receipt = DJConnectClient.LiveActivityPushConsent
    let epoch = String(repeating: "a", count: 64), other = String(repeating: "b", count: 64)
    let on = UUID(), off = UUID()
    let pending = Intent(pairing: "pair", enabled: true, operationID: on,
                         expectedRevision: 0, expectedEpoch: epoch, activityTransportEpoch: epoch)
    var intent = Intent.choice(pairing: "pair", enabled: false, operationID: off, replacing: pending)
    let ignored = intent.queueBehindWithdrawal(enabled: true, pairing: "another-pair")
    #expect(!ignored && intent.enableAfterWithdrawal == nil)
    let queued = intent.queueBehindWithdrawal(enabled: true, pairing: "pair")
    #expect(queued && !intent.enabled && intent.operationID == off && intent.enableAfterWithdrawal == true)
    let original = try JSONDecoder().decode(Intent.self, from: JSONEncoder().encode(intent))
    let changed = intent.reconcile(.init(enabled: true, revision: 1, epoch: other, operationID: on,
        activityTransportEpoch: other), freshChoice: false)
    #expect(changed == .superseded)
    let unrelated = intent.reconcile(.init(enabled: true, revision: 1, epoch: epoch, operationID: UUID(),
        activityTransportEpoch: epoch), freshChoice: false)
    #expect(unrelated == .superseded)
    let empty = Receipt(enabled: false, revision: 0, epoch: epoch, operationID: nil, activityTransportEpoch: epoch)
    let fence = intent.reconcile(empty, freshChoice: false)
    #expect(fence == .withdrawBeforeCommit && intent.operationID == off)
    // OFF got there first, but its response was lost. Recognize it by GET.
    let fenced = intent.reconcile(.init(enabled: false, revision: 1, epoch: epoch, operationID: off,
        activityTransportEpoch: epoch), freshChoice: false)
    #expect(fenced == .confirm && intent.expectedRevision == 0 && intent.confirmedRevision == 1)
    // Or ON won the race. A subsequent GET proves the exact predecessor.
    var raced = original
    let withdraw = raced.reconcile(.init(enabled: true, revision: 1, epoch: epoch, operationID: on,
        activityTransportEpoch: epoch), freshChoice: false)
    #expect(withdraw == .submit && raced.expectedRevision == 1 && raced.operationID == off)
    let confirmed = raced.reconcile(.init(enabled: false, revision: 2, epoch: epoch, operationID: off,
        activityTransportEpoch: epoch), freshChoice: false)
    #expect(confirmed == .confirm && raced.enableAfterWithdrawal == true)
    var next = Intent.choice(pairing: "pair", enabled: true, operationID: UUID(), replacing: raced)
    #expect(next.previousOperationID == off && next.expectedRevision == 2 && next.expectedEpoch == epoch)
    let failed = next.reconcile(.init(enabled: false, revision: 0, epoch: other, operationID: nil,
        activityTransportEpoch: other), freshChoice: true)
    #expect(failed == .superseded)
    var cancelled = original
    let cancelledQueue = cancelled.queueBehindWithdrawal(enabled: false, pairing: "pair")
    #expect(cancelledQueue && cancelled.enableAfterWithdrawal == nil && cancelled.operationID == off)
}

@Test @MainActor func liveActivityConsentLegacyWithdrawalRequiresTheExactOrdinaryPredecessor() {
    typealias Intent = DJConnectAppModel.LiveActivityConsentIntent
    let epoch = String(repeating: "a", count: 64)
    for confirmed in [nil, Int64(7)] {
        let previous = Intent(pairing: "pair", enabled: true, operationID: UUID(),
                              expectedRevision: 6, confirmedRevision: confirmed)
        var off = Intent.choice(pairing: "pair", enabled: false, operationID: UUID(), replacing: previous)
        let wrong = off.reconcile(.init(enabled: true, revision: 7, epoch: epoch, operationID: UUID(),
            activityTransportEpoch: nil), freshChoice: false)
        #expect(wrong == .superseded && off.expectedEpoch == nil)
        let wrongLifetime = off.reconcile(.init(enabled: true, revision: 7, epoch: epoch,
            operationID: previous.operationID, activityTransportEpoch: epoch), freshChoice: false)
        #expect(wrongLifetime == .superseded && off.expectedEpoch == nil)
        let exact = off.reconcile(.init(enabled: true, revision: 7, epoch: epoch,
            operationID: previous.operationID, activityTransportEpoch: nil), freshChoice: false)
        #expect(exact == .submit && off.expectedEpoch == epoch && off.expectedRevision == 7)
    }
}

@Test @MainActor func liveActivityConsentRechecksExactOperationAndNeverRebindsAnOldIntent() throws {
    typealias Intent = DJConnectAppModel.LiveActivityConsentIntent
    typealias Receipt = DJConnectClient.LiveActivityPushConsent
    let first = String(repeating: "a", count: 64)
    let next = String(repeating: "b", count: 64)
    let operation = UUID()
    let empty = Receipt(enabled: false, revision: 0, epoch: first, operationID: nil, activityTransportEpoch: first)
    let replacement = Receipt(enabled: false, revision: 0, epoch: next, operationID: nil, activityTransportEpoch: next)
    let accepted = Receipt(enabled: true, revision: 1, epoch: first, operationID: operation, activityTransportEpoch: first)
    var pending = Intent(pairing: "original", enabled: true, operationID: operation)
    let withoutGesture = pending.reconcile(empty, freshChoice: false)
    #expect(withoutGesture == .superseded)
    let permitted = pending.reconcile(empty, freshChoice: true)
    #expect(permitted == .submit)
    #expect(pending.expectedRevision == 0 && pending.expectedEpoch == first && pending.activityTransportEpoch == first)
    let saved = try JSONEncoder().encode(pending)
    var resumed = try JSONDecoder().decode(Intent.self, from: saved)
    let unchanged = resumed.reconcile(empty, freshChoice: false)
    #expect(unchanged == .submit)
    let changed = resumed.reconcile(replacement, freshChoice: false)
    #expect(changed == .superseded)
    #expect(resumed == pending)
    // The response to a successful POST was lost. GET alone recognizes it.
    let recovered = resumed.reconcile(accepted, freshChoice: false)
    #expect(recovered == .confirm)
    #expect(resumed.confirmedRevision == 1)
    let confirmed = resumed.reconcile(accepted, freshChoice: false)
    #expect(confirmed == .confirm)
    for other in [empty, replacement,
        Receipt(enabled: true, revision: 1, epoch: next, operationID: operation, activityTransportEpoch: next),
        Receipt(enabled: true, revision: 1, epoch: first, operationID: UUID(), activityTransportEpoch: first),
        Receipt(enabled: true, revision: 1, epoch: first, operationID: operation, activityTransportEpoch: nil),
        Receipt(enabled: false, revision: 2, epoch: first, operationID: UUID(), activityTransportEpoch: first)] {
        let result = resumed.reconcile(other, freshChoice: false)
        #expect(result == .superseded)
    }
    let offIntent = Intent.choice(pairing: "original", enabled: false, operationID: UUID(), replacing: resumed)
    // GET was unavailable when the switch changed. Only the exact predecessor
    // can still admit this request on the next foreground read.
    var withdrawal = try JSONDecoder().decode(Intent.self, from: JSONEncoder().encode(offIntent))
    let wrong = withdrawal.reconcile(.init(enabled: true, revision: 1, epoch: first,
        operationID: UUID(), activityTransportEpoch: first), freshChoice: false)
    #expect(wrong == .superseded)
    let off = withdrawal.reconcile(accepted, freshChoice: false)
    #expect(off == .submit && withdrawal.expectedRevision == 1)
    let moved = withdrawal.reconcile(replacement, freshChoice: false)
    #expect(moved == .superseded)
    let rejected = withdrawal.reconcile(.init(enabled: false, revision: 2, epoch: first,
        operationID: withdrawal.operationID, activityTransportEpoch: first), freshChoice: false)
    #expect(rejected == .confirm)
}

@Test @MainActor func liveActivityConsentMigratesOnlyAnExactAcknowledgedLegacyChoice() throws {
    let operation = UUID()
    let epoch = String(repeating: "c", count: 64)
    let ordinary = DJConnectClient.LiveActivityPushConsent(enabled: true, revision: 1, epoch: epoch,
        operationID: operation, activityTransportEpoch: nil)
    let bytes = try JSONSerialization.data(withJSONObject: ["pairing": "original", "enabled": true,
        "operationID": operation.uuidString, "expectedRevision": 0, "confirmedRevision": 1])
    let saved = try JSONDecoder().decode(DJConnectAppModel.LiveActivityConsentIntent.self, from: bytes)
    var legacy = saved
    let duplicate = legacy.reconcile(.init(enabled: true, revision: 1, epoch: epoch,
        operationID: UUID(), activityTransportEpoch: nil), freshChoice: false)
    #expect(duplicate == .superseded)
    let widget = legacy.reconcile(.init(enabled: true, revision: 1, epoch: epoch,
        operationID: operation, activityTransportEpoch: epoch), freshChoice: false)
    #expect(widget == .superseded)
    let identical = legacy.reconcile(ordinary, freshChoice: false)
    #expect(identical == .confirm && legacy.expectedEpoch == epoch)
    var uncertain = saved
    uncertain.confirmedRevision = nil
    let pending = uncertain.reconcile(ordinary, freshChoice: false)
    #expect(pending == .superseded)
    let reset = uncertain.reconcile(.init(enabled: false, revision: 0, epoch: epoch,
        operationID: nil, activityTransportEpoch: nil), freshChoice: false)
    #expect(reset == .superseded)
}

/// Every positive case below is an explicitly MODELED original admission with
/// URLProtocol-only paired responses. It is not a native clock/consent factory.
private final class SurfaceOwnerFixtureAnchor: NSObject {}
private final class OwnerGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [@Sendable () -> Void] = []
    private var released = false
    func hold(_ body: @escaping @Sendable () -> Void) {
        let now = lock.withLock { if released { return true }; pending.append(body); return false }
        if now { body() }
    }
    func release() { let bodies = lock.withLock { released = true; let p = pending; pending = []; return p }; bodies.forEach { $0() } }
}
private final class OwnerFixture: @unchecked Sendable {
    let host = "pushowner-" + UUID().uuidString.lowercased() + ".test"
    var url: URL { URL(string: "http://" + host)! }
    let gate: OwnerGate?
    let gatedPart: String?
    let uncertain: Bool
    let receiptPlatform: String
    let expiry = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
    private let lock = NSLock()
    private var captures: [URLRequest] = []
    private var cancellations: [String] = []
    init(gatedPart: String? = nil, uncertain: Bool = false, receiptPlatform: String = "ios") {
        self.receiptPlatform = receiptPlatform
        self.gatedPart = gatedPart; self.gate = gatedPart == nil ? nil : OwnerGate(); self.uncertain = uncertain
        OwnerProtocol.add(self)
    }
    func close() { gate?.release(); OwnerProtocol.remove(host) }
    var requests: [URLRequest] { lock.withLock { captures } }
    var stops: [String] { lock.withLock { cancellations } }
    func record(_ r: URLRequest) { lock.withLock { captures.append(r) } }
    func stop(_ r: URLRequest) { lock.withLock { cancellations.append(r.url!.lastPathComponent) } }
    func client() -> DJConnectClient {
        let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [OwnerProtocol.self]
        c.httpAdditionalHeaders = ["X-Ambient": "must-not-leave"]
        return DJConnectClient(baseURL: url, identity: identity(), tokenStore: DJConnectInMemoryTokenStore(token: "synthetic-paired-token"), session: URLSession(configuration: c))
    }
    func identity() -> DJConnectIdentity { .init(deviceID: "djconnect-ios-ABCDEF123456", deviceName: "Model", clientType: .ios, firmware: "4.0.0", platform: .ios) }
    func scope(_ binding: String = "model-profile") throws -> DJConnectSurfacePushTaskOwner.Scope {
        try #require(.init(installation: "model-installation", binding: binding, sessionID: "model-session", origin: url,
                          deviceID: identity().deviceID, clientType: "ios"))
    }
    func response(_ request: URLRequest) throws -> (Data, Int) {
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let part = request.url!.lastPathComponent
        let op = body["operation_id"] as? String ?? "00000000-0000-7000-8000-000000000001"
        let context = "djcctx_" + String(repeating: "A", count: 43)
        let purpose = "djcpref_" + String(repeating: "A", count: 43)
        let expected = body["expected_registration"] as? [String: Any]
        let revision = (expected?["revision"] as? Int ?? 0) + 1
        let receipt: [String: Any] = ["registration_id": "model-reg", "generation": "model-generation", "revision": revision,
            "state": "registered", "expires_at_ms": expiry, "token_role": "widget", "platform": receiptPlatform, "last_error": NSNull(), "cache_policy": "private,no-store"]
        let operation: [String: Any] = ["contract_version": 1, "operation_id": op, "operation_epoch": "model-epoch",
            "phase": "confirmed", "expires_at_ms": expiry, "result_available": false, "response_status": 200, "error": NSNull()]
        let result: [String: Any]
        switch part {
        case "context": result = ["success": true, "available": true, "contract_version": 3,
            "context_handle": context, "operation_id": op, "purpose_ref": purpose, "expires_at_ms": expiry,
            "context_expires_at_ms": expiry - 30_000, "purpose_remaining_at_original_start_ms": 60_000,
            "context_remaining_at_original_start_ms": 30_000, "cache_policy": "private,no-store"]
        case "register":
            if uncertain { return (Data(#"{"success":false,"error":"model_uncertain"}"#.utf8), 503) }
            result = ["contract_version": 3, "context_handle": context, "operation_id": op, "purpose_ref": purpose,
                "success": true, "replayed": false, "operation": operation, "registration": receipt,
                "background_read": ["credential": "djcsurface_" + String(repeating: "A", count: 43), "expires_at_ms": expiry,
                    "registration_id": "model-reg", "scope": "exact_original_surface_read_only", "cache_policy": "private,no-store"]]
        case "status": result = ["success": true, "contract_version": 1, "registration": receipt]
        case "retained-authorize":
            result = ["success": true, "contract_version": 1, "registration_id": "model-reg",
                "credential": "djcretained_" + String(repeating: "A", count: 43),
                "expires_at_ms": expiry, "projection_version": 4, "cache_policy": "private,no-store"]
        case "read":
            #if SWIFT_PACKAGE
            let bundle = Bundle.module
            #else
            let bundle = Bundle(for: SurfaceOwnerFixtureAnchor.self)
            #endif
            let path = try #require(bundle.url(forResource: "surface-push-core-12675bc-http", withExtension: "json", subdirectory: "Fixtures")
                ?? bundle.url(forResource: "surface-push-core-12675bc-http", withExtension: "json"))
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
            let entry = (root["cases"] as! [[String: Any]]).first { $0["kind"] as? String == "read" && $0["status"] as? Int == 200 }!
            var copied = entry["response_body"] as! [String: Any]
            copied["registration"] = receipt
            result = copied // Synthetic owner model; retained projection times are NOT rewritten.
        default: result = ["success": true, "replayed": false, "operation": operation, "registration": receipt]
        }
        return (try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), 200)
    }
}
private final class OwnerProtocol: URLProtocol, @unchecked Sendable {
    static let registryLock = NSLock()
    nonisolated(unsafe) static var fixtures: [String: OwnerFixture] = [:]
    let stateLock = NSLock(); var stopped = false
    static func add(_ fixture: OwnerFixture) { registryLock.withLock { fixtures[fixture.host] = fixture } }
    static func remove(_ host: String) { _ = registryLock.withLock { fixtures.removeValue(forKey: host) } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasPrefix("pushowner-") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let fixture = Self.registryLock.withLock({ Self.fixtures[request.url!.host!] }) else { return }
        var captured = request
        if captured.httpBody == nil, let stream = captured.httpBodyStream {
            stream.open(); defer { stream.close() }; var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
            while true { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) }
            captured.httpBody = data
        }
        fixture.record(captured)
        do {
            let (data, code) = try fixture.response(captured)
            let deliver: @Sendable () -> Void = { [self] in
                guard !stateLock.withLock({ stopped }) else { return }
                let headers = ["Content-Type": "application/json", "Cache-Control": "private,no-store", "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff"]
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
            }
            if fixture.gatedPart == captured.url!.lastPathComponent { fixture.gate!.hold(deliver) } else { deliver() }
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {
        stateLock.withLock { stopped = true }
        Self.registryLock.withLock { Self.fixtures[request.url!.host!]?.stop(request) }
    }
}

@Suite(.serialized) @MainActor struct SurfacePushTaskOwnerTests {
    typealias Owner = DJConnectSurfacePushTaskOwner
    private func candidate(_ byte: UInt8 = 1) throws -> Owner.Candidate {
        try #require(.init(role: .widget, token: Data(repeating: byte, count: 32), platform: "ios", osVersion: "26.0",
            environment: "sandbox", target: ["instance_id": "model-native-instance", "app_bundle_id": "dev.djconnect.ios",
                "extension_bundle_id": "dev.djconnect.ios.track-insight-widget", "widget_kind": "DJConnectSessionWidget"]))
    }
    private func admission(_ lifetime: Int64 = 5_000) -> Owner.Admission {
        .init(modelConsent: ["background_read": true, "os_snapshot_cache": true, "locked_display": false,
            "external_push_content": false, "allow_remote_start": false], current: { true }, modelBounds: { context, start in
                // ASSUMED equal-clock MODEL only, not qualified physical/native rate.
                (start.advanced(by: .milliseconds(min(lifetime, context.purposeRemainingAtOriginalStartMS))),
                 start.advanced(by: .milliseconds(min(lifetime, context.contextRemainingAtOriginalStartMS))))
            })
    }
    private func settle(_ owner: Owner) async throws {
        for _ in 0..<200 where owner.hasOwnedTask { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!owner.hasOwnedTask)
    }
    @Test(.isolatedClientResources) func publicFactoryAndActivityRoleRemainClosedWithZeroWireCalls() async throws {
        let f = OwnerFixture(); defer { f.close() }
        for role in [Owner.Role.widget, .liveActivityUpdate] {
            let owner = Owner(role: role); owner.bind(try f.scope())
            let c = try candidate()
            if role == .widget { owner.observe(c) } else {
                owner.observe(try #require(.init(role: role, token: c.token, platform: "ios", osVersion: "26.0", environment: "sandbox",
                    target: ["instance_id": "local", "app_bundle_id": "dev.djconnect.ios", "activity_id": "native", "attributes_type": "DJConnectSessionLiveActivityAttributes"])))
            }
            owner.register(using: f.client(), observationGeneration: owner.observationGeneration)
            #expect(owner.phase == (role == .widget ? .admissionUnavailable : .profileUnavailable))
            #expect(!owner.hasReadCustody && !owner.hasOwnedTask)
        }
        #expect(f.requests.isEmpty)
    }
    @Test(.isolatedClientResources) func modeledV3OneOperationRotationAndOriginalExpiry() async throws {
        let f = OwnerFixture(); defer { f.close() }; let a = admission()
        let owner = Owner(role: .widget, modelProvider: { _,_ in a }); defer { owner.withdrawLocally() }
        owner.bind(try f.scope()); owner.observe(try candidate()); let client = f.client()
        owner.register(using: client, observationGeneration: owner.observationGeneration); try await settle(owner)
        #expect(owner.phase == .registered && owner.hasReadCustody && owner.coordinate?.revision == 1)
        owner.register(using: client, observationGeneration: owner.observationGeneration); try await settle(owner)
        #expect(f.requests.count == 2)
        owner.observe(try candidate(2)); #expect(!owner.hasReadCustody)
        owner.register(using: client, observationGeneration: owner.observationGeneration); try await settle(owner)
        #expect(owner.coordinate?.revision == 2 && owner.hasReadCustody)
        let bodies = try f.requests.map { try #require(JSONSerialization.jsonObject(with: $0.httpBody!) as? [String: Any]) }
        #expect(bodies.allSatisfy { $0["contract_version"] as? Int == 3 })
        #expect(bodies[0]["operation_id"] as? String == bodies[1]["operation_id"] as? String)
        #expect(bodies[2]["operation_id"] as? String == bodies[3]["operation_id"] as? String)
        #expect(bodies[0]["operation_id"] as? String != bodies[2]["operation_id"] as? String)
        #expect((bodies[3]["expected_registration"] as? [String: Any])?["revision"] as? Int == 1)
    }
    @Test(.isolatedClientResources) func retainedReadStopsWhenExplicitGrantIsWithdrawnDuringAuthorization() async throws {
        let fixture = OwnerFixture(gatedPart: "retained-authorize")
        defer { fixture.close() }
        let originalAdmission = admission()
        let owner = Owner(role: .widget, modelProvider: { _, _ in originalAdmission })
        defer { owner.withdrawLocally() }
        owner.bind(try fixture.scope())
        owner.observe(try candidate())
        owner.register(using: fixture.client(), observationGeneration: owner.observationGeneration)
        try await settle(owner)
        try #require(owner.hasReadCustody)

        let grant = DJConnectRetainedWidgetGrant(id: "model-grant", sessionID: "model-session",
            bindingID: "model-binding", generation: "model-grant-generation")
        let denied = try await owner.readRetainedWidget(grant, grantIsCurrent: { false })
        #expect(denied == nil)
        #expect(fixture.requests.count == 2)

        var explicitGrantIsCurrent = true
        let request = Task {
            try await owner.readRetainedWidget(grant, grantIsCurrent: { explicitGrantIsCurrent })
        }
        for _ in 0..<100 where fixture.requests.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        let authorization = try #require(fixture.requests.last)
        #expect(authorization.url?.lastPathComponent == "retained-authorize")
        let bytes = try #require(authorization.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(body["grant_id"] as? String == "model-grant")
        #expect(body["registration_id"] as? String == owner.coordinate?.registration_id)

        explicitGrantIsCurrent = false
        fixture.gate?.release()
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(fixture.requests.count == 3)
        #expect(!owner.hasOwnedTask)
    }
    @Test(.isolatedClientResources, arguments: ["context", "register"]) func modeledWithdrawalCancelsHTTPAndRejectsLateABA(_ part: String) async throws {
        let f = OwnerFixture(gatedPart: part); defer { f.close() }; let a = admission()
        let owner = Owner(role: .widget, modelProvider: { _,_ in a })
        let original = try f.scope(); owner.bind(original); owner.observe(try candidate())
        let old = owner.observationGeneration
        owner.register(using: f.client(), observationGeneration: old)
        for _ in 0..<100 where !f.requests.contains(where: { $0.url!.lastPathComponent == part }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.requests.contains { $0.url!.lastPathComponent == part })
        owner.bind(try f.scope("other")); owner.bind(original)
        #expect(!owner.hasReadCustody && !owner.hasOwnedTask)
        for _ in 0..<100 where !f.stops.contains(part) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.stops.contains(part)) // Real Foundation cancellation BEFORE release.
        f.gate!.release(); try await Task.sleep(for: .milliseconds(50))
        #expect(owner.coordinate == nil && !owner.hasReadCustody)
        let count = f.requests.count
        owner.observe(try candidate()); owner.register(using: f.client(), observationGeneration: old)
        try await Task.sleep(for: .milliseconds(30)); #expect(f.requests.count == count)
    }
    @Test(.isolatedClientResources) func modeledUnknownNeverReplaysOnPollingOrTokenRotation() async throws {
        let f = OwnerFixture(uncertain: true); defer { f.close() }; let a = admission()
        let owner = Owner(role: .widget, modelProvider: { _,_ in a }); defer { owner.withdrawLocally() }
        owner.bind(try f.scope()); owner.observe(try candidate()); let client = f.client()
        owner.register(using: client, observationGeneration: owner.observationGeneration); try await settle(owner)
        #expect(owner.phase == .uncertain && owner.uncertainOperationID != nil && !owner.hasReadCustody)
        for byte in [UInt8(1),2,3] { owner.observe(try candidate(byte)); owner.register(using: client, observationGeneration: owner.observationGeneration) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(f.requests.filter { $0.url!.lastPathComponent == "register" }.count == 1)
    }
    @Test(.isolatedClientResources) func modeledEarlierPinExpiresInsteadOfRenewingOnRotation() async throws {
        let f = OwnerFixture(); defer { f.close() }; let a = admission(1000)
        let owner = Owner(role: .widget, modelProvider: { _,_ in a })
        owner.bind(try f.scope()); owner.observe(try candidate()); let client = f.client()
        owner.register(using: client, observationGeneration: owner.observationGeneration); try await settle(owner)
        #expect(owner.hasReadCustody)
        try await Task.sleep(for: .milliseconds(450)); owner.observe(try candidate(2))
        owner.register(using: client, observationGeneration: owner.observationGeneration); try await settle(owner)
        try await Task.sleep(for: .milliseconds(600))
        #expect(!owner.hasReadCustody && owner.phase == .withdrawn)
    }
    @Test(.isolatedClientResources) func modeledRevokeScrubsSynchronouslyAndLateReplyCannotRestore() async throws {
        let f = OwnerFixture(gatedPart: "revoke"); defer { f.close() }; let a = admission()
        let owner = Owner(role: .widget, modelProvider: { _,_ in a })
        owner.bind(try f.scope()); owner.observe(try candidate()); owner.register(using: f.client(), observationGeneration: owner.observationGeneration)
        try await settle(owner); #expect(owner.hasReadCustody)
        owner.revoke(); #expect(!owner.hasReadCustody && owner.coordinate == nil)
        for _ in 0..<100 where !f.requests.contains(where: { $0.url!.lastPathComponent == "revoke" }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.requests.contains { $0.url!.lastPathComponent == "revoke" })
        owner.bind(nil); f.gate!.release(); try await Task.sleep(for: .milliseconds(40))
        #expect(!owner.hasReadCustody && owner.coordinate == nil)
    }
    @Test(.isolatedClientResources) func modeledStatusAndScopedReadNeverUseAmbientAppAuthorityOrRenew() async throws {
        let f = OwnerFixture(); defer { f.close() }; let a = admission()
        let owner = Owner(role: .widget, modelProvider: { _,_ in a }); defer { owner.withdrawLocally() }
        owner.bind(try f.scope()); owner.observe(try candidate())
        owner.register(using: f.client(), observationGeneration: owner.observationGeneration); try await settle(owner)
        let coordinate = owner.coordinate
        #expect(try await owner.status()?.registration.coordinate == coordinate)
        #expect(try await owner.read()?.registration.coordinate == coordinate)
        let read = try #require(f.requests.first { $0.url!.lastPathComponent == "read" })
        #expect(read.value(forHTTPHeaderField: "Authorization") == "Bearer djcsurface_" + String(repeating: "A", count: 43))
        #expect(read.value(forHTTPHeaderField: "X-Ambient") == nil)
        owner.withdrawLocally()
        #expect(try await owner.status() == nil)
        #expect(try await owner.read() == nil)
        #expect(!owner.hasReadCustody)
    }
    @Test(.isolatedClientResources, arguments: ["status", "read"]) func modeledWithdrawalOwnsAndCancelsAuxiliaryReads(_ part: String) async throws {
        let f = OwnerFixture(gatedPart: part); defer { f.close() }; let a = admission()
        let owner = Owner(role: .widget, modelProvider: { _,_ in a })
        owner.bind(try f.scope()); owner.observe(try candidate())
        owner.register(using: f.client(), observationGeneration: owner.observationGeneration); try await settle(owner)
        let request = Task { if part == "status" { _ = try? await owner.status() } else { _ = try? await owner.read() } }
        for _ in 0..<100 where !f.requests.contains(where: { $0.url!.lastPathComponent == part }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(owner.hasOwnedTask)
        owner.withdrawLocally(); #expect(!owner.hasReadCustody && !owner.hasOwnedTask)
        for _ in 0..<100 where !f.stops.contains(part) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.stops.contains(part))
        f.gate!.release(); await request.value
        #expect(!owner.hasReadCustody && owner.coordinate == nil)
    }
    @Test(.isolatedClientResources) func modeledObservedConsentLossCannotReviveAndCancelledCallerCannotStart() async throws {
        let f = OwnerFixture(); defer { f.close() }
        var current = true
        let a = Owner.Admission(modelConsent: ["background_read": true, "os_snapshot_cache": true,
            "locked_display": false, "external_push_content": false, "allow_remote_start": false], current: { current },
            modelBounds: { _, start in (start.advanced(by: .seconds(5)), start.advanced(by: .seconds(5))) })
        let owner = Owner(role: .widget, modelProvider: { _,_ in a })
        owner.bind(try f.scope()); owner.observe(try candidate()); let client = f.client()
        let cancelled = Task { owner.register(using: client, observationGeneration: owner.observationGeneration) }
        cancelled.cancel(); await cancelled.value
        #expect(f.requests.isEmpty)
        owner.register(using: client, observationGeneration: owner.observationGeneration); try await settle(owner)
        #expect(owner.hasReadCustody)
        current = false; #expect(!owner.hasReadCustody)
        current = true; #expect(!owner.hasReadCustody && owner.phase == .withdrawn)
        #expect(try await owner.read() == nil)
    }
    @Test(.isolatedClientResources) func modeledDelayedContextCannotReanchorOriginalC0OrRetry() async throws {
        let f = OwnerFixture(gatedPart: "context"); defer { f.close() }; let a = admission(100)
        let owner = Owner(role: .widget, modelProvider: { _,_ in a }); defer { owner.withdrawLocally() }
        owner.bind(try f.scope()); owner.observe(try candidate()); let client = f.client()
        owner.register(using: client, observationGeneration: owner.observationGeneration)
        for _ in 0..<100 where f.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.requests.count == 1)
        try await Task.sleep(for: .milliseconds(150)); f.gate!.release(); try await settle(owner)
        #expect(owner.phase == .uncertain && !owner.hasReadCustody)
        owner.register(using: client, observationGeneration: owner.observationGeneration); try await settle(owner)
        #expect(f.requests.count == 1 && f.requests.allSatisfy { $0.url!.lastPathComponent == "context" })
    }
    @Test(.isolatedClientResources) func modeledAdmissionCannotGuessMissingEnvironmentOrAnotherPairedDevice() async throws {
        let f = OwnerFixture(); defer { f.close() }; let a = admission()
        let owner = Owner(role: .widget, modelProvider: { _,_ in a })
        let c = try candidate()
        owner.bind(try f.scope())
        owner.observe(try #require(.init(role: .widget, token: c.token, platform: c.platform, osVersion: c.osVersion, environment: nil, target: c.target)))
        owner.register(using: f.client(), observationGeneration: owner.observationGeneration)
        #expect(owner.phase == .admissionUnavailable && !owner.hasOwnedTask)
        owner.bind(try #require(.init(installation: "model-installation", binding: "model-profile", sessionID: "model-session",
            origin: f.url, deviceID: "djconnect-ios-OTHER123456", clientType: "ios")))
        owner.observe(c); owner.register(using: f.client(), observationGeneration: owner.observationGeneration)
        #expect(f.requests.isEmpty)
    }
    @Test(.isolatedClientResources, arguments: ["success", "error", "cancel-success", "cancel-error"], [Owner.Role.widget, .liveActivityUpdate])
    func appInventoryFenceRejectsDelayedResultsAndErrors(_ outcome: String, _ role: Owner.Role) async throws {
        let name = "owner-inventory-model-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(), startBackgroundTasks: false)
        let f = OwnerFixture(); defer { f.close() }
        let owner = role == .widget ? model.nativeWidgetPushOwner : model.nativeActivityPushOwner
        let scope = try f.scope()
        owner.bind(scope)
        let attempt = model.captureNativePushInventoryAttempt()
        #expect(model.isCurrentNativePushInventory(attempt, role: role))
        let gate = OwnerGate()
        let entered = OwnerGate()
        var published = false
        // Gated SDK-inventory model; exercises the SAME AppModel predicate used
        // after real SDK awaits and in their catch. No native SDK callback claim.
        let pending = Task { @MainActor in
            entered.release()
            do {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    gate.hold { continuation.resume() }
                }
                if outcome.hasSuffix("error") { throw DJConnectError.invalidResponse }
                guard model.isCurrentNativePushInventory(attempt, role: role) else { return }
                published = true
            } catch {
                guard model.isCurrentNativePushInventory(attempt, role: role) else { return }
                owner.withdrawLocally()
            }
        }
        // Suspend until the original child starts; a polling/yield loop can
        // starve that child under the parallel Swift Testing executor.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            entered.hold { continuation.resume() }
        }
        if outcome.hasPrefix("cancel") { pending.cancel() }
        else { owner.bind(nil); owner.bind(scope) } // Same visible A after a lost owner.
        let successorGeneration = owner.observationGeneration
        gate.release(); await pending.value
        #expect(!published && owner.observationGeneration == successorGeneration && owner.phase == .idle)
        #expect(f.requests.isEmpty)
    }
    @Test(.isolatedClientResources, arguments: ["aba", "cancel", "current"], [Owner.Role.widget, .liveActivityUpdate])
    func appInventoryCapturesBeforeDelayedChildStarts(_ scenario: String, _ role: Owner.Role) async throws {
        let name = "owner-child-start-model-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(), startBackgroundTasks: false)
        let f = OwnerFixture(); defer { f.close() }
        let owner = role == .widget ? model.nativeWidgetPushOwner : model.nativeActivityPushOwner
        let scope = try f.scope(); owner.bind(scope)
        let attempt = model.captureNativePushInventoryAttempt() // Same pre-scheduling placement as production.
        var started = false, inventoryCalls = 0
        let pending = Task { @MainActor in
            started = true
            guard model.isCurrentNativePushInventory(attempt, role: .widget),
                  model.isCurrentNativePushInventory(attempt, role: .liveActivityUpdate) else { return }
            inventoryCalls += 1 // Model the first SDK operation, without calling WidgetKit.
        }
        // No suspension: MainActor child cannot run before this owner change.
        #expect(!started)
        if scenario == "aba" { owner.bind(nil); owner.bind(scope) }
        if scenario == "cancel" { pending.cancel() }
        let successorGeneration = owner.observationGeneration
        await pending.value
        #expect(started && inventoryCalls == (scenario == "current" ? 1 : 0))
        #expect(owner.observationGeneration == successorGeneration && owner.phase == .idle)
        #expect(f.requests.isEmpty)
    }
    @Test(.isolatedClientResources) func appBackgroundWithdrawsBothNativeOwnersWithoutHistoryAuthority() throws {
        let name = "owner-model-" + UUID().uuidString; let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(), startBackgroundTasks: false)
        let f = OwnerFixture(); defer { f.close() }
        model.nativeWidgetPushOwner.bind(try f.scope()); model.nativeWidgetPushOwner.observe(try candidate())
        model.markInactiveSession()
        #expect(model.nativeWidgetPushOwner.phase == .withdrawn && model.nativeActivityPushOwner.phase == .withdrawn)
        #expect(f.requests.isEmpty)
    }
}

extension SurfacePushTaskOwnerTests {
    @Test(.isolatedClientResources) func modeledWatchReceiptCannotAuthorizeOriginalPhoneCandidate() async throws {
        let fixture = OwnerFixture(receiptPlatform: "watchos")
        defer { fixture.close() }
        let original = admission()
        let owner = Owner(role: .widget, modelProvider: { _, _ in original })
        defer { owner.withdrawLocally() }
        owner.bind(try fixture.scope()); owner.observe(try candidate())
        owner.register(using: fixture.client(), observationGeneration: owner.observationGeneration)
        try await settle(owner)
        #expect(owner.phase == .uncertain)
        #expect(owner.coordinate == nil && !owner.hasReadCustody)
        #expect(fixture.requests.count == 2)
        owner.register(using: fixture.client(), observationGeneration: owner.observationGeneration)
        #expect(fixture.requests.count == 2)
    }
}

@Test(.isolatedClientResources) @MainActor func historicalLocalWidgetChoiceAndTrialJournalCannotRestoreOrdinaryAdmission() throws {
    let name = "ordinary-widget-restore-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set("synthetic-original-install", forKey: "DJConnectHAInstallID")
    let token = "synthetic-restoration-token"
    let seed = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(token: token), startBackgroundTasks: false)
    defer { seed.markInactiveSession() }
    let fields = ["synthetic-original-install", seed.identity.deviceID, seed.identity.clientType.rawValue, token]
    let framed = fields.map { "\($0.utf8.count):\($0)" }.joined()
    let pairing = SHA256.hash(data: Data(framed.utf8)).map { String(format: "%02x", $0) }.joined()
    let generation = UUID().uuidString
    let local: [String: Any] = ["widget": ["pairing": pairing, "generation": generation]]
    defaults.set(try JSONSerialization.data(withJSONObject: local), forKey: "DJConnectNativeSurfacePushConsent.v1")
    let oldTrial: [String: Any] = ["pairing": pairing, "enabled": true, "operationID": UUID().uuidString, "expectedRevision": 0, "confirmed": true]
    defaults.set(try JSONSerialization.data(withJSONObject: oldTrial), forKey: "DJConnectWidgetConsentTrial.v1")
    let restored = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(token: token), startBackgroundTasks: false)
    defer { restored.markInactiveSession() }
    #expect(restored.canChooseNativePushConsent)
    #expect(!restored.nativePushAllowed(.widget))
    #expect(restored.nativePushConsentGeneration(.widget) == nil)
    #expect(!restored.nativeWidgetPushOwner.hasReadCustody)
    #expect(!restored.nativePushAllowed(.liveActivityUpdate))
    #expect(defaults.data(forKey: "DJConnectWidgetConsent.v1") == nil)
}

@Test(.isolatedClientResources) @MainActor func widgetReenableNeverOverwritesUnconfirmedOptOutIncludingAfterRestart() throws {
    let name = "widget-cleanup-queue-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name)); defer { defaults.removePersistentDomain(forName: name) }
    defaults.set("synthetic-cleanup-install", forKey: "DJConnectHAInstallID")
    let token = "synthetic-cleanup-token"
    let model = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(token: token), startBackgroundTasks: false)
    defer { model.markInactiveSession() }
    func pending() throws -> [String: Any] {
        let bytes = try #require(defaults.data(forKey: "DJConnectWidgetConsent.v1"))
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }
    func queued() throws -> [String: Any] {
        let bytes = try #require(defaults.data(forKey: "DJConnectWidgetConsentReenable.v1"))
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }
    model.setNativePushAllowed(false, for: .widget)
    let original = try pending()
    #expect(original["enabled"] as? Bool == false)
    model.setNativePushAllowed(true, for: .widget)
    let waiting = try queued()
    #expect(try pending()["operationID"] as? String == original["operationID"] as? String)
    #expect(waiting["enabled"] as? Bool == true && waiting["operationID"] as? String != original["operationID"] as? String)
    #expect(model.nativePushAllowed(.widget) && model.nativePushConsentGeneration(.widget) == nil)
    #expect(!model.nativeWidgetPushOwner.hasReadCustody)
    model.markInactiveSession()
    let restored = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(token: token), startBackgroundTasks: false)
    defer { restored.markInactiveSession() }
    // Restoring desired UI intent cannot replace the original cleanup or
    // create a server acknowledgement, SDK original or positive admission.
    restored.setNativePushAllowed(true, for: .widget)
    #expect(try pending()["operationID"] as? String == original["operationID"] as? String)
    #expect(try queued()["operationID"] as? String == waiting["operationID"] as? String)
    #expect(restored.nativePushConsentGeneration(.widget) == nil && !restored.nativeWidgetPushOwner.hasReadCustody)
    restored.setNativePushAllowed(false, for: .widget)
    #expect(defaults.data(forKey: "DJConnectWidgetConsentReenable.v1") == nil)
    #expect(try pending()["operationID"] as? String == original["operationID"] as? String)
    #expect(!restored.nativePushAllowed(.widget))
}

@Test @MainActor func persistedWidgetEpochNeverRebindsAnOlderIntentToASuccessor() throws {
    typealias Intent = DJConnectAppModel.WidgetConsentIntent
    let old = String(repeating: "a", count: 64), successor = String(repeating: "b", count: 64)
    let legacy = Intent(pairing: "paired", enabled: false, expectedRevision: 1)
    var restoredLegacy = try JSONDecoder().decode(Intent.self, from: JSONEncoder().encode(legacy))
    let legacyAcceptedSuccessor = restoredLegacy.pinActiveConsentEpoch(successor, revision: 1)
    #expect(!legacyAcceptedSuccessor)

    var fresh = Intent(pairing: "paired", enabled: false, canBindConsentEpoch: true)
    let freshAcceptedOriginal = fresh.pinActiveConsentEpoch(old, revision: 1)
    #expect(freshAcceptedOriginal)
    var restored = try JSONDecoder().decode(Intent.self, from: JSONEncoder().encode(fresh))
    let restoredAcceptedSuccessor = restored.pinActiveConsentEpoch(successor, revision: 1)
    #expect(!restoredAcceptedSuccessor)
    let restoredAcceptedOriginal = restored.pinActiveConsentEpoch(old, revision: 2)
    #expect(restoredAcceptedOriginal)
    #expect(restored.operationID == fresh.operationID && restored.expectedRevision == 1)
    restored.consentEpochSuperseded = true
    let supersededAcceptedOriginal = restored.pinActiveConsentEpoch(old, revision: 1)
    #expect(!supersededAcceptedOriginal)
}

@Test @MainActor func widgetTerminalRevocationKeepsOnlyFreshExplicitOptInAfterWithdrawal() throws {
    typealias Intent = DJConnectAppModel.WidgetConsentIntent
    let withdrawal = Intent(pairing: "paired", enabled: false)
    let explicit = Intent(pairing: "paired", enabled: true, followsExplicitWidgetOff: true)
    let renewal = try #require(explicit.renewal(afterRevocationOf: withdrawal, widgetIsEnabled: true))
    #expect(renewal.operationID == explicit.operationID && renewal.operationID != withdrawal.operationID)
    #expect(renewal.expectedRevision == 0 && !renewal.confirmed && renewal.renewsRevokedRegistration == true)

    let automatic = Intent(pairing: "paired", enabled: true)
    let otherPairing = Intent(pairing: "repaired", enabled: false)
    let sameOperation = Intent(pairing: "paired", enabled: true, operationID: withdrawal.operationID, followsExplicitWidgetOff: true)
    let oldIntent = Intent(pairing: "paired", enabled: true, expectedRevision: 4, confirmed: true, followsExplicitWidgetOff: true)
    #expect(explicit.renewal(afterRevocationOf: withdrawal, widgetIsEnabled: false) == nil)
    #expect(explicit.renewal(afterRevocationOf: otherPairing, widgetIsEnabled: true) == nil)
    #expect(explicit.renewal(afterRevocationOf: oldIntent, widgetIsEnabled: true) == nil)
    #expect(automatic.renewal(afterRevocationOf: withdrawal, widgetIsEnabled: true) == nil)
    #expect(oldIntent.renewal(afterRevocationOf: withdrawal, widgetIsEnabled: true) == nil)
    #expect(sameOperation.renewal(afterRevocationOf: withdrawal, widgetIsEnabled: true) == nil)
}

@Test(.isolatedClientResources) @MainActor func widgetSettingsOffOnRemembersItsOwnOptInDuringPendingOff() throws {
    let name = "widget-settings-explicit-queue-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set("synthetic-original-install", forKey: "DJConnectHAInstallID")
    let model = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(token: "synthetic-token"), startBackgroundTasks: false)
    defer { model.markInactiveSession() }
    let intentKey = "DJConnectWidgetConsent.v1"
    let queueKey = "DJConnectWidgetConsentReenable.v1"
    typealias Intent = DJConnectAppModel.WidgetConsentIntent
    let decoder = JSONDecoder()

    #expect(model.canChooseNativePushConsent && !model.updatesPlacedWidgets)
    model.setUpdatesPlacedWidgets(false)
    let off = try decoder.decode(Intent.self, from: #require(defaults.data(forKey: intentKey)))
    #expect(!off.enabled && !model.updatesPlacedWidgets)

    model.setUpdatesPlacedWidgets(true)
    let on = try decoder.decode(Intent.self, from: #require(defaults.data(forKey: queueKey)))
    let stillPending = try decoder.decode(Intent.self, from: #require(defaults.data(forKey: intentKey)))
    #expect(stillPending == off && on.operationID != off.operationID)
    #expect(model.updatesPlacedWidgets && model.nativePushConsentGeneration(.widget) == nil)
    #expect(on.renewal(afterRevocationOf: off, widgetIsEnabled: model.updatesPlacedWidgets)?.expectedRevision == 0)

    model.setUpdatesPlacedWidgets(false)
    #expect(defaults.data(forKey: queueKey) == nil && !model.updatesPlacedWidgets)
    #expect(on.renewal(afterRevocationOf: off, widgetIsEnabled: model.updatesPlacedWidgets) == nil)
}

@Test(.isolatedClientResources) @MainActor func widgetPlacementOptInIsOffByDefaultAndStaysWithItsPairing() throws {
    let name = "widget-placement-pairing-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set("synthetic-original-install", forKey: "DJConnectHAInstallID")
    let originalToken = DJConnectInMemoryTokenStore(token: "synthetic-token-a")
    let model = DJConnectAppModel(defaults: defaults, tokenStore: originalToken, startBackgroundTasks: false)
    #expect(model.canChooseNativePushConsent && !model.updatesPlacedWidgets)
    model.setUpdatesPlacedWidgets(true)
    #expect(model.updatesPlacedWidgets)
    #expect(model.nativePushConsentGeneration(.widget) == nil)

    let reopened = DJConnectAppModel(defaults: defaults, tokenStore: originalToken, startBackgroundTasks: false)
    #expect(reopened.updatesPlacedWidgets)
    let replaced = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(token: "synthetic-token-b"),
                                    startBackgroundTasks: false)
    #expect(replaced.canChooseNativePushConsent && !replaced.updatesPlacedWidgets)
}

@Test(.isolatedClientResources) func widgetAPNsEnvironmentComesFromTheActiveSignedExtension() {
    #expect(DJConnectWidgetPushToken.reconcileEnvironment(embedded: .sandbox, callback: nil) == .sandbox)
    #expect(DJConnectWidgetPushToken.reconcileEnvironment(embedded: .production, callback: .production) == .production)
    #expect(DJConnectWidgetPushToken.reconcileEnvironment(embedded: .production, callback: .sandbox) == nil)
    #expect(DJConnectWidgetPushToken.reconcileEnvironment(embedded: nil, callback: .production) == nil)
}
