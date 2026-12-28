import CryptoKit
import Foundation
import CoreGraphics
import ImageIO
import Testing
@testable import DJConnectCore
@testable import DJConnectUI

private func passiveOriginal() throws -> [String: Any] {
    #if SWIFT_PACKAGE
    let url = try #require(Bundle.module.url(forResource: "passive-session-core-2cb87cb7", withExtension: "json", subdirectory: "Fixtures") ?? Bundle.module.url(forResource: "passive-session-core-2cb87cb7", withExtension: "json"))
    #else
    // Match the other native contract fixtures: Xcode does not synthesize
    // SwiftPM's Bundle.module accessor for this macOS unit-test target.
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/passive-session-core-2cb87cb7.json")
    #endif
    let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let rows = try #require(root["rows"] as? [[String: Any]])
    return try #require(rows.first?["response"] as? [String: Any])
}
private func passiveDecode(_ json: [String: Any]) throws -> DJConnectPassiveSurfaceResponse {
    try JSONDecoder().decode(DJConnectPassiveSurfaceResponse.self, from: JSONSerialization.data(withJSONObject: json))
}
private func passiveCurrent(surface: DJConnectPassiveSurface = .widget, original: [String: Any]? = nil,
                            mutation: (inout [String: Any]) -> Void = { _ in }) throws -> DJConnectPassiveSurfaceResponse {
    var root = try original ?? passiveOriginal()
    var p = try #require(root["passive_session"] as? [String: Any])
    let old = try #require((p["as_of"] as? String).flatMap(DJConnectHistoryEntry.date))
    let shift = Date().timeIntervalSince(old) - 0.02
    func shifted(_ value: Any) -> Any {
        if let object = value as? [String: Any] {
            return object.mapValues { shifted($0) }
        }
        if let list = value as? [Any] { return list.map(shifted) }
        if let string = value as? String, let date = DJConnectHistoryEntry.date(string), string.contains("T") {
            return ISO8601DateFormatter().string(from: date.addingTimeInterval(shift))
        }
        return value
    }
    p = try #require(shifted(p) as? [String: Any])
    p["surface"] = surface.rawValue
    var policy = try #require(p["cache_policy"] as? [String: Any]); policy["locked_display"] = surface == .liveActivity; p["cache_policy"] = policy
    mutation(&p); root["passive_session"] = p
    return try passiveDecode(root)
}

@Test(.isolatedClientResources) @MainActor func passiveHomeWidgetAcceptsItsOwnGrantWithoutLockedScreenPermission() async throws {
    let response = try passiveCurrent()
    #expect(response.passive_session.cache_policy.locked_display == false)
    #expect(response.validates(sessionID: response.passive_session.session_id, surface: .widget))
    let model = PassiveSessionSurfaceModel()
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in response },
        read: { _, _, _ in response }, image: { _, _ in Data() })
    model.bind(owner: "profile-A", sessionID: response.passive_session.session_id, foreground: true)
    await model.discover(services)
    await model.setEnabled(true, surface: .widget, services: services)
    #expect(model.enabled(.widget))
    #expect(model.caches[.widget]?.projection.currentContribution(at: Date())?.text == response.passive_session.contribution?.text)
}

@Test(.isolatedClientResources) @MainActor func passiveSkipRefreshBypassesThrottleAndRejectsTheUnchangedOldObservation() async throws {
    let original = try passiveCurrent(surface: .liveActivity) { $0["artwork"] = [] }
    let next = try passiveCurrent(surface: .liveActivity) { p in
        p["delivery_sequence"] = (p["delivery_sequence"] as! Int) + 1
        p["artwork"] = []
        var playing = p["now_playing"] as! [String: Any]
        playing["item_id"] = "new-track"
        playing["subject_uri"] = "spotify:track:BBBBBBBBBBBBBBBBBBBBBB"
        playing["source_url"] = "https://open.spotify.com/track/BBBBBBBBBBBBBBBBBBBBBB"
        playing["track"] = "Next fixture track"
        p["now_playing"] = playing
    }
    var reads = 0, authorizations = 0
    var response = original
    let model = PassiveSessionSurfaceModel()
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in
        authorizations += 1; return original
    }, read: { _, _, _ in reads += 1; return response }, image: { _, _ in Data() })
    model.bind(owner: "profile-A", sessionID: original.passive_session.session_id, foreground: true)
    await model.discover(services); await model.setEnabled(true, surface: .liveActivity, services: services)
    #expect(model.caches[.liveActivity] != nil)
    model.invalidatePlaybackForCommand()
    #expect(model.caches.isEmpty && model.enabled(.liveActivity))
    await model.refreshAndWait(services)
    #expect(reads == 1 && model.caches.isEmpty && model.awaitingPlaybackChange)
    response = next
    await model.refreshAndWait(services)
    #expect(reads == 2 && authorizations == 1)
    #expect(model.caches[.liveActivity]?.projection.now_playing?.track == "Next fixture track")
    #expect(!model.awaitingPlaybackChange)
}

@Test(.isolatedClientResources) @MainActor func passiveSkipWithdrawalSurvivesImmediateBackgroundWithoutNetworkReads() async throws {
    let original = try passiveCurrent(surface: .liveActivity) { $0["artwork"] = [] }
    var reads = 0
    let model = PassiveSessionSurfaceModel()
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in original },
        read: { _, _, _ in reads += 1; return original }, image: { _, _ in Data() })
    model.bind(owner: "profile-A", sessionID: original.passive_session.session_id, foreground: true)
    await model.discover(services); await model.setEnabled(true, surface: .liveActivity, services: services)
    model.suspend()
    model.invalidatePlaybackForCommand()
    await model.refreshAndWait(services)
    #expect(model.caches.isEmpty && model.enabled(.liveActivity) && reads == 0)
    model.bind(owner: "profile-B", sessionID: "other-session", foreground: true)
    #expect(!model.awaitingPlaybackChange && !model.enabled(.liveActivity))
}

@Test(.isolatedClientResources) @MainActor func passiveSkipCannotRestoreOldPixelsFromCancelledImageWork() async throws {
    let original = try passiveCurrent(surface: .liveActivity)
    var release: CheckedContinuation<Data, Never>?
    let model = PassiveSessionSurfaceModel()
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in original },
        read: { _, _, _ in original }, image: { _, _ in
            await withCheckedContinuation { release = $0 }
        })
    model.bind(owner: "profile-A", sessionID: original.passive_session.session_id, foreground: true)
    await model.discover(services)
    let enabling = Task { await model.setEnabled(true, surface: .liveActivity, services: services) }
    while release == nil { await Task.yield() }
    #expect(model.caches[.liveActivity] != nil)
    model.invalidatePlaybackForCommand()
    model.suspend()
    release?.resume(returning: Data()); release = nil
    await enabling.value
    #expect(model.caches.isEmpty && model.awaitingPlaybackChange)
}

@Test(.isolatedClientResources) @MainActor func passiveLiveActivityStillRejectsMissingLockedScreenPermission() async throws {
    let response = try passiveCurrent(surface: .liveActivity) { p in
        var policy = p["cache_policy"] as! [String: Any]; policy["locked_display"] = false; p["cache_policy"] = policy
    }
    let model = PassiveSessionSurfaceModel()
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in response },
        read: { _, _, _ in response }, image: { _, _ in Data() })
    model.bind(owner: "profile-A", sessionID: response.passive_session.session_id, foreground: true)
    await model.discover(services); await model.setEnabled(true, surface: .liveActivity, services: services)
    #expect(!model.enabled(.liveActivity) && model.caches[.liveActivity] == nil)
}

@Test(.isolatedClientResources) @MainActor func passivePublicationHintDuringImageLoadStillReadsNewestContribution() async throws {
    let first = try passiveCurrent()
    let newest = try passiveCurrent { p in
        p["delivery_sequence"] = (p["delivery_sequence"] as! Int) + 1
        var c = p["contribution"] as! [String: Any]
        c["moment_id"] = "new-publication"; c["text"] = "Tweede voorbeeldbijdrage."; p["contribution"] = c
    }
    var releaseImage: CheckedContinuation<Data, Never>?
    defer { releaseImage?.resume(returning: Data()) }
    var imageCalls = 0, reads = 0, authorizes = 0
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in
        authorizes += 1; return first
    }, read: { _, _, _ in reads += 1; return newest }, image: { _, _ in
        imageCalls += 1
        if imageCalls == 1 { return await withCheckedContinuation { releaseImage = $0 } }
        return Data()
    })
    let model = PassiveSessionSurfaceModel()
    defer { model.bind(owner: nil, sessionID: nil, foreground: false) }
    model.bind(owner: "A", sessionID: first.passive_session.session_id, foreground: true)
    await model.discover(services)
    let authorization = Task { await model.setEnabled(true, surface: .widget, services: services) }
    for _ in 0..<100 where releaseImage == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(releaseImage != nil)
    model.invalidate(sequence: newest.passive_session.delivery_sequence, services: services)
    try await Task.sleep(for: .milliseconds(350))
    #expect(reads == 0) // The first permitted image is still in flight.
    releaseImage?.resume(returning: Data()); releaseImage = nil
    await authorization.value
    // Starting the throttled child is itself scheduled on the UI actor. A
    // fixed 400ms sleep does not establish that it has run under parallel load.
    // Observe the actual pure-read publication, keeping its bounded deadline
    // and the no-reauthorization/original-expiry assertions below unchanged.
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while (reads == 0 || model.caches[.widget]?.projection.contribution?.moment_id != "new-publication"), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(reads == 1 && authorizes == 1)
    #expect(model.caches[.widget]?.projection.contribution?.moment_id == "new-publication")
    #expect(model.caches[.widget]?.projection.contribution?.expires_at == newest.passive_session.contribution?.expires_at)
    model.bind(owner: nil, sessionID: nil, foreground: false)
}

@Test(.isolatedClientResources) func pinnedPassiveProjectionPreservesTextSubjectDeadlinesAndNoGrantInCache() throws {
    let response = try passiveDecode(passiveOriginal())
    let p = response.passive_session
    let now = try #require(DJConnectHistoryEntry.date(p.as_of)).addingTimeInterval(0.001)
    #expect(response.validates(sessionID: p.session_id, surface: .widget))
    #expect(p.isCurrent(at: now))
    #expect(p.currentContribution(at: now)?.text == "Northline ontstond in 1991 als groep.")
    #expect(p.currentArtwork(slot: "now_playing", at: now)?.subject.uri == p.now_playing?.subject_uri)
    let cache = try DJConnectPassiveSurfaceCache(projection: p, at: now, uptime: 1_000)
    let encoded = String(decoding: try JSONEncoder().encode(cache), as: UTF8.self)
    #expect(!encoded.contains(response.grant_id) && !encoded.contains("grant_id") && !encoded.contains("device_id"))
    #expect(!cache.isCurrent(at: now.addingTimeInterval(-1), uptime: 1_001))
    #expect(!cache.isCurrent(at: now, uptime: 999))
    #expect(!cache.isCurrent(at: now, uptime: 1_121)) // Wall-clock rollback cannot renew expired evidence.
    let withoutContribution = cache.removingExpiredFields(at: now.addingTimeInterval(41))
    #expect(withoutContribution.projection.contribution == nil)
    #expect(withoutContribution.projection.now_playing != nil)
    #expect(withoutContribution.receivedAt == cache.receivedAt && withoutContribution.receivedUptime == cache.receivedUptime)
    #expect(p.currentContribution(at: now.addingTimeInterval(41)) == nil)
    #expect(p.currentArtwork(slot: "now_playing", at: now.addingTimeInterval(85)) == nil)
    #expect(!p.isCurrent(at: now.addingTimeInterval(121)))
}

@Test(.isolatedClientResources, arguments: ["ttl", "subject", "role", "rights", "path", "crop", "alt", "presence", "private", "long_text"])
func passiveRejectsRightsSubjectClockOrContentSubstitution(_ fault: String) throws {
    var root = try passiveOriginal(), p = try #require(root["passive_session"] as? [String: Any])
    if fault == "ttl" { p["expires_at"] = "2030-01-01T00:00:00Z" }
    if fault == "presence" { p["presence"] = "music_only" }
    if ["private", "long_text"].contains(fault) {
        var c = try #require(p["contribution"] as? [String: Any])
        c[fault == "private" ? "usage_basis" : "text"] = fault == "private" ? "private_owner_answer" : String(repeating: "x", count: 641)
        p["contribution"] = c
    }
    if ["subject", "role", "rights", "path", "crop", "alt"].contains(fault) {
        var art = try #require(p["artwork"] as? [[String: Any]])
        if fault == "subject" {
            var subject = try #require(art[0]["subject"] as? [String: Any]); subject["uri"] = "spotify:track:ZZZZZZZZZZZZZZZZZZZZZZ"; art[0]["subject"] = subject
        }
        if fault == "role" { art[0]["role"] = "contextual_cover" }
        if fault == "path" { art[0]["image_path"] = "https://untrusted.example/image" }
        if fault == "crop" { art[0]["crop_allowed"] = true }
        if fault == "alt" { art[0]["alt_text"] = ["en": "Only English"] }
        if fault == "rights" {
            var rights = try #require(art[0]["rights"] as? [String: Any]); rights["watch_replication"] = true; art[0]["rights"] = rights
        }
        p["artwork"] = art
    }
    root["passive_session"] = p
    #expect(try passiveDecode(root).passive_session.isValid == false)
}

@Test(.isolatedClientResources) func passiveCacheWithdrawsExpiredAndLimitsPixelsAndPurpose() throws {
    let r = try passiveCurrent()
    let now = Date(), suite = "passive-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
    let cache = try DJConnectPassiveSurfaceCache(projection: r.passive_session, at: now, uptime: 5)
    try DJConnectPassiveSurfaceCache.replace(cache, surface: .widget, in: defaults, at: now, uptime: 5)
    #expect(DJConnectPassiveSurfaceCache.load(surface: .widget, from: defaults, at: now, uptime: 6) != nil)
    #expect(DJConnectPassiveSurfaceCache.load(surface: .liveActivity, from: defaults, at: now, uptime: 6) == nil)
    #expect(DJConnectPassiveSurfaceCache.load(surface: .widget, from: defaults, at: now.addingTimeInterval(121), uptime: 126) == nil)
    #expect(defaults.object(forKey: DJConnectPassiveSurfaceCache.key(.widget)) == nil)
    #expect(throws: DJConnectError.self) {
        try DJConnectPassiveSurfaceCache(projection: r.passive_session, pixels: ["now_playing": Data(repeating: 0, count: 256_001)])
    }
    #expect(throws: DJConnectError.self) {
        try DJConnectPassiveSurfaceCache(projection: r.passive_session, pixels: ["contribution": Data([1])])
    }
}

@Test(.isolatedClientResources) func passiveActivityPayloadIsSmallPurposeBoundAndUsesOriginalEarliestExpiry() throws {
    let r = try passiveCurrent(surface: .liveActivity), now = Date()
    let cache = try DJConnectPassiveSurfaceCache(projection: r.passive_session, at: now)
    let rich = try #require(DJConnectPassiveActivityContent(cache: cache, at: now))
    #expect(try JSONEncoder().encode(rich).count <= 2_800)
    let state = DJConnectSessionSurfaceSnapshot(observedAt: now, theme: .groove, rich: rich)
    #expect(try JSONEncoder().encode(state).count + 128 < 4_096)
    #expect(rich.contribution?.text == r.passive_session.contribution?.text)
    #expect(rich.expiresAt == r.passive_session.deadlines.min())
    #expect(rich.isCurrent(at: now))
    #expect(!rich.isCurrent(at: rich.expiresAt))
    #expect(!String(decoding: try JSONEncoder().encode(rich), as: UTF8.self).contains(r.grant_id))
    let widget = try passiveCurrent()
    #expect(DJConnectPassiveActivityContent(cache: try DJConnectPassiveSurfaceCache(projection: widget.passive_session)) == nil)
}

@Test(.isolatedClientResources) func passiveActivityFieldExpiryKeepsOriginalNeutralSessionAndOtherCurrentField() throws {
    let now = Date()
    let r = try passiveCurrent(surface: .liveActivity) { p in
        var contribution = p["contribution"] as! [String: Any]
        contribution["expires_at"] = ISO8601DateFormatter().string(from: now.addingTimeInterval(3))
        p["contribution"] = contribution
        var playback = p["now_playing"] as! [String: Any]
        playback["expires_at"] = ISO8601DateFormatter().string(from: now.addingTimeInterval(60))
        p["now_playing"] = playback
        p["expires_at"] = ISO8601DateFormatter().string(from: now.addingTimeInterval(100))
        p["artwork"] = []
    }
    let cache = try DJConnectPassiveSurfaceCache(projection: r.passive_session, at: now)
    let rich = try #require(DJConnectPassiveActivityContent(cache: cache, at: now))
    let state = DJConnectSessionSurfaceSnapshot(observedAt: now, theme: .groove, rich: rich)
    let later = now.addingTimeInterval(5)
    #expect(!state.isCurrent(at: later))
    let neutral = try #require(state.neutral(at: later))
    #expect(neutral.rich == nil && neutral.theme == .groove)
    #expect(neutral.observedAt == now && neutral.expiresAt == now.addingTimeInterval(120))
    #expect(neutral.neutral(at: now.addingTimeInterval(120)) == nil)
    let remaining = try #require(DJConnectPassiveActivityContent(cache: cache, at: later))
    #expect(remaining.contribution == nil && remaining.nowPlaying != nil)
    #expect(remaining.expiresAt == r.passive_session.now_playing.flatMap { DJConnectHistoryEntry.date($0.expires_at) })
    #expect(remaining.isCurrent(at: later))
}

@Test(.isolatedClientResources) @MainActor func passiveConsentIsExplicitReadsCoalesceAndABARejectsLateCompletion() async throws {
    let model = PassiveSessionSurfaceModel(), r = try passiveCurrent()
    var authorizes = 0, reads = 0
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, enabled in
        authorizes += 1
        try await Task.sleep(for: .milliseconds(60))
        return enabled ? r : nil
    }, read: { _, _, _ in reads += 1; try await Task.sleep(for: .milliseconds(30)); return r }, image: { _, _ in Data() })
    model.bind(owner: "profileA", sessionID: r.passive_session.session_id, foreground: true)
    await model.discover(services)
    model.refresh(services)
    #expect(authorizes == 0 && reads == 0 && model.caches.isEmpty)
    await model.setEnabled(true, surface: .widget, services: services)
    #expect(model.enabled(.widget) && model.caches[.widget]?.projection.contribution != nil)
    model.refresh(services); model.refresh(services)
    try await Task.sleep(for: .milliseconds(80))
    #expect(reads == 1 && authorizes == 1)
    model.suspend()
    #expect(model.caches[.widget] != nil) // Only original expiry survives suspension.
    model.bind(owner: "profileA", sessionID: r.passive_session.session_id, foreground: true)
    let task = Task { await model.setEnabled(true, surface: .widget, services: services) }
    try await Task.sleep(for: .milliseconds(10))
    model.bind(owner: "profileB", sessionID: r.passive_session.session_id, foreground: true)
    model.bind(owner: "profileA", sessionID: r.passive_session.session_id, foreground: true)
    await task.value
    #expect(model.caches.isEmpty && !model.enabled(.widget))
}

@Test(.isolatedClientResources) @MainActor func passiveReadFailureDoesNotRenewAndRevocationClearsOnlySurface() async throws {
    let model = PassiveSessionSurfaceModel(), r = try passiveCurrent()
    let normal = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, enabled in enabled ? r : nil },
        read: { _, _, _ in throw URLError(.notConnectedToInternet) }, image: { _, _ in Data() })
    model.bind(owner: "profileA", sessionID: r.passive_session.session_id, foreground: true)
    await model.discover(normal); await model.setEnabled(true, surface: .widget, services: normal)
    let old = try #require(model.caches[.widget])
    model.refresh(normal, force: true)
    try await Task.sleep(for: .milliseconds(30))
    #expect(model.caches[.widget]?.receivedAt == old.receivedAt)
    let deny = PassiveSessionSurfaceModel.Services(available: { true }, authorize: normal.authorize,
        read: { _, _, _ in throw DJConnectError.profile(code: .profileAccessDenied, statusCode: 403, message: nil) }, image: normal.image)
    model.refresh(deny, force: true)
    try await Task.sleep(for: .milliseconds(30))
    #expect(model.caches.isEmpty && !model.enabled(.widget))
    await model.setEnabled(true, surface: .widget, services: normal)
    await model.setEnabled(false, surface: .widget, services: normal)
    #expect(model.caches.isEmpty && !model.enabled(.widget))
}

private final class PassiveWire: @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var wires: [String: PassiveWire] = [:]
    let host = UUID().uuidString.lowercased() + ".invalid"
    let handler: @Sendable (URLRequest) throws -> (Int, String, Data)
    init(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, String, Data)) {
        self.handler = handler; Self.lock.withLock { Self.wires[host] = self }
    }
    func close() { _ = Self.lock.withLock { Self.wires.removeValue(forKey: host) } }
    func client(identity: DJConnectIdentity? = nil) -> DJConnectClient {
        let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [PassiveURLProtocol.self]
        return DJConnectClient(baseURL: URL(string: "https://" + host)!, identity: identity ?? .init(deviceID: "djconnect-ios-ABCDEF123456", deviceName: "Fixture", clientType: .ios, firmware: "4.0.0", platform: .ios), tokenStore: DJConnectInMemoryTokenStore(token: "fixture-passive-token"), session: URLSession(configuration: c))
    }
}
private final class PassiveURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { PassiveWire.lock.withLock { PassiveWire.wires[request.url?.host ?? ""] != nil } }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let wire = PassiveWire.lock.withLock({ PassiveWire.wires[request.url?.host ?? ""] }) else { return }
        do {
            let (status, mime, data) = try wire.handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": mime, "Content-Length": String(data.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
private func passiveBody(_ request: URLRequest) throws -> [String: Any] {
    var data = request.httpBody ?? Data()
    if data.isEmpty, let stream = request.httpBodyStream {
        stream.open(); defer { stream.close() }; var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n))
        }
    }
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}
func passivePNG() throws -> Data {
    let context = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.8, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    let bytes = NSMutableData(), image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil); #expect(CGImageDestinationFinalize(destination)); return bytes as Data
}
@Test(.isolatedClientResources) func passiveTransportUsesExactOwnerAndPurposeWithoutPrivateURLFetch() async throws {
    let response = try passiveCurrent(), p = response.passive_session
    let bytes = try passivePNG()
    var root = try passiveOriginal(); root["passive_session"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p))
    let payload = try JSONSerialization.data(withJSONObject: root)
    let wire = PassiveWire { request in
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-passive-token")
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        if request.httpMethod == "GET" {
            let q = Dictionary(uniqueKeysWithValues: URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
            #expect(Set(q.keys) == ["device_id", "client_type", "contract_version", "surface", "grant_id"])
            #expect(q["grant_id"] == response.grant_id && q["client_type"] == "ios" && q["device_id"] == "djconnect-ios-ABCDEF123456")
            #expect(request.url?.path == p.artwork[0].image_path)
            return (200, "image/png", bytes)
        }
        let body = try passiveBody(request)
        #expect(body["device_id"] as? String == "djconnect-ios-ABCDEF123456" && body["client_type"] as? String == "ios")
        #expect(body["session_id"] as? String == p.session_id)
        if body["surface"] as? String == "live_activity" { return (200, "application/json", payload) } // Deliberate wrong-purpose response.
        #expect(body["surface"] as? String == "widget")
        #expect(body["contract_version"] as? Int == 1 && body["text"] == nil && body["url"] == nil)
        if request.url?.path.hasSuffix("authorize") == true {
            #expect(Set(body.keys) == ["device_id", "client_type", "contract_version", "session_id", "surface", "enabled", "os_snapshot_cache", "locked_display"])
            #expect(body["os_snapshot_cache"] as? Bool == true && body["locked_display"] as? Bool == false)
        } else {
            #expect(Set(body.keys) == ["device_id", "client_type", "contract_version", "session_id", "surface", "grant_id"])
            #expect(body["grant_id"] as? String == response.grant_id)
        }
        return (200, "application/json", payload)
    }
    defer { wire.close() }
    let client = wire.client()
    _ = try await client.authorizePassiveSurface(sessionID: p.session_id, surface: .widget, enabled: true)
    _ = try await client.readPassiveSurface(sessionID: p.session_id, surface: .widget, grantID: response.grant_id)
    let image = try await client.passiveSurfaceImage(p.artwork[0], response: response)
    #expect(image.image.width == 64)
    await #expect(throws: DJConnectError.invalidResponse) {
        try await client.readPassiveSurface(sessionID: p.session_id, surface: .liveActivity, grantID: response.grant_id)
    }
}

@Test(.isolatedClientResources) @MainActor func passiveOldImageCannotRestoreARevokedProfileAndNoConsentSurvivesNewModel() async throws {
    let model = PassiveSessionSurfaceModel(), r = try passiveCurrent(), image = try passivePNG()
    var imageReply: CheckedContinuation<Data, Never>?
    var imageReleased = false
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in r }, read: { _, _, _ in r }, image: { _, _ in
        if imageReleased { return image }
        return await withCheckedContinuation { imageReply = $0 }
    })
    model.bind(owner: "A", sessionID: r.passive_session.session_id, foreground: true); await model.discover(services)
    let action = Task { await model.setEnabled(true, surface: .widget, services: services) }
    defer {
        // Latch release even if a failed fixture reaches image preparation late.
        imageReleased = true; action.cancel()
        imageReply?.resume(returning: image); imageReply = nil
    }
    // Use the same bounded condition wait as the neighbouring image fixtures.
    for _ in 0..<100 where imageReply == nil { try await Task.sleep(for: .milliseconds(5)) }
    try #require(imageReply != nil, "Image preparation did not reach its held boundary")
    #expect(model.caches[.widget]?.projection.contribution != nil)
    model.bind(owner: nil, sessionID: nil, foreground: true)
    imageReleased = true
    imageReply?.resume(returning: image); imageReply = nil
    await action.value
    #expect(model.caches.isEmpty && !model.enabled(.widget))
    let restarted = PassiveSessionSurfaceModel()
    restarted.bind(owner: "A", sessionID: r.passive_session.session_id, foreground: true)
    await restarted.discover(services); restarted.refresh(services)
    #expect(restarted.caches.isEmpty && !restarted.enabled(.widget))
}


@Test(.isolatedClientResources) func passiveGrantIsFullyRedactedAndOwnerHintNeverReencoded() throws {
    let grant = "abcdefghijklmnopqrstuvwx_1234567"
    let raw = "https://fixture.invalid/path?grant_id=\(grant)&surface=widget"
    #expect(!DJConnectLogRedactor.redactText(raw).contains(grant))
    #expect(!DJConnectLogRedactor.redactText("{\"grant_id\":\"\(grant)\"}").contains(grant))
    #expect(DJConnectLogRedactor.sanitizedJSONString(["grant_id": grant]).contains("[redacted]"))
    let json = #"{"event_type":"state_changed","session_id":"session-test","delivery_sequence":10,"payload":{"passive_surface":{"version":1,"session_id":"session-test","delivery_sequence":10,"invalidation_only":true}}}"#
    let event = try JSONDecoder().decode(DJConnectSessionBroadcastEvent.self, from: Data(json.utf8))
    #expect(event.payload.passiveSurfaceInvalidation?.validates(sessionID: "session-test") == true)
    #expect(event.payload.passiveSurfaceInvalidation?.validates(sessionID: "another-session") == false)
    #expect(!String(decoding: try JSONEncoder().encode(event), as: UTF8.self).contains("passive_surface"))
}

@Test(.isolatedClientResources) @MainActor func passiveHintBurstOnlyRereadsExistingGrantOnceAndNeverAuthorizes() async throws {
    let model = PassiveSessionSurfaceModel(), r = try passiveCurrent()
    defer { model.bind(owner: nil, sessionID: nil, foreground: false) }
    var reads = 0, authorizes = 0
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in authorizes += 1; return r },
        read: { _, _, _ in reads += 1; return r }, image: { _, _ in Data() })
    model.bind(owner: "A", sessionID: r.passive_session.session_id, foreground: true); await model.discover(services)
    for n in 1...20 { model.invalidate(sequence: n, services: services) }
    await model.waitForPendingInvalidationRead()
    #expect(reads == 0 && authorizes == 0)
    await model.setEnabled(true, surface: .widget, services: services)
    for n in 21...40 { model.invalidate(sequence: n, services: services) }
    await model.waitForPendingInvalidationRead()
    #expect(reads == 1 && authorizes == 1)
}

@Test(.isolatedClientResources) @MainActor func passiveResumeRevalidatesOriginalGrantWithoutRestoringOldHistoryEpoch() async throws {
    let model = PassiveSessionSurfaceModel(), r = try passiveCurrent()
    var authorizes = 0, reads = 0
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in authorizes += 1; return r },
        read: { _, _, _ in reads += 1; return r }, image: { _, _ in Data() })
    model.bind(owner: "stable-core-binding", sessionID: r.passive_session.session_id, foreground: true)
    await model.discover(services); await model.setEnabled(true, surface: .widget, services: services)
    model.refresh(services); try await Task.sleep(for: .milliseconds(30))
    model.suspend()
    #expect(model.caches[.widget] != nil)
    model.pauseForRevalidation()
    #expect(model.caches.isEmpty && model.enabled(.widget))
    let before = reads
    model.bind(owner: "stable-core-binding", sessionID: r.passive_session.session_id, foreground: true)
    model.refresh(services)
    try await Task.sleep(for: .milliseconds(30))
    #expect(reads == before + 1 && authorizes == 1)
    #expect(model.caches[.widget] != nil)
    model.bind(owner: "new-core-binding", sessionID: r.passive_session.session_id, foreground: true)
    #expect(model.caches.isEmpty && !model.enabled(.widget))
}

@Test(.isolatedClientResources) @MainActor func passiveAutomaticConfigurationAuthorizesOnceAndRevalidatesWithoutAnotherSwitch() async throws {
    let widget = try passiveCurrentWidgetV4()
    let activity = try passiveCurrent(surface: .liveActivity) {
        $0["session_id"] = widget.passive_session.session_id
        $0["navigation"] = ["kind": "open_session", "session_id": widget.passive_session.session_id]
        $0["artwork"] = []
    }
    let model = PassiveSessionSurfaceModel()
    var writes: [String] = [], reads = 0
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in nil },
        read: { _, _, _ in activity }, image: { _, _ in Data() }, negotiate: { (1, 4) },
        authorizeVersioned: { _, surface, enabled, _ in
            writes.append(surface.rawValue + (enabled ? ":on" : ":off"))
            return enabled ? (surface == .widget ? widget : activity) : nil
        }, readVersioned: { _, surface, _, _ in
            reads += 1
            return surface == .widget ? widget : activity
        })
    await model.reconcileAutomatic(surfaces: [.widget, .liveActivity], services: services)
    #expect(writes.isEmpty)
    model.bind(owner: "A", sessionID: widget.passive_session.session_id, foreground: true)
    await model.reconcileAutomatic(surfaces: [.widget, .liveActivity], services: services)
    for _ in 0..<10 { await model.reconcileAutomatic(surfaces: [.widget, .liveActivity], services: services) }
    #expect(writes == ["widget:on", "live_activity:on"])
    model.suspend()
    model.bind(owner: "A", sessionID: widget.passive_session.session_id, foreground: true)
    await model.reconcileAutomatic(surfaces: [.widget, .liveActivity], services: services)
    model.refresh(services, force: true)
    try await Task.sleep(for: .milliseconds(30))
    #expect(reads == 2 && writes.count == 2)
    await model.reconcileAutomatic(surfaces: [.liveActivity], services: services)
    #expect(!model.enabled(.widget) && model.enabled(.liveActivity))
    #expect(writes.last == "widget:off")
    await model.reconcileAutomatic(surfaces: [.widget, .liveActivity], services: services)
    #expect(writes.last == "widget:on")
}

@Test(.isolatedClientResources) @MainActor func passiveLiveActivityPublishesWhileWidgetAuthorizationIsWaiting() async throws {
    let model = PassiveSessionSurfaceModel()
    let widget = try passiveCurrentWidgetV4()
    let sessionID = widget.passive_session.session_id
    let activity = try passiveCurrent(surface: .liveActivity) {
        $0["session_id"] = sessionID
        $0["navigation"] = ["kind": "open_session", "session_id": sessionID]
        $0["artwork"] = []
    }
    let track = try #require(activity.passive_session.now_playing?.track)
    var widgetEntered: CheckedContinuation<Void, Never>?
    var releaseWidget: CheckedContinuation<Void, Never>?
    var writes: [DJConnectPassiveSurface] = []
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in nil },
        read: { _, _, _ in activity }, image: { _, _ in Data() }, negotiate: { (1, 4) },
        authorizeVersioned: { _, surface, enabled, _ in
            writes.append(surface)
            guard enabled else { return nil }
            if surface == .widget {
                await withCheckedContinuation { continuation in
                    releaseWidget = continuation
                    widgetEntered?.resume()
                }
                return widget
            }
            return activity
        })
    model.bind(owner: "A", sessionID: sessionID, foreground: true)
    await model.discover(services)
    let pendingWidget = Task {
        await model.reconcileAutomatic(surfaces: [.widget], considering: [.widget], services: services)
    }
    await withCheckedContinuation { continuation in
        if releaseWidget == nil { widgetEntered = continuation }
        else { continuation.resume() }
    }
    await model.reconcileAutomatic(surfaces: [.liveActivity], considering: [.liveActivity], services: services)
    #expect(model.busy(.widget))
    #expect(model.caches[.liveActivity]?.projection.now_playing?.track == track)
    releaseWidget?.resume()
    await pendingWidget.value
    await model.reconcileAutomatic(surfaces: [], considering: [.widget], services: services)
    #expect(model.enabled(.liveActivity) && !model.enabled(.widget))
    #expect(writes == [.widget, .liveActivity, .widget])
}

@Test(.isolatedClientResources, arguments: [URLError.Code.timedOut, .resourceUnavailable])
@MainActor func passiveAutomaticUncertainAuthorizationIsNotReplayedByResumeOrTicks(_ code: URLError.Code) async throws {
    let model = PassiveSessionSurfaceModel(), response = try passiveCurrentWidgetV4()
    var writes = 0
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in nil },
        read: { _, _, _ in response }, image: { _, _ in Data() }, negotiate: { (1, 4) },
        authorizeVersioned: { _, _, _, _ in writes += 1; throw URLError(code) })
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    for _ in 0..<5 { await model.reconcileAutomatic(surfaces: [.widget], services: services) }
    model.suspend(); model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    #expect(writes == 1 && model.caches.isEmpty)
    model.bind(owner: "B", sessionID: response.passive_session.session_id, foreground: true)
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    #expect(writes == 2)
}

@Test(.isolatedClientResources) @MainActor func passiveAutomaticOSRemovalFencesLateImageAndRevokesImmediately() async throws {
    let model = PassiveSessionSurfaceModel(), response = try passiveCurrentWidgetV4(), png = try passivePNG()
    var disabled = 0
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in nil },
        read: { _, _, _ in response }, image: { _, _ in
            try? await Task.sleep(for: .milliseconds(80)); return png
        }, negotiate: { (1, 4) }, authorizeVersioned: { _, _, enabled, _ in
            if !enabled { disabled += 1; return nil }; return response
        })
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    let preparation = Task { await model.reconcileAutomatic(surfaces: [.widget], services: services) }
    try await Task.sleep(for: .milliseconds(20))
    await model.reconcileAutomatic(surfaces: [], services: services)
    await preparation.value
    #expect(disabled == 1 && !model.enabled(.widget) && model.caches[.widget] == nil)
}

@Test(.isolatedClientResources) @MainActor func passiveDiagnosticsIdentifyWidgetWithdrawalWithoutLeakingPrivateFieldsOrRetryingWrites() async throws {
    let response = try passiveCurrentWidgetV4(), model = PassiveSessionSurfaceModel()
    var events: [String] = [], writes = 0
    model.onDiagnostic = { events.append($0) }
    model.bind(owner: "SECRET_OWNER", sessionID: response.passive_session.session_id, foreground: true)
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in nil },
        read: { _, _, _ in response }, image: { _, _ in Data() }, negotiate: { (1, 4) },
        authorizeVersioned: { _, _, _, _ in writes += 1; return response },
        readVersioned: { _, _, _, _ in throw DJConnectError.routeMissing(message: "SECRET_SERVER_MESSAGE") })
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    #expect(model.enabled(.widget) && model.caches[.widget] != nil)
    model.refresh(services, force: true)
    for _ in 0..<100 where model.busy(.widget) { await Task.yield() }
    #expect(!model.enabled(.widget) && model.caches[.widget] == nil)
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    #expect(writes == 1)
    #expect(events.contains("configuration widget=true live_activity=false"))
    #expect(events.contains("read_failed surface=widget withdraws=true reason=route_missing"))
    let log = events.joined()
    for forbidden in ["SECRET", response.grant_id, response.passive_session.session_id, response.passive_session.binding_id] {
        #expect(!log.contains(forbidden))
    }
}

@Test(.isolatedClientResources) func passiveActivityPlaybackStateKeepsLeaseAndDecodesOlderActivities() throws {
    let now = Date()
    let response = try passiveCurrent(surface: .liveActivity) { $0["playback_state"] = "paused" }
    let cache = try DJConnectPassiveSurfaceCache(projection: response.passive_session, at: now)
    let rich = try #require(DJConnectPassiveActivityContent(cache: cache, at: now))
    #expect(rich.playbackState == "paused")
    #expect(rich.nowPlaying?.album == response.passive_session.now_playing?.album)
    #expect(rich.expiresAt == response.passive_session.deadlines.min())
    #expect(!rich.isCurrent(at: rich.expiresAt))
    let bytes = try JSONEncoder().encode(rich)
    #expect(bytes.count <= 2_800)
    var legacy = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    legacy.removeValue(forKey: "playbackState")
    let old = try JSONDecoder().decode(DJConnectPassiveActivityContent.self,
        from: JSONSerialization.data(withJSONObject: legacy))
    #expect(old.playbackState == nil)
    #expect(old.nowPlaying == rich.nowPlaying && old.expiresAt == rich.expiresAt)
}

private func passiveResponseObject(_ response: DJConnectPassiveSurfaceResponse) throws -> [String: Any] {
    let projection = try JSONSerialization.jsonObject(with: JSONEncoder().encode(response.passive_session))
    return ["success": response.success, "contract_version": response.contract_version,
            "grant_id": response.grant_id, "passive_session": projection]
}

@Test(.isolatedClientResources) func passiveActivityArtworkArrivalChangesRenderStateWithoutRenewingLease() throws {
    let now = Date()
    let response = try passiveCurrent(surface: .liveActivity)
    let cache = try DJConnectPassiveSurfaceCache(projection: response.passive_session, at: now)
    let before = try #require(DJConnectPassiveActivityContent(cache: cache, at: now))
    let completed = try cache.staging(pixels: ["now_playing": passivePNG()], at: now)
    let after = try #require(DJConnectPassiveActivityContent(cache: completed, at: now))
    #expect(before != after)
    #expect(before.hasCachedPlaybackArtwork == nil)
    #expect(after.hasCachedPlaybackArtwork == true)
    #expect(after.nowPlaying == before.nowPlaying && after.expiresAt == before.expiresAt)
    #expect(after.receivedAt == before.receivedAt && after.receivedUptime == before.receivedUptime)
}

@Test(.isolatedClientResources) @MainActor func passiveWidgetCoverWithdrawalKeepsTheTrackAndOriginalLease() async throws {
    let first = try passiveCurrent()
    var object = try passiveResponseObject(first)
    var projection = try #require(object["passive_session"] as? [String: Any])
    projection["artwork"] = []
    if projection["artwork_status"] != nil {
        projection["artwork_status"] = ["state": "unavailable", "reason": "not_prepared"]
    }
    object["passive_session"] = projection
    let coverWithdrawn = try passiveDecode(object)
    #expect(coverWithdrawn.passive_session.delivery_sequence == first.passive_session.delivery_sequence)

    var next = coverWithdrawn
    let image = try passivePNG()
    let model = PassiveSessionSurfaceModel()
    let services = PassiveSessionSurfaceModel.Services(available: { true },
        authorize: { _, _, _ in first }, read: { _, _, _ in next }, image: { _, _ in image })
    model.bind(owner: "profile-A", sessionID: first.passive_session.session_id, foreground: true)
    await model.discover(services)
    await model.setEnabled(true, surface: .widget, services: services)
    let original = try #require(model.caches[.widget])
    #expect(!original.pixels.isEmpty)

    await model.refreshAndWait(services)
    let withoutCover = try #require(model.caches[.widget])
    #expect(withoutCover.projection.now_playing == original.projection.now_playing)
    #expect(withoutCover.projection.artwork.isEmpty && withoutCover.pixels.isEmpty)
    #expect(withoutCover.receivedAt == original.receivedAt)
    #expect(withoutCover.receivedUptime == original.receivedUptime)
    #expect(withoutCover.projection.expires_at == original.projection.expires_at)

    next = first
    await model.refreshAndWait(services)
    let restored = try #require(model.caches[.widget])
    #expect(restored.pixels == original.pixels)
    #expect(restored.receivedAt == original.receivedAt)
    #expect(restored.receivedUptime == original.receivedUptime)
}

@Test(.isolatedClientResources) @MainActor func passiveArtworkCompletionRetainsTheExactOriginalReceivePair() async throws {
    let response = try passiveCurrent(), model = PassiveSessionSurfaceModel(), png = try passivePNG()
    var waiting: CheckedContinuation<Data, Never>?
    var first = true
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in response },
        read: { _, _, _ in response }, image: { _, _ in
            if first { first = false; return await withCheckedContinuation { waiting = $0 } }
            return png
        })
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    await model.discover(services)
    let pending = Task { await model.setEnabled(true, surface: .widget, services: services) }
    for _ in 0..<200 where waiting == nil { try await Task.sleep(for: .milliseconds(5)) }
    let original = try #require(model.caches[.widget])
    try await Task.sleep(for: .milliseconds(50))
    waiting?.resume(returning: png); await pending.value
    let completed = try #require(model.caches[.widget])
    #expect(!completed.pixels.isEmpty)
    #expect(completed.receivedAt == original.receivedAt)
    #expect(completed.receivedUptime == original.receivedUptime)
    #expect(completed.projection.expires_at == original.projection.expires_at)
}

@Test(.isolatedClientResources) @MainActor func passiveWidgetKeepsMatchingCoverThroughNewMetadataPublication() async throws {
    let response = try passiveCurrent(), model = PassiveSessionSurfaceModel(), png = try passivePNG()
    var root = try passiveResponseObject(response)
    var projection = try #require(root["passive_session"] as? [String: Any])
    projection["delivery_sequence"] = response.passive_session.delivery_sequence + 1
    root["passive_session"] = projection
    let next = try passiveDecode(root)
    var imageRequests = 0
    let services = PassiveSessionSurfaceModel.Services(
        available: { true }, authorize: { _, _, _ in response },
        read: { _, _, _ in next },
        image: { _, _ in imageRequests += 1; return png }
    )
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    await model.discover(services)
    await model.setEnabled(true, surface: .widget, services: services)
    let original = try #require(model.caches[.widget])
    #expect(original.pixels["now_playing"] == png)

    var publishedWithoutCover = false
    let observation = model.objectWillChange.sink {
        if let cache = model.caches[.widget],
           cache.projection.delivery_sequence == next.passive_session.delivery_sequence,
           cache.pixels["now_playing"] == nil {
            publishedWithoutCover = true
        }
    }
    await model.refreshAndWait(services)
    observation.cancel()

    #expect(model.caches[.widget]?.projection.delivery_sequence == next.passive_session.delivery_sequence)
    #expect(model.caches[.widget]?.pixels["now_playing"] == png)
    #expect(imageRequests == original.pixels.count)
    #expect(!publishedWithoutCover)
}

@Test(.isolatedClientResources) @MainActor func passiveIdenticalFrameAndAsOfReadCannotRenewTheReceivePair() async throws {
    let response = try passiveCurrent { $0["artwork"] = [] }, model = PassiveSessionSurfaceModel()
    var next = response
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in response },
        read: { _, _, _ in next }, image: { _, _ in Data() })
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    await model.discover(services); await model.setEnabled(true, surface: .widget, services: services)
    let original = try #require(model.caches[.widget])
    try await Task.sleep(for: .milliseconds(50))
    await model.refreshAndWait(services)
    #expect(model.caches[.widget]?.receivedAt == original.receivedAt)
    #expect(model.caches[.widget]?.receivedUptime == original.receivedUptime)
    var root = try passiveResponseObject(response)
    var p = try #require(root["passive_session"] as? [String: Any])
    let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    p["as_of"] = formatter.string(from: Date().addingTimeInterval(-0.01)); root["passive_session"] = p; next = try passiveDecode(root)
    await model.refreshAndWait(services)
    #expect(model.caches[.widget]?.receivedAt == original.receivedAt)
    #expect(model.caches[.widget]?.receivedUptime == original.receivedUptime)
}

@Test(.isolatedClientResources) @MainActor func passiveReadMustMatchItsOriginalGrantNotJustBindingAndGeneration() async throws {
    let response = try passiveCurrent { $0["artwork"] = [] }, model = PassiveSessionSurfaceModel()
    var root = try passiveResponseObject(response)
    root["grant_id"] = "another-grant"
    let wrong = try passiveDecode(root)
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in response },
        read: { _, _, _ in wrong }, image: { _, _ in Data() })
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    await model.discover(services); await model.setEnabled(true, surface: .widget, services: services)
    await model.refreshAndWait(services)
    #expect(!model.enabled(.widget)); #expect(model.caches[.widget] == nil)
}

@Test(.isolatedClientResources) @MainActor func passiveParentCancellationCannotPublishLateArtwork() async throws {
    let response = try passiveCurrent(), model = PassiveSessionSurfaceModel(), png = try passivePNG()
    var waiting: CheckedContinuation<Data, Never>?
    var first = true
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in response },
        read: { _, _, _ in response }, image: { _, _ in
            if first { first = false; return await withCheckedContinuation { waiting = $0 } }
            return png
        })
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    await model.discover(services)
    let pending = Task { await model.setEnabled(true, surface: .widget, services: services) }
    for _ in 0..<200 where waiting == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(waiting != nil)
    pending.cancel(); waiting?.resume(returning: png)
    await pending.value
    #expect(model.caches[.widget]?.pixels.isEmpty == true)
}

@Test(.isolatedClientResources) @MainActor func passiveSettingsRevisionWithdrawalCannotRestoreAwaitingArtwork() async throws {
    let response = try passiveCurrent(), model = PassiveSessionSurfaceModel(), png = try passivePNG()
    var waiting: CheckedContinuation<Data, Never>?
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in response },
        read: { _, _, _ in response }, image: { _, _ in await withCheckedContinuation { waiting = $0 } })
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true,
        settingsRevision: 1, settingsGeneration: "actual-settings-generation")
    await model.discover(services)
    let pending = Task { await model.setEnabled(true, surface: .widget, services: services) }
    for _ in 0..<200 where waiting == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(waiting != nil && model.caches[.widget] != nil)
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true,
        settingsRevision: 2, settingsGeneration: "actual-settings-generation")
    #expect(model.caches.isEmpty && !model.enabled(.widget))
    waiting?.resume(returning: png); await pending.value
    #expect(model.caches.isEmpty && !model.enabled(.widget))
}

@Test(.isolatedClientResources) @MainActor func passiveExpiredImageCannotPublishAfterItsOriginalDeadline() async throws {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let response = try passiveCurrent()
    let png = try passivePNG()
    var expiredTime: Date?
    var loadedImageUnderGrant = false
    let model = PassiveSessionSurfaceModel(publicationTime: { expiredTime ?? Date() })
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in
        try passiveCurrent { $0["expires_at"] = formatter.string(from: Date().addingTimeInterval(5)) }
    }, read: { _, _, _ in response }, image: { _, observation in
        let expiry = try #require(DJConnectHistoryEntry.date(observation.passive_session.expires_at))
        loadedImageUnderGrant = model.caches[.widget]?.isCurrent(at: Date()) == true
        expiredTime = expiry.addingTimeInterval(0.05)
        return png
    })
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    await model.discover(services)
    await model.setEnabled(true, surface: .widget, services: services)
    let afterExpiry = try #require(expiredTime)
    #expect(loadedImageUnderGrant)
    #expect(model.caches[.widget]?.isCurrent(at: afterExpiry) != true)
    #expect(model.caches[.widget]?.pixels.isEmpty != false)
}

@Test(.isolatedClientResources) @MainActor func passiveLateErrorCannotClearReplacementSessionAndCapture() async throws {
    let a = try passiveCurrent { $0["artwork"] = [] }
    let b = try passiveCurrent { p in
        p["artwork"] = []; p["session_id"] = "replacement-session"
        p["binding_id"] = "binding-B"; p["generation"] = "generation-B"
        var navigation = p["navigation"] as! [String: Any]; navigation["session_id"] = "replacement-session"; p["navigation"] = navigation
    }
    let model = PassiveSessionSurfaceModel()
    var waiting: CheckedContinuation<DJConnectPassiveSurfaceResponse, any Error>?
    var response = a
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in response },
        read: { _, _, _ in try await withCheckedThrowingContinuation { waiting = $0 } }, image: { _, _ in Data() })
    model.bind(owner: "A", sessionID: a.passive_session.session_id, foreground: true)
    await model.discover(services); await model.setEnabled(true, surface: .widget, services: services)
    let oldRead = Task { await model.refreshAndWait(services) }
    for _ in 0..<200 where waiting == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(waiting != nil)
    response = b
    model.bind(owner: "B", sessionID: b.passive_session.session_id, foreground: true)
    await model.discover(services); await model.setEnabled(true, surface: .widget, services: services)
    let originalB = try #require(model.caches[.widget])
    let captureB = try #require(model.originalForegroundCapture(surface: .widget, matching: originalB))
    waiting?.resume(throwing: DJConnectError.authStale(statusCode: 401, message: "test")); await oldRead.value
    #expect(model.enabled(.widget)); #expect(model.caches[.widget] == originalB)
    let after = try #require(model.originalForegroundCapture(surface: .widget, matching: originalB))
    #expect(after.continuous == captureB.continuous && after.uptime == captureB.uptime)
}

@Test(.isolatedClientResources) @MainActor func passivePreAwaitCaptureCanPublishOnlyAtTheActualCurrentCacheBoundary() async throws {
    let model = PassiveSessionSurfaceModel()
    let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in
        try await Task.sleep(for: .milliseconds(40))
        return try passiveCurrent { p in p["artwork"] = []; p["as_of"] = formatter.string(from: Date().addingTimeInterval(-0.001)) }
    }, read: { _, _, _ in throw URLError(.cancelled) }, image: { _, _ in Data() })
    let first = try passiveCurrent()
    model.bind(owner: "A", sessionID: first.passive_session.session_id, foreground: true)
    await model.discover(services); await model.setEnabled(true, surface: .widget, services: services)
    let cache = try #require(model.caches[.widget])
    let responseAt = try #require(DJConnectHistoryEntry.date(cache.projection.as_of))
    #expect(cache.receivedAt < responseAt)
    let name = "passive-original-C0-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name)); defer { defaults.removePersistentDomain(forName: name) }
    try DJConnectPassiveSurfaceCache.replace(cache, surface: .widget, in: defaults)
    #expect(DJConnectPassiveSurfaceCache.load(surface: .widget, from: defaults) != nil)
}

@Test(.isolatedClientResources) @MainActor func passiveCacheWriteCannotUseItsSavedReceiveTimeToPublishExpiredData() async throws {
    let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let expires = Date().addingTimeInterval(0.2)
    let response = try passiveCurrent { p in p["artwork"] = []; p["expires_at"] = formatter.string(from: expires) }
    let cache = try DJConnectPassiveSurfaceCache(projection: response.passive_session)
    let name = "passive-expired-boundary-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name)); defer { defaults.removePersistentDomain(forName: name) }
    try await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow) + 0.05))
    #expect(throws: DJConnectError.self) { try DJConnectPassiveSurfaceCache.replace(cache, surface: .widget, in: defaults) }
    #expect(defaults.data(forKey: DJConnectPassiveSurfaceCache.key(.widget)) == nil)
}

@Test(.isolatedClientResources) func passiveCacheEncodingCrossesExpiryAndCannotCommitUsingItsEarlierSample() throws {
    let response = try passiveCurrent { $0["artwork"] = [] }, now = Date()
    let cache = try DJConnectPassiveSurfaceCache(projection: response.passive_session, at: now, uptime: 100)
    let name = "passive-post-encode-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name)); defer { defaults.removePersistentDomain(forName: name) }
    var samples = 0
    let expiry = try #require(DJConnectHistoryEntry.date(response.passive_session.expires_at))
    #expect(throws: DJConnectError.self) {
        try DJConnectPassiveSurfaceCache.replace(cache, surface: .widget, in: defaults, now: {
            samples += 1; return samples == 1 ? now : expiry
        }, uptime: { 100 })
    }
    #expect(samples == 2)
    #expect(defaults.data(forKey: DJConnectPassiveSurfaceCache.key(.widget)) == nil)
}

private func passiveProgressV3Fixture() throws -> [String: Any] {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/passive-progress-v3-core-wire.json")
    return try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
}

private func passiveRetainedV4Fixture() throws -> [String: Any] {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/passive-retained-v4-core-wire.json")
    return try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
}

@Test(.isolatedClientResources) func passiveWidgetV4RetainsOnlyTheQualifiedLatestContribution() throws {
    let fixture = try passiveRetainedV4Fixture()
    let examples = try #require(fixture["examples"] as? [[String: Any]])
    func projection(_ fields: [String: Any]) throws -> DJConnectPassiveSession {
        try JSONDecoder().decode(DJConnectPassiveSession.self, from: JSONSerialization.data(withJSONObject: fields))
    }
    for example in examples {
        let fields = try #require(example["passive_session"] as? [String: Any])
        let value = try projection(fields)
        let now = try #require(DJConnectHistoryEntry.date(value.as_of))
        let latest = try #require(value.currentWidgetContribution(at: now))
        let expiry = try #require(DJConnectHistoryEntry.date(latest.expires_at))
        #expect(latest.purpose == "retained_latest")
        #expect(value.deadlines.contains(expiry))
        #expect(value.currentWidgetContribution(at: expiry) == nil)
        #expect(value.removingExpiredFields(at: expiry).latest_contribution == nil)

        var withdrawn = fields
        withdrawn["latest_contribution"] = NSNull()
        withdrawn["latest_contribution_status"] = ["state": "withdrawn", "reason": "authority_withdrawn"]
        let empty = try projection(withdrawn)
        #expect(empty.isValid)
        #expect(empty.currentWidgetContribution(at: now) == nil)
        #expect(!empty.hasSameOriginalObservation(as: value, at: now))

        var wrongSurface = fields
        wrongSurface["surface"] = "live_activity"
        #expect(try !projection(wrongSurface).isValid)
    }
}

@Test(.isolatedClientResources) func passiveWidgetV4RequiresExplicitConsentAndLeavesTheDefaultAtV3() async throws {
    let fixture = try passiveRetainedV4Fixture()
    let examples = try #require(fixture["examples"] as? [[String: Any]])
    let projection = try #require(examples.first?["passive_session"] as? [String: Any])
    let sessionID = try #require(projection["session_id"] as? String)
    let caps = try JSONSerialization.data(withJSONObject: ["success": true, "passive_session_surface": fixture["capabilities"]!])
    let accepted = try JSONSerialization.data(withJSONObject: ["success": true, "contract_version": 1,
        "grant_id": "fixture-v4-grant", "passive_session": projection])
    let wire = PassiveWire { request in
        if request.url?.path.hasSuffix("capabilities") == true { return (200, "application/json", caps) }
        let body = try passiveBody(request)
        #expect(body["projection_version"] as? Int == 4 && body["surface"] as? String == "widget")
        #expect(body["retained_latest"] as? Bool == true)
        return (200, "application/json", accepted)
    }
    defer { wire.close() }
    let client = wire.client()
    #expect(try await client.passiveSurfaceProjectionVersion() == 3)
    #expect(try await client.passiveSurfaceProjectionVersion(retainedWidget: true) == 4)
    await #expect(throws: DJConnectError.invalidResponse) {
        try await client.authorizePassiveSurface(sessionID: sessionID, surface: .widget, enabled: true, projectionVersion: 4)
    }
    let result = try await client.authorizePassiveSurface(sessionID: sessionID, surface: .widget, enabled: true,
                                                          projectionVersion: 4, retainedLatest: true)
    #expect(result?.passive_session.schema_version == 4)
}

@Test(.isolatedClientResources) @MainActor func passiveAutomaticWidgetChoiceIncludesAndWithdrawsLatestContribution() async throws {
    let response = try passiveCurrentWidgetV4()
    let legacy = try passiveCurrent()
    let model = PassiveSessionSurfaceModel()
    var writes: [String] = []
    var versions: (standard: Int, widget: Int?) = (3, 4)
    let services = PassiveSessionSurfaceModel.Services(available: { false }, authorize: { _, _, _ in nil },
        read: { _, _, _ in response }, image: { _, _ in Data() },
        negotiate: { versions }, authorizeVersioned: { _, surface, enabled, version in
            writes.append("\(surface.rawValue):\(enabled):\(version)")
            return enabled ? response : nil
        })
    model.bind(owner: "widget-owner", sessionID: response.passive_session.session_id, foreground: true)

    await model.reconcileAutomatic(surfaces: [], services: services)
    #expect(writes.isEmpty)
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    #expect(writes == ["widget:true:4"])
    #expect(model.caches[.widget]?.projection.currentWidgetContribution(at: Date())?.purpose == "retained_latest")
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    #expect(writes.count == 1)
    await model.withdrawAutomaticSurface(.widget, services: services)
    #expect(writes == ["widget:true:4", "widget:false:4"])
    #expect(!model.enabled(.widget) && model.caches[.widget] == nil)

    versions = (standard: 1, widget: nil)
    model.bind(owner: "older-core", sessionID: legacy.passive_session.session_id, foreground: true)
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    #expect(writes.count == 2 && !model.enabled(.widget))
    #expect(legacy.passive_session.currentWidgetContribution(at: Date()) == nil)
}

func passiveCurrentWidgetV4(
    mutation: (inout [String: Any]) -> Void = { _ in }
) throws -> DJConnectPassiveSurfaceResponse {
    let fixture = try passiveRetainedV4Fixture()
    let examples = try #require(fixture["examples"] as? [[String: Any]])
    let projection = try #require(examples.first?["passive_session"])
    return try passiveCurrent(original: [
        "success": true, "contract_version": 1, "grant_id": "fixture-v4-grant", "passive_session": projection
    ], mutation: mutation)
}

@Test(.isolatedClientResources) func onlineWidgetCoverMatchesTheExactTrackAndKeepsItsOwnDeadline() throws {
    var descriptor: [String: Any] = [:]
    let response = try passiveCurrentWidgetV4 { projection in
        descriptor = (projection["artwork"] as? [[String: Any]])?.first ?? [:]
        descriptor["image_path"] = "/api/djconnect/v1/push/surface/widget/read-cover-v1"
        projection["artwork"] = []
        projection["artwork_status"] = ["state": "unavailable", "reason": "not_prepared"]
    }
    let frame = response.passive_session
    let now = Date()
    func decode(_ value: [String: Any]) throws -> DJConnectPassiveSession.Artwork {
        try JSONDecoder().decode(DJConnectPassiveSession.Artwork.self, from: JSONSerialization.data(withJSONObject: value))
    }
    let cover = try decode(descriptor)
    let staged = try frame.admittingOnlineWidgetCover(cover, at: now)
    #expect(staged.currentArtwork(slot: "now_playing", at: now)?.asset_id == cover.asset_id)
    #expect(staged.now_playing == frame.now_playing && staged.latest_contribution == frame.latest_contribution)
    #expect(staged.expires_at == frame.expires_at)

    var subject = try #require(descriptor["subject"] as? [String: Any])
    subject["uri"] = "spotify:track:BBBBBBBBBBBBBBBBBBBBBB"
    let otherTrack = try decode(descriptor.merging(["subject": subject]) { _, new in new })
    #expect(throws: DJConnectError.self) { try frame.admittingOnlineWidgetCover(otherTrack, at: now) }
    let expired = try #require(DJConnectHistoryEntry.date(cover.expires_at)).addingTimeInterval(1)
    #expect(throws: DJConnectError.self) { try frame.admittingOnlineWidgetCover(cover, at: expired) }
}

@Test(.isolatedClientResources) func passiveV3ActivityTrackOutlivesOnlyTheShorterContributionWithinItsOwnLease() throws {
    let fixture = try passiveProgressV3Fixture()
    let examples = try #require(fixture["examples"] as? [[String: Any]])
    let root = try #require(examples[1]["passive_session"] as? [String: Any])
    let p = try JSONDecoder().decode(DJConnectPassiveSession.self, from: JSONSerialization.data(withJSONObject: root))
    let now = try #require(DJConnectHistoryEntry.date(p.as_of))
    let cache = try DJConnectPassiveSurfaceCache(projection: p, at: now)
    let activity = try #require(DJConnectPassiveActivityContent(cache: cache, at: now))
    #expect(activity.foregroundProjectionVersion == 3 && activity.directLocalVersion == nil)
    #expect(activity.contribution == nil && activity.nowPlaying == p.now_playing)
    #expect(activity.expiresAt == DJConnectHistoryEntry.date(p.expires_at))
    let later = try #require(DJConnectHistoryEntry.date(p.contribution!.expires_at)).addingTimeInterval(1)
    #expect(activity.isCurrent(at: later))
    #expect(p.currentPlayback(at: later) != nil && p.currentContribution(at: later) == nil)
    #expect(!activity.isCurrent(at: activity.expiresAt))
    let decoded = try JSONDecoder().decode(DJConnectPassiveActivityContent.self, from: JSONEncoder().encode(activity))
    #expect(decoded == activity)
}

@Test(.isolatedClientResources) func watchWidgetAcceptsOnlyItsMinimalOwnPurposeAndOriginalLease() throws {
    let fixture = try passiveProgressV3Fixture()
    let examples = try #require(fixture["examples"] as? [[String: Any]])
    let root = try #require(examples[2]["passive_session"] as? [String: Any])
    func decode(_ root: [String: Any]) throws -> DJConnectWatchWidgetProjection {
        try JSONDecoder().decode(DJConnectWatchWidgetProjection.self, from: JSONSerialization.data(withJSONObject: root))
    }
    let p = try decode(root), changed = try decode(try #require(examples[4]["passive_session"] as? [String: Any]))
    let now = try #require(DJConnectHistoryEntry.date(p.as_of))
    #expect(p.isValid && changed.isValid)
    #expect(p.mood.value != changed.mood.value && changed.mood.revision > p.mood.revision)
    let cache = try DJConnectWatchWidgetCache(projection: p, at: now, uptime: 100)
    #expect(cache.isCurrent(at: now, uptime: 100))
    #expect(!cache.isCurrent(at: now, uptime: 99))
    #expect(!cache.isCurrent(at: try #require(DJConnectHistoryEntry.date(p.expires_at)), uptime: 220))
    var wrong = root; wrong["surface"] = "widget"
    #expect(try !decode(wrong).isValid)
    wrong = root; wrong["contribution"] = ["text": "Phone data must not be admitted"]
    #expect(throws: (any Error).self) { try decode(wrong) }
    wrong = root
    var track = try #require(root["now_playing"] as? [String: Any]); track["artist"] = "Not in Watch contract"
    wrong["now_playing"] = track
    #expect(throws: (any Error).self) { try decode(wrong) }
    wrong = root
    var artwork = try #require(root["artwork"] as? [[String: Any]])
    var rights = try #require(artwork[0]["rights"] as? [String: Any]); rights["paired_watch_cache"] = false
    artwork[0]["rights"] = rights; wrong["artwork"] = artwork
    #expect(try !decode(wrong).isValid)
    wrong = root; wrong["state"] = "withdrawn"
    #expect(try !decode(wrong).isValid)
}

@Test func watchWidgetReadsDetailedCoreProjectionWithoutRetainingUnusedFields() throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/watch-widget-v2-core-wire.json")
    let bytes = try Data(contentsOf: url)
    var wire = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    wire["contribution"] = ["text": "A short original Watch contribution"]
    let decoder = JSONDecoder()
    func decode(_ wire: [String: Any]) throws -> DJConnectWatchWidgetProjection {
        try decoder.decode(DJConnectWatchWidgetProjection.self, from: JSONSerialization.data(withJSONObject: wire))
    }
    let projection = try decode(wire)
    let now = try #require(DJConnectHistoryEntry.date(projection.as_of))
    #expect(projection.isValid && projection.currentTrack(at: now)?.track == "Morning Light")
    #expect(projection.currentTrack(at: try #require(DJConnectHistoryEntry.date(projection.expires_at))) == nil)
    let compact = try JSONEncoder().encode(projection)
    #expect(try decoder.decode(DJConnectWatchWidgetProjection.self, from: compact) == projection)
    let stored = try #require(JSONSerialization.jsonObject(with: compact) as? [String: Any])
    let storedTrack = try #require(stored["now_playing"] as? [String: Any])
    #expect(stored["contribution"] == nil)
    #expect(storedTrack["artist"] == nil && storedTrack["album"] == nil && storedTrack["progress"] == nil)
    var unexpected = wire
    unexpected["scope"] = "paired_watch_widget_v1"
    #expect(throws: (any Error).self) { try decode(unexpected) }
    unexpected = wire
    unexpected["private_context"] = []
    #expect(throws: (any Error).self) { try decode(unexpected) }
    unexpected = wire
    var track = try #require(wire["now_playing"] as? [String: Any])
    track["context"] = "Unrecognized track metadata"
    unexpected["now_playing"] = track
    #expect(throws: (any Error).self) { try decode(unexpected) }
}

@MainActor
@Test(.isolatedClientResources) func watchWidgetTimelineRejectsRevokedAndReplacedReads() throws {
    let fixture = try passiveProgressV3Fixture()
    let examples = try #require(fixture["examples"] as? [[String: Any]])
    let raw = try #require(examples[2]["passive_session"])
    let projection = try JSONDecoder().decode(DJConnectWatchWidgetProjection.self,
        from: JSONSerialization.data(withJSONObject: raw))
    let now = try #require(DJConnectHistoryEntry.date(projection.as_of))
    let end = try #require(DJConnectHistoryEntry.date(projection.expires_at))
    let cache = try DJConnectWatchWidgetCache(projection: projection, at: now, uptime: 100)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let originalBoot = UUID()
    let restartedBoot = UUID()
    let app = DJConnectWatchWidgetTimelineStore(directory: directory, currentBootSession: { originalBoot })
    let extensionReader = DJConnectWatchWidgetTimelineStore(directory: directory, currentBootSession: { originalBoot })
    let afterRestart = DJConnectWatchWidgetTimelineStore(directory: directory, currentBootSession: { restartedBoot })
    let noBootEvidence = DJConnectWatchWidgetTimelineStore(directory: directory, currentBootSession: { nil })

    #expect(try !app.withdraw())
    #expect(try app.publish(cache, at: now, uptime: 100))
    let original = try #require(extensionReader.snapshot(at: now, uptime: 100))
    #expect(afterRestart.snapshot(at: now, uptime: 100) == nil)
    #expect(noBootEvidence.snapshot(at: now, uptime: 100) == nil)
    #expect(try !app.publish(cache, at: now, uptime: 100))
    #expect(extensionReader.isCurrent(original, at: now, uptime: 100))
    #expect(!extensionReader.isCurrent(original, at: end, uptime: 100))
    #expect(!extensionReader.isCurrent(original, at: now, uptime: 99))
    #expect(extensionReader.isCurrent(original, at: now, uptime: 100))

    let path = try #require(FileManager.default.contentsOfDirectory(at: directory,
        includingPropertiesForKeys: nil).first)
    let openBeforeWithdrawal = try FileHandle(forReadingFrom: path)
    defer { try? openBeforeWithdrawal.close() }
    #expect(extensionReader.containsOpenSnapshot(openBeforeWithdrawal))

    #expect(try app.withdraw())
    #expect(!extensionReader.containsOpenSnapshot(openBeforeWithdrawal))
    #expect(extensionReader.snapshot(at: now, uptime: 100) == nil)
    #expect(!extensionReader.isCurrent(original, at: now, uptime: 100))
    #expect(try app.publish(cache, at: now, uptime: 100))
    #expect(!extensionReader.containsOpenSnapshot(openBeforeWithdrawal))
    #expect(!extensionReader.isCurrent(original, at: now, uptime: 100))
    let successor = try #require(extensionReader.snapshot(at: now, uptime: 100))
    #expect(successor.playback == original.playback)
    #expect(extensionReader.isCurrent(successor, at: now, uptime: 100))

    let openBeforeReplacement = try FileHandle(forReadingFrom: path)
    defer { try? openBeforeReplacement.close() }
    let later = now.addingTimeInterval(1)
    let updated = try DJConnectWatchWidgetCache(projection: projection, at: later, uptime: 101)
    #expect(try app.publish(updated, at: later, uptime: 101))
    #expect(!extensionReader.containsOpenSnapshot(openBeforeReplacement))
    #expect(!extensionReader.isCurrent(successor, at: later, uptime: 101))

    // Foreground-only systems without a boot identity can still use their
    // existing pixel cache; a reader with known boot evidence rejects it.
    #expect(try noBootEvidence.publish(updated, at: later, uptime: 101))
    #expect(noBootEvidence.snapshot(at: later, uptime: 101)?.playback == updated)
    #expect(extensionReader.snapshot(at: later, uptime: 101) == nil)
}

@Test func watchWidgetLocalChoiceCannotMigrateAcrossOwnerProfilePairingOrPurpose() throws {
    let choice = DJConnectWatchWidgetConsent(owner: "own-watch", binding: "profile-A", pairing: "pair-A")
    let bytes = try JSONEncoder().encode(choice)
    let saved = try JSONDecoder().decode(DJConnectWatchWidgetConsent.self, from: bytes)
    #expect(saved.matches(owner: "own-watch", binding: "profile-A", pairing: "pair-A"))
    #expect(!saved.matches(owner: "phone", binding: "profile-A", pairing: "pair-A"))
    #expect(!saved.matches(owner: "own-watch", binding: "profile-B", pairing: "pair-A"))
    #expect(!saved.matches(owner: "own-watch", binding: "profile-A", pairing: "pair-reset"))
    var old = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    old["purpose"] = "legacy-launcher"
    let legacy = try JSONDecoder().decode(DJConnectWatchWidgetConsent.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(!legacy.matches(owner: "own-watch", binding: "profile-A", pairing: "pair-A"))
    #expect(old["grant_id"] == nil && old["token"] == nil)
}

@Test(.isolatedClientResources) func watchWidgetTransportPinsOwnIdentityPurposeGrantAndVersion() async throws {
    let fixture = try passiveProgressV3Fixture()
    let examples = try #require(fixture["examples"] as? [[String: Any]])
    let original = try #require(examples[2]["passive_session"] as? [String: Any])
    let old = try #require((original["as_of"] as? String).flatMap(DJConnectHistoryEntry.date))
    let shift = Date().timeIntervalSince(old) - 0.05
    let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func shifted(_ value: Any) -> Any {
        if let object = value as? [String: Any] { return object.mapValues(shifted) }
        if let array = value as? [Any] { return array.map(shifted) }
        if let string = value as? String, let date = DJConnectHistoryEntry.date(string) {
            return formatter.string(from: date.addingTimeInterval(shift))
        }
        return value
    }
    let projection = try #require(shifted(original) as? [String: Any])
    let sessionID = try #require(projection["session_id"] as? String)
    let root: [String: Any] = ["success": true, "contract_version": 1, "grant_id": "own-watch-fixture-grant", "passive_session": projection]
    let bytes = try JSONSerialization.data(withJSONObject: root), png = try passivePNG()
    let caps = try JSONSerialization.data(withJSONObject: ["success": true, "passive_session_surface": fixture["capabilities"]!])
    let wire = PassiveWire { request in
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-passive-token")
        if request.url?.path.hasSuffix("capabilities") == true { return (200, "application/json", caps) }
        if request.httpMethod == "GET" {
            let q = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            #expect(q.contains(.init(name: "projection_version", value: "1")))
            #expect(q.contains(.init(name: "surface", value: "watch_widget")))
            #expect(q.contains(.init(name: "grant_id", value: "own-watch-fixture-grant")))
            return (200, "image/png", png)
        }
        let body = try passiveBody(request)
        #expect(body["device_id"] as? String == "djconnect-watchos-ABCDEF123456")
        #expect(body["client_type"] as? String == "watchos")
        #expect(body["surface"] as? String == "watch_widget" && body["projection_version"] as? Int == 1)
        #expect(body["session_id"] as? String == sessionID)
        if request.url?.path.hasSuffix("read") == true {
            #expect(body["grant_id"] as? String == "own-watch-fixture-grant")
        } else { #expect(body["locked_display"] as? Bool == true && body["os_snapshot_cache"] as? Bool == true) }
        return (200, "application/json", bytes)
    }
    defer { wire.close() }
    let client = wire.client(identity: .init(deviceID: "djconnect-watchos-ABCDEF123456", deviceName: "Watch fixture",
        clientType: .watchos, firmware: "4.0.0", platform: .watchos))
    let artwork = DJConnectTransportResources.current.artwork
    try await artwork.acquire()
    try await artwork.acquire()
    #expect(try await client.watchWidgetAvailable())
    #expect(try await wire.client().watchWidgetAvailable() == false)
    let authorized = try await client.authorizeWatchWidget(sessionID: sessionID)
    let read = try await client.readWatchWidget(sessionID: sessionID, grantID: authorized.grant_id)
    #expect(read.passive_session.currentTrack(at: Date()) != nil)
    await #expect(throws: URLError(.resourceUnavailable)) { _ = try await client.watchWidgetImage(read) }
    await artwork.release()
    await artwork.release()
    let image = try await client.watchWidgetImage(read)
    #expect(image.image.width > 0)
    await #expect(throws: (any Error).self) { try await wire.client().readWatchWidget(sessionID: sessionID, grantID: authorized.grant_id) }
}

@Test(.isolatedClientResources) @MainActor func watchWidgetDisableOnlySendsTheAdvertisedExactOriginalGrant() async throws {
    let fixture = try passiveProgressV3Fixture()
    let sessionID = "watch-original-session"
    let grantID = String(repeating: "A", count: 32)
    let disabled = Data(#"{"success":true,"contract_version":1,"state":"disabled"}"#.utf8)
    for advertised in [false, true] {
        var descriptor = try #require(fixture["capabilities"] as? [String: Any])
        var watch = try #require(descriptor["watch_widget"] as? [String: Any])
        if advertised { watch["conditional_disable"] = true }
        descriptor["watch_widget"] = watch
        let caps = try JSONSerialization.data(withJSONObject: ["success": true, "passive_session_surface": descriptor])
        let wire = PassiveWire { request in
            if request.url?.path.hasSuffix("/capabilities") == true { return (200, "application/json", caps) }
            #expect(advertised)
            #expect(request.url?.path.hasSuffix("/surface/authorize") == true)
            #expect(request.httpMethod == "POST")
            let body = try passiveBody(request)
            #expect(body["expected_grant_id"] as? String == grantID)
            #expect(body["device_id"] as? String == "djconnect-watchos-ABCDEF123456")
            #expect(body["client_type"] as? String == "watchos")
            #expect(body["session_id"] as? String == sessionID)
            #expect(body["surface"] as? String == "watch_widget")
            #expect(body["enabled"] as? Bool == false)
            return (200, "application/json", disabled)
        }
        defer { wire.close() }
        let client = wire.client(identity: .init(deviceID: "djconnect-watchos-ABCDEF123456", deviceName: "Watch fixture",
            clientType: .watchos, firmware: "4.0.0", platform: .watchos))
        if advertised {
            try await client.disableWatchWidget(sessionID: sessionID, expectedGrantID: grantID, isCurrent: { true })
        } else {
            await #expect(throws: DJConnectError.self) {
                try await client.disableWatchWidget(sessionID: sessionID, expectedGrantID: grantID, isCurrent: { true })
            }
        }
        await #expect(throws: DJConnectError.self) {
            try await client.disableWatchWidget(sessionID: sessionID, expectedGrantID: grantID + "\n", isCurrent: { true })
        }
        await #expect(throws: DJConnectError.self) {
            try await client.disableWatchWidget(sessionID: sessionID, expectedGrantID: grantID, isCurrent: { false })
        }
    }
}

private func passiveProgressV3Response(at now: Date? = nil) throws -> DJConnectPassiveSurfaceResponse {
    let fixture = try passiveProgressV3Fixture()
    let examples = try #require(fixture["examples"] as? [[String: Any]])
    var projection = try #require(examples.first?["passive_session"] as? [String: Any])
    if let now {
        let old = try #require(DJConnectHistoryEntry.date(projection["as_of"] as! String))
        let shift = now.timeIntervalSince(old)
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func shifted(_ value: Any) -> Any {
            if let dictionary = value as? [String: Any] { return dictionary.mapValues(shifted) }
            if let array = value as? [Any] { return array.map(shifted) }
            if let value = value as? String, let date = DJConnectHistoryEntry.date(value) {
                return formatter.string(from: date.addingTimeInterval(shift))
            }
            return value
        }
        projection = shifted(projection) as! [String: Any]
    }
    return try passiveDecode(["success": true, "contract_version": 1,
        "grant_id": "synthetic-v3-grant", "passive_session": projection])
}
@Test(.isolatedClientResources) func passiveV3ProgressRequiresSelectedVersionAndStopsAtOriginalSampleExpiry() throws {
    let response = try passiveProgressV3Response(), p = response.passive_session
    #expect(p.isValid)
    #expect(!response.validates(sessionID: p.session_id, surface: .widget))
    #expect(response.validates(sessionID: p.session_id, surface: .widget, projectionVersion: 3))
    let track = try #require(p.now_playing), progress = try #require(track.progress)
    let start = try #require(DJConnectHistoryEntry.date(progress.observed_at))
    let fraction = try #require(progress.fraction(at: start.addingTimeInterval(1), playback: track, state: "playing"))
    #expect(abs(fraction - Double(progress.position_ms + 1000) / Double(progress.duration_ms)) < 0.000001)
    #expect(progress.fraction(at: start.addingTimeInterval(-1), playback: track, state: "playing") == nil)
    #expect(progress.fraction(at: start, playback: track, state: "paused") == nil)
    #expect(progress.fraction(at: try #require(DJConnectHistoryEntry.date(progress.expires_at)), playback: track, state: "playing") == nil)
    let afterContribution = try #require(DJConnectHistoryEntry.date(p.contribution!.expires_at)).addingTimeInterval(1)
    let trimmed = p.removingExpiredFields(at: afterContribution)
    #expect(trimmed.isValid && trimmed.currentContribution(at: afterContribution) == nil)
    #expect(trimmed.currentPlayback(at: afterContribution)?.item_id == track.item_id)
    #expect(trimmed.expires_at == p.expires_at && trimmed.now_playing?.progress == progress)
}
@Test(.isolatedClientResources) func passiveV3TransportNegotiatesAndPinsProjectionOnAuthorizeReadAndImage() async throws {
    let fixture = try passiveProgressV3Fixture(), r = try passiveProgressV3Response(at: Date()), p = r.passive_session
    let response = try JSONEncoder().encode(p)
    let root: [String: Any] = ["success": true, "contract_version": 1, "grant_id": r.grant_id,
        "passive_session": try JSONSerialization.jsonObject(with: response)]
    let data = try JSONSerialization.data(withJSONObject: root)
    let caps = try JSONSerialization.data(withJSONObject: ["success": true, "passive_session_surface": fixture["capabilities"]!])
    let png = try passivePNG()
    let wire = PassiveWire { request in
        if request.url?.path.hasSuffix("capabilities") == true { return (200, "application/json", caps) }
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-passive-token")
        if request.httpMethod == "GET" {
            let q = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            #expect(q.contains(.init(name: "projection_version", value: "3")))
            #expect(q.contains(.init(name: "grant_id", value: r.grant_id)))
            return (200, "image/png", png)
        }
        let body = try passiveBody(request)
        #expect(body["projection_version"] as? Int == 3 && body["surface"] as? String == "widget")
        return (200, "application/json", data)
    }
    defer { wire.close() }
    let client = wire.client()
    #expect(try await client.passiveSurfaceProjectionVersion() == 3)
    let accepted = try #require(await client.authorizePassiveSurface(sessionID: p.session_id, surface: .widget, enabled: true, projectionVersion: 3))
    let read = try await client.readPassiveSurface(sessionID: p.session_id, surface: .widget, grantID: accepted.grant_id, projectionVersion: 3)
    let cover = try #require(read.passive_session.artwork.first)
    let image = try await client.passiveSurfaceImage(cover, response: read)
    #expect(image.image.width == cover.width && image.image.height == cover.height)
}

@Test func widgetPreparationRequiresANewAcknowledgmentOnTheVerifiedOrigin() throws {
    let previous = try #require(URL(string: "https://previous.example.test"))
    let replacement = try #require(URL(string: "https://replacement.example.test"))
    let local = try #require(URL(string: "http://local.example.test"))
    #expect(!WidgetSurfacePreparation.canEnroll(clientURL: local, verifiedOrigin: nil))
    #expect(!WidgetSurfacePreparation.canEnroll(clientURL: local, verifiedOrigin: local))
    #expect(!WidgetSurfacePreparation.canEnroll(clientURL: previous, verifiedOrigin: nil))
    #expect(!WidgetSurfacePreparation.canEnroll(clientURL: previous, verifiedOrigin: replacement))
    #expect(WidgetSurfacePreparation.canEnroll(clientURL: replacement, verifiedOrigin: replacement))
    var preparation = WidgetSurfacePreparation(source: "paired-session-consent", operation: "original-operation")
    #expect(!preparation.isAcknowledged(source: preparation.source, on: previous))
    #expect(preparation.work(source: preparation.source, on: replacement) == .enroll)

    preparation.acknowledgedOrigin = previous
    #expect(preparation.isAcknowledged(source: preparation.source, on: previous))
    #expect(!preparation.isAcknowledged(source: preparation.source, on: replacement))
    #expect(preparation.work(source: preparation.source, on: previous) == .idle)
    #expect(preparation.work(source: preparation.source, on: replacement) == .reprepare)
    #expect(preparation.work(source: preparation.source, on: nil) == .idle)
    #expect(preparation.work(source: "different-session-consent", on: replacement) == .enroll)

    preparation.acknowledgedOrigin = replacement
    #expect(preparation.operation == "original-operation")
    #expect(preparation.isAcknowledged(source: preparation.source, on: replacement))
    #expect(!preparation.isAcknowledged(source: preparation.source, on: previous))
    #expect(!preparation.isAcknowledged(source: "different-session-consent", on: replacement))

    preparation.firstKeyEvidence = .init(operationID: "previous-key", expiresAtMS: 1)
    #expect(!preparation.isAcknowledged(source: preparation.source, on: replacement))
    #expect(preparation.work(source: preparation.source, on: replacement) == .enroll)
}

@Test func widgetConsentCoalescesSessionAndPlacementDuringRead() {
    var queue = WidgetConsentRefreshQueue()
    let operation = UUID()
    for _ in 0..<3 {
        queue.deferIfForced(true, operation: operation)
    }
    queue.deferIfForced(false, operation: operation)
    let first = queue.finish(current: operation)
    let duplicate = queue.finish(current: operation)
    #expect(first)
    #expect(!duplicate)
}

@Test func widgetConsentDoesNotCarryPendingWorkAcrossChoices() {
    var queue = WidgetConsentRefreshQueue()
    let operation = UUID()
    for current in [nil, UUID()] {
        queue.deferIfForced(true, operation: operation)
        let changed = queue.finish(current: current)
        let stale = queue.finish(current: operation)
        #expect(!changed)
        #expect(!stale)
    }
    queue.deferIfForced(false, operation: operation)
    let poll = queue.finish(current: operation)
    #expect(!poll)
}

@Test(.isolatedClientResources) @MainActor func passiveWidgetKeepsAuthorizedCacheDuringLocalBudgetPressure() async throws {
    let response = try passiveCurrentWidgetV4()
    let model = PassiveSessionSurfaceModel()
    var events: [String] = []
    var authorizations = 0
    model.onDiagnostic = { events.append($0) }
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    let services = PassiveSessionSurfaceModel.Services(
        available: { true }, authorize: { _, _, _ in nil },
        read: { _, _, _ in response }, image: { _, _ in Data() }, negotiate: { (1, 4) },
        authorizeVersioned: { _, _, _, _ in authorizations += 1; return response },
        readVersioned: { _, _, _, _ in throw URLError(.resourceUnavailable) })
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    let authorizedCache = try #require(model.caches[.widget])

    await model.refreshAndWait(services)

    #expect(model.enabled(.widget) && model.caches[.widget] == authorizedCache)
    #expect(authorizations == 1)
    #expect(events.contains("read_failed surface=widget withdraws=false reason=network_\(URLError.Code.resourceUnavailable.rawValue)"))
}

@Test(.isolatedClientResources) @MainActor
func widgetTrackTransitionsPublishFreshContentAndClearOnForbiddenRead() async throws {
    let first = try passiveCurrentWidgetV4()
    func replacement(_ title: String, providerID: String, sequence: Int) throws -> DJConnectPassiveSurfaceResponse {
        try passiveCurrentWidgetV4 { projection in
            projection["delivery_sequence"] = sequence
            projection["artwork"] = []
            projection["artwork_status"] = ["state": "unavailable", "reason": "no_artwork"]
            var playing = projection["now_playing"] as! [String: Any]
            let source = "https://open.spotify.com/track/" + providerID
            playing["item_id"] = providerID
            playing["subject_uri"] = "spotify:track:" + providerID
            playing["source_url"] = source
            playing["attribution"] = ["provider": "Spotify", "mark": "spotify", "url": source]
            playing["track"] = title
            projection["now_playing"] = playing
        }
    }

    let second = try replacement("Second fixture track", providerID: String(repeating: "B", count: 22),
                                 sequence: first.passive_session.delivery_sequence + 1)
    let third = try replacement("Third fixture track", providerID: String(repeating: "C", count: 22),
                                sequence: first.passive_session.delivery_sequence + 2)
    let suite = "widget-track-qualification-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = PassiveSessionSurfaceModel()
    var next: Result<DJConnectPassiveSurfaceResponse, Error> = .success(first)
    var grants = 0
    var cacheError: Error?
    var diagnostics: [String] = []
    model.onDiagnostic = { diagnostics.append($0) }
    model.onChange = { [weak model] in
        do {
            try DJConnectPassiveSurfaceCache.replace(model?.caches[.widget], surface: .widget, in: defaults)
        } catch { cacheError = error }
    }
    let services = PassiveSessionSurfaceModel.Services(
        available: { true }, authorize: { _, _, _ in nil },
        read: { _, _, _ in try next.get() }, image: { _, _ in Data() },
        negotiate: { (1, 4) },
        authorizeVersioned: { _, _, enabled, version in
            #expect(enabled && version == 4)
            grants += 1
            return first
        },
        readVersioned: { _, _, _, _ in try next.get() })
    func displayedTrack() -> String? {
        let now = Date()
        return DJConnectPassiveSurfaceCache.load(surface: .widget, from: defaults, at: now)?
            .projection.currentPlayback(at: now)?.track
    }

    model.bind(owner: "profile-A", sessionID: first.passive_session.session_id, foreground: true)
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    #expect(displayedTrack() == "Fixture track")
    next = .success(second)
    await model.refreshAndWait(services)
    #expect(displayedTrack() == "Second fixture track")

    next = .failure(URLError(.resourceUnavailable))
    await model.refreshAndWait(services)
    #expect(displayedTrack() == "Second fixture track" && model.enabled(.widget))
    #expect(diagnostics.contains("read_failed surface=widget withdraws=false reason=network_\(URLError.Code.resourceUnavailable.rawValue)"))
    next = .success(third)
    await model.refreshAndWait(services)
    #expect(displayedTrack() == "Third fixture track")

    next = .success(second)
    await model.refreshAndWait(services)
    #expect(displayedTrack() == "Third fixture track")

    next = .failure(DJConnectError.profile(code: .profileAccessDenied, statusCode: 403, message: nil))
    await model.refreshAndWait(services)
    #expect(displayedTrack() == nil && !model.enabled(.widget))
    #expect(diagnostics.contains("read_failed surface=widget withdraws=true reason=authority_withdrawn"))
    #expect(grants == 1)
    #expect(cacheError == nil)
}

@Test(.isolatedClientResources) func passiveActivityArtworkRequiresCurrentMatchingPushAndPresentation() throws {
    let response = try passiveCurrent(surface: .liveActivity)
    let id = UUID().uuidString, generation = UUID().uuidString
    let png = try passivePNG()
    let cache = try DJConnectPassiveSurfaceCache(projection: response.passive_session,
        pixels: ["now_playing": png]).forActivityPresentation(id)
    let now = Date(), ms = Int64(now.timeIntervalSince1970 * 1000)
    let rich = try #require(DJConnectPassiveActivityContent(cache: cache, at: now))
    let song = try #require(rich.nowPlaying)
    let snapshot = DJConnectSessionSurfaceSnapshot(observedAt: now, rich: rich)
    let receipt = DJConnectOrdinaryLiveActivityRegistration(operationID: "fixture",
        expiresAtMilliseconds: ms + 90_000, updateScope: .privateExistingActivityPlayback)
    let permission = try #require(DJConnectDirectActivityPlaybackPermission(presentationID: id,
        generation: generation, receipt: receipt, at: now))
    func frame(_ item: String) throws -> DJConnectDirectActivityPlayback {
        let wire: [String: Any] = ["schema": "djc_activity_playback/1", "presentation_id": id,
            "presentation_generation": generation, "revision": 1, "source_observed_at_ms": ms - 1,
            "source_expires_at_ms": ms + 60_000, "playback": ["item_id": item, "title": song.track,
                "artist": song.artist, "position_ms": 1000, "duration_ms": 180000, "is_playing": true] as [String: Any]]
        return try JSONDecoder().decode(DJConnectDirectActivityPlayback.self, from: JSONSerialization.data(withJSONObject: wire))
    }
    let push = try frame(song.item_id)
    let other = try frame("aaaaaaaaaaaaaaaaaaaaaaaa")
    let suite = "test.cover." + UUID().uuidString
    let shared = try #require(UserDefaults(suiteName: suite))
    defer { shared.removePersistentDomain(forName: suite) }
    DJConnectDirectActivityPlaybackPermission.replace(permission, in: shared)
    var fields = DJConnectActivityPlaybackCover.request(push, activity: "A", operation: "fixture")
    fields["width"] = .integer(64); fields["height"] = .integer(64)
    fields["expires_at_ms"] = .integer(ms + 30_000)
    fields["mime_type"] = .string("image/png")
    fields["image_b64"] = .string(png.base64EncodedString())
    fields["bytes_sha256"] = .string(SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined())
    func decodeCover(_ fields: [String: DirectRichWireJSON]) throws -> DJConnectActivityPlaybackCover {
        try .init(reply: DirectRichWireJSON.object(fields).canonicalData(), frame: push, activity: "A", operation: "fixture", now: now)
    }
    try decodeCover(fields).store(for: push, in: shared, at: now)
    #expect(DJConnectActivityPlaybackCover.image(for: push, in: shared, at: now) == png)
    #expect(DJConnectActivityPlaybackCover.image(for: other, in: shared, at: now) == nil)
    #expect(DJConnectActivityPlaybackCover.image(for: push, in: shared, at: now.addingTimeInterval(31)) == nil)
    #expect(!DJConnectActivityPlaybackCover.needsRead(for: push, in: shared, at: now, registeredWake: false))
    #expect(DJConnectActivityPlaybackCover.needsRead(for: push, in: shared, at: now, registeredWake: true))
    fields["expires_at_ms"] = .integer(ms + 60_000)
    try decodeCover(fields).store(for: push, in: shared, at: now)
    #expect(!DJConnectActivityPlaybackCover.needsRead(for: push, in: shared, at: now, registeredWake: true))
    #expect(DJConnectActivityPlaybackCover.image(for: push, in: shared, at: now.addingTimeInterval(31)) == png)
    #expect(DJConnectActivityPlaybackCover.image(for: push, in: shared, at: now.addingTimeInterval(61)) == nil)
    for key in ["activity_id", "presentation_generation", "registration_operation_id", "item_id", "revision", "bytes_sha256", "extra"] {
        var changed = fields
        changed[key] = .string("wrong")
        #expect(throws: (any Error).self) { try decodeCover(changed) }
    }
    DJConnectDirectActivityPlaybackPermission.replace(nil, in: shared)
    #expect(DJConnectActivityPlaybackCover.image(for: push, in: shared, at: now) == nil)
    func cover(_ source: DJConnectPassiveSurfaceCache, _ update: DJConnectDirectActivityPlayback,
               _ grant: DJConnectDirectActivityPlaybackPermission?, stale: Bool = false, time: Date) -> Data? {
        source.playbackCover(for: update, presentationID: id, permission: grant, snapshot: snapshot, at: time, stale: stale)
    }
    let stored = try JSONDecoder().decode(DJConnectPassiveSurfaceCache.self, from: JSONEncoder().encode(cache))
    #expect(cover(stored, push, permission, time: now) == png)
    #expect(cover(stored, other, permission, time: now) == nil)
    #expect(cover(stored, push, nil, time: now) == nil)
    #expect(cover(stored, push, permission, stale: true, time: now) == nil)
    #expect(cover(stored, push, permission, time: push.expiresAt) == nil)
    #expect(cover(stored.forActivityPresentation(UUID().uuidString), push, permission, time: now) == nil)
    #expect(cover(stored.forActivityPresentation(nil), push, permission, time: now) == nil)
}

@Test(.isolatedClientResources) @MainActor func passiveAutomaticAuthorizationRecoversOnlyLocalContention() async throws {
    let model = PassiveSessionSurfaceModel(), response = try passiveCurrentWidgetV4()
    let payload = try JSONSerialization.data(withJSONObject: passiveResponseObject(response))
    let wire = PassiveWire { _ in (200, "application/json", payload) }
    defer { wire.close() }
    let client = wire.client()
    let resources = DJConnectTransportResources.current
    for _ in 0..<2 {
        try await resources.artwork.acquire()
        try await resources.passiveAuthorization.acquire()
    }
    var events = [String]()
    model.onDiagnostic = { events.append($0) }
    let services = PassiveSessionSurfaceModel.Services(available: { true }, authorize: { _, _, _ in nil },
        read: { _, _, _ in response }, image: { _, _ in Data() }, negotiate: { (1, 4) },
        authorizeVersioned: { session, surface, enabled, version in
            try await client.authorizePassiveSurface(sessionID: session, surface: surface, enabled: enabled,
                projectionVersion: version, retainedLatest: true)
        })
    model.bind(owner: "A", sessionID: response.passive_session.session_id, foreground: true)
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    #expect(events.contains("authorize_failed surface=widget reason=local_capacity_before_dispatch"))
    #expect(!model.enabled(.widget))
    for _ in 0..<2 { await resources.passiveAuthorization.release() }
    await model.reconcileAutomatic(surfaces: [.widget], services: services)
    for _ in 0..<2 { await resources.artwork.release() }
    #expect(model.enabled(.widget))
}

@Test(.isolatedClientResources) @MainActor func passiveProjectionReadDoesNotWaitForArtworkOrAuthorization() async throws {
    let response = try passiveCurrentWidgetV4()
    let payload = try JSONSerialization.data(withJSONObject: passiveResponseObject(response))
    let wire = PassiveWire { request in
        #expect(request.url?.path.hasSuffix("/read") == true)
        return (200, "application/json", payload)
    }
    defer { wire.close() }
    let client = wire.client()
    let resources = DJConnectTransportResources.current
    for _ in 0..<2 {
        try await resources.artwork.acquire()
        try await resources.passiveAuthorization.acquire()
    }
    let read = try await client.readPassiveSurface(sessionID: response.passive_session.session_id,
                                                    surface: .widget, grantID: response.grant_id, projectionVersion: 4)
    #expect(read.grant_id == response.grant_id)
}
