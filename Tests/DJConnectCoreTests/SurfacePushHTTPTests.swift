import Foundation
import CryptoKit
import Testing
@testable import DJConnectCore

private final class SurfacePushHTTPWire: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) static private var requests: [URLRequest] = []
    nonisolated(unsafe) static private var response = Data()
    nonisolated(unsafe) static private var coverResponse: Data?
    nonisolated(unsafe) static private var code = 200
    nonisolated(unsafe) static private var headerPatch: [String:String] = [:]
    nonisolated(unsafe) static private var initialCodes: [Int] = []
    nonisolated(unsafe) static private var initialBodies: [Data?] = []
    nonisolated(unsafe) static private var networkFailures: [URLError.Code?] = []
    static func setup(_ data: Data, code: Int = 200, headers: [String:String] = [:], initial: [Int] = [],
                      cover: Data? = nil, failures: [URLError.Code?] = [], bodies: [Data?] = []) {
        lock.withLock {
            requests = [];response = data;coverResponse = cover;Self.code = code;headerPatch = headers
            initialCodes = initial;networkFailures = failures;initialBodies = bodies
        }
    }
    static var captured: [URLRequest] { lock.withLock { requests } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var captured = request
        if captured.httpBody == nil, let stream = captured.httpBodyStream {
            stream.open(); defer { stream.close() }; var bytes = Data(); var buffer = [UInt8](repeating:0,count:2048)
            while true {
                let count = stream.read(&buffer,maxLength:buffer.count)
                if count <= 0 { break }; bytes.append(contentsOf:buffer.prefix(count))
                if bytes.count > 16384 { break }
            }
            captured.httpBody = bytes
        }
        let (body,code,patch,failure) = Self.lock.withLock {
            Self.requests.append(captured)
            let next = Self.initialCodes.isEmpty ? Self.code : Self.initialCodes.removeFirst()
            let defaultBody = captured.url?.lastPathComponent == "read-cover-v1" ? Self.coverResponse ?? Self.response : Self.response
            let data = Self.initialBodies.isEmpty ? defaultBody : Self.initialBodies.removeFirst() ?? defaultBody
            let failure = Self.networkFailures.isEmpty ? nil : Self.networkFailures.removeFirst()
            return (data, next, Self.headerPatch, failure)
        }
        if let failure {
            client?.urlProtocol(self,didFailWithError:URLError(failure))
            return
        }
        var headers = ["Content-Type":"application/json; charset=utf-8","Cache-Control":"no-store","Referrer-Policy":"no-referrer","X-Content-Type-Options":"nosniff"]
        headers.merge(patch) { _, new in new }
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:code,httpVersion:nil,headerFields:headers)!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:body);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
private func pushHTTPFixture(_ kind: String) throws -> [String:Any] {
    let url = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/surface-push-core-12675bc-http.json")
    let root = try #require(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any])
    return try #require((root["cases"] as? [[String:Any]])?.first { row in
        row["kind"] as? String == kind && row["status"] as? Int == 200
    })
}
private func pushHTTPConfig() -> URLSessionConfiguration {
    let c = URLSessionConfiguration.ephemeral;c.protocolClasses = [SurfacePushHTTPWire.self]
    c.httpAdditionalHeaders = ["Authorization":"Bearer forbidden-ambient-app-token","X-Ambient-Identity":"forbidden"]
    return c
}
@Suite(.serialized) @MainActor struct SurfacePushHTTPTests {
    private func client(clientType: DJConnectClientType = .ios) -> DJConnectClient {
        let s = URLSession(configuration:pushHTTPConfig())
        return DJConnectClient(baseURL:URL(string:"http://127.0.0.1:18766")!,
            identity:.init(deviceID:"djconnect-\(clientType.rawValue)-ABCDEF123456",deviceName:"Fixture",clientType:clientType,firmware:"4.0.0",
                platform: clientType == .macos ? .macos : .ios),
            tokenStore:DJConnectInMemoryTokenStore(token:"paired-fixture-token"),session:s)
    }
    @Test func onlineWidgetRegistrationReceiptMatchesOnlyTheExactOperation() throws {
        let operation = "019a5c90-8420-7a13-8b10-d97f4d123456"
        let request = try #require(DJConnectSurfacePushRequest(
            identity: client().identity, sessionID: "session-A", operationID: operation,
            platform: "ios", osVersion: "27.0", target: [
                "instance_id": "widget-A", "app_bundle_id": "dev.djconnect.ios",
                "extension_bundle_id": "dev.djconnect.ios.track-insight-widget",
                "widget_kind": "DJConnectSessionWidget"],
            token: Data(repeating: 1, count: 32), environment: "production",
            consent: ["background_read": true, "os_snapshot_cache": true, "locked_display": false,
                      "external_push_content": false, "allow_remote_start": false], expected: nil))
        let receipt: [String: Any] = ["registration_id": "surface-A", "generation": "generation-A",
            "revision": 1, "state": "registered", "expires_at_ms": 2_000_000_000_000,
            "token_role": "widget", "platform": "ios", "last_error": NSNull(), "cache_policy": "private,no-store"]
        let original: [String: Any] = ["contract_version": 1, "success": true,
                                      "operation_id": operation, "registration": receipt]
        let accepted = try DJConnectWidgetOnlineReceipt.decode(
            JSONSerialization.data(withJSONObject: original), matching: request)
        #expect(accepted.registration_id == "surface-A")
        for (field, value) in [("operation_id", "another-operation"), ("credential", "unexpected-read-bearer")] {
            var changed = original
            changed[field] = value
            let bytes = try JSONSerialization.data(withJSONObject: changed)
            #expect(throws: DJConnectError.self) { try DJConnectWidgetOnlineReceipt.decode(bytes, matching: request) }
        }
        var rotated = receipt
        rotated["revision"] = 2
        let wrongRevision = try JSONSerialization.data(withJSONObject: original.merging(["registration": rotated]) { _, rhs in rhs })
        #expect(throws: DJConnectError.self) { try DJConnectWidgetOnlineReceipt.decode(wrongRevision, matching: request) }
    }

    @Test(.isolatedClientResources) func privateAskDJReadUsesPairedDeviceAndNoCache() async throws {
        let messageID = try #require(UUID(uuidString: "ed73b23a-caa5-4790-8b45-8343b17df853"))
        let origin = client()
        let built = try origin.privateAskDJReplyRequest(clientMessageID: messageID)
        #expect(built.cachePolicy == .reloadIgnoringLocalCacheData)
        SurfacePushHTTPWire.setup(Data("""
            {"success":true,"history_persisted":false,"text":"Private reply","conversation":{"schema_version":1,"history_scope":"private_ephemeral"}}
            """.utf8))

        let reply = try await origin.privateAskDJReply(clientMessageID: messageID)
        #expect(reply.isPrivateEphemeralResponse)
        #expect(reply.text == "Private reply")

        let sent = try #require(SurfacePushHTTPWire.captured.first)
        let url = try #require(sent.url)
        #expect(sent.httpMethod == "GET")
        #expect(sent.httpBody == nil)
        #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer paired-fixture-token")
        #expect(url.path == "/api/djconnect/v1/ask_dj/private_reply")
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items == [
            URLQueryItem(name: "device_id", value: "djconnect-ios-ABCDEF123456"),
            URLQueryItem(name: "client_type", value: "ios"),
            URLQueryItem(name: "client_message_id", value: "ed73b23a-caa5-4790-8b45-8343b17df853"),
        ])
    }

    @Test func privateAskDJNoticeRequiresExactLocatorAndOriginalExpiry() throws {
        let rawID = "ed73b23a-caa5-4790-8b45-8343b17df853"
        let deadline = Date(timeIntervalSince1970: 2_000_000_000)
        var payload: [AnyHashable: Any] = [
            "event_type": "ask_dj_response",
            "open_target": "ask_dj_private",
            "client_message_id": rawID,
            "private_reply_expires_at": 2_000_000_000,
        ]
        let notice = try #require(DJConnectPrivateAskDJNotice(notification: payload))
        #expect(notice.clientMessageID.uuidString.lowercased() == rawID)
        #expect(notice.isPending(at: deadline.addingTimeInterval(-1)))
        #expect(!notice.isPending(at: deadline))
        payload["client_message_id"] = rawID.uppercased()
        #expect(DJConnectPrivateAskDJNotice(notification: payload) == nil)
        payload["client_message_id"] = rawID
        payload.removeValue(forKey: "private_reply_expires_at")
        #expect(DJConnectPrivateAskDJNotice(notification: payload) == nil)
    }

    @Test(.isolatedClientResources) func retainedWidgetHTTPSeparatesPairedAndBackgroundAuthority() async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/retained-widget-background-core-wire.json")
        let fixture = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let examples = try #require(fixture["examples"] as? [String: [String: Any]])
        var authorized = try #require(examples["authorized"])
        var read = try #require(examples["read"])
        var receipt = try #require(read["registration"] as? [String: Any])
        let projection = try #require(read["passive_session"] as? [String: Any])
        let session = try #require(projection["session_id"] as? String)
        let binding = try #require(projection["binding_id"] as? String)
        let generation = try #require(projection["generation"] as? String)
        let originalGrant = DJConnectRetainedWidgetGrant(id: "fixture-grant", sessionID: session,
            bindingID: binding, generation: generation)
        let asOf = try #require(projection["as_of"] as? String)
        let observed = try #require(DJConnectHistoryEntry.date(asOf))
        let expiry = Int64(Date().addingTimeInterval(60).timeIntervalSince1970 * 1000)
        authorized["expires_at_ms"] = expiry
        receipt["expires_at_ms"] = expiry
        read["registration"] = receipt
        let original = try JSONDecoder().decode(DJConnectSurfacePushReceipt.self,
            from: JSONSerialization.data(withJSONObject: receipt))
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))

        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: authorized))
        let grant = try await client().authorizeRetainedWidget(sessionID: session, grantID: "fixture-grant",
            original: original, originalDeadline: deadline, isCurrent: { true })
        let paired = try #require(SurfacePushHTTPWire.captured.first)
        #expect(paired.url?.lastPathComponent == "retained-authorize")
        #expect(paired.value(forHTTPHeaderField: "Authorization") == "Bearer paired-fixture-token")
        let pairedBytes = try #require(paired.httpBody)
        let pairedBody = try #require(JSONSerialization.jsonObject(with: pairedBytes) as? [String: Any])
        #expect(Set(pairedBody.keys) == ["contract_version", "device_id", "client_type", "session_id", "registration_id", "grant_id"])

        let transport = try DJConnectSurfaceBackgroundHTTP(baseURL: URL(string: "http://127.0.0.1:18766")!,
            configuration: pushHTTPConfig(), nowMS: { Int64(observed.timeIntervalSince1970 * 1000) + 1 })
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: read))
        let accepted = try await transport.retainedWidgetRead(grant, original: original,
            grant: originalGrant, originalDeadline: deadline, isCurrent: { true })
        #expect(accepted.session_id == session)
        let background = try #require(SurfacePushHTTPWire.captured.first)
        #expect(background.url?.lastPathComponent == "retained-read")
        #expect(background.value(forHTTPHeaderField: "Authorization") == "Bearer " + grant.credential)
        #expect(background.value(forHTTPHeaderField: "X-DJConnect-Device-ID") == nil)
        let backgroundBytes = try #require(background.httpBody)
        let backgroundBody = try #require(JSONSerialization.jsonObject(with: backgroundBytes) as? [String: Any])
        #expect(Set(backgroundBody.keys) == ["contract_version", "registration_id"])

        let shortlyAfterObservation = Int64(observed.timeIntervalSince1970 * 1000) + 10
        var expiringReceipt = receipt
        expiringReceipt["expires_at_ms"] = shortlyAfterObservation
        var expiringRead = read
        expiringRead["registration"] = expiringReceipt
        let expiring = try JSONDecoder().decode(DJConnectRetainedWidgetRead.self,
            from: JSONSerialization.data(withJSONObject: expiringRead))
        let receiptDeadline = Date(timeIntervalSince1970: Double(shortlyAfterObservation) / 1000)
        #expect(expiring.matches(expiring.registration, grant: originalGrant, now: receiptDeadline.addingTimeInterval(-0.001)))
        #expect(expiring.passive_session.isCurrent(at: receiptDeadline))
        #expect(!expiring.matches(expiring.registration, grant: originalGrant, now: receiptDeadline))

        for field in ["binding_id", "generation"] {
            var substituted = read
            var wrongProjection = projection
            wrongProjection[field] = "different-grant-coordinate"
            substituted["passive_session"] = wrongProjection
            SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: substituted))
            await #expect(throws: DJConnectError.self) {
                try await transport.retainedWidgetRead(grant, original: original,
                    grant: originalGrant, originalDeadline: deadline, isCurrent: { true })
            }
        }
        receipt["revision"] = original.revision + 1
        read["registration"] = receipt
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: read))
        await #expect(throws: DJConnectError.self) {
            try await transport.retainedWidgetRead(grant, original: original,
                grant: originalGrant, originalDeadline: deadline, isCurrent: { true })
        }
        SurfacePushHTTPWire.setup(Data())
        await #expect(throws: DJConnectError.self) {
            try await transport.retainedWidgetRead(grant, original: original,
                grant: originalGrant, originalDeadline: ContinuousClock.now, isCurrent: { true })
        }
        #expect(SurfacePushHTTPWire.captured.isEmpty)
    }
    @Test(.isolatedClientResources) func backgroundReadUsesOnlyOriginalSeparateCredentialAndClosedRequest() async throws {
        let fixture = try pushHTTPFixture("read"), registered = try pushHTTPFixture("register")
        let registration = try JSONDecoder().decode(DJConnectSurfacePushResponse.self,from:JSONSerialization.data(withJSONObject:registered["response_body"]!))
        let read = try #require(registration.background_read)
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject:fixture["response_body"]!))
        let wire = try DJConnectSurfaceBackgroundHTTP(baseURL:URL(string:"http://127.0.0.1:18766")!,configuration:pushHTTPConfig(),nowMS:{0})
        let result = try await wire.read(read,isCurrent:{true})
        #expect(result.success && result.registration.registration_id == read.registration_id)
        let request = try #require(SurfacePushHTTPWire.captured.first)
        #expect(SurfacePushHTTPWire.captured.count == 1)
        #expect(request.url?.path == "/api/djconnect/v1/push/surface/read" && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField:"Authorization") == "Bearer " + read.credential)
        #expect(request.value(forHTTPHeaderField:"X-Ambient-Identity") == nil)
        #expect(request.value(forHTTPHeaderField:"X-DJConnect-Device-ID") == nil)
        let requestBytes = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with:requestBytes) as? [String:Any])
        #expect(Set(object.keys) == ["contract_version","registration_id"])
    }
    @Test(.isolatedClientResources) func pairedRegistrationMatchesOriginalCoreRequestWithoutRetryOrRoleCoercion() async throws {
        let fixture = try pushHTTPFixture("register"), raw = try #require(fixture["request_json"] as? [String:Any])
        let c = client()
        let request = try #require(DJConnectSurfacePushRequest(identity:c.identity,sessionID:raw["session_id"] as! String,
            operationID:raw["operation_id"] as! String,platform:"ios",osVersion:"26.0",target:raw["target"] as! [String:String],
            token:Data(repeating:0xaa,count:32),environment:"sandbox",consent:raw["consent"] as! [String:Bool],expected:nil))
        let object = try #require(JSONSerialization.jsonObject(with:request.bytes) as? NSDictionary)
        #expect(object.isEqual(to:raw))
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject:fixture["response_body"]!))
        #expect(try await c.registerSurfacePush(request,isCurrent:{true}).success)
        #expect(SurfacePushHTTPWire.captured.count == 1)
        #expect(SurfacePushHTTPWire.captured[0].value(forHTTPHeaderField:"Authorization") == "Bearer paired-fixture-token")
        #expect(SurfacePushHTTPWire.captured[0].value(forHTTPHeaderField:"X-Ambient-Identity") == nil)
        SurfacePushHTTPWire.setup(Data("{}".utf8),code:503)
        await #expect(throws:(any Error).self) { _ = try await c.registerSurfacePush(request,isCurrent:{true}) }
        #expect(SurfacePushHTTPWire.captured.count == 1)
        SurfacePushHTTPWire.setup(Data(), failures: [.cannotConnectToHost])
        await #expect(throws: DJConnectError.invalidResponse) { _ = try await c.registerSurfacePush(request,isCurrent:{true}) }
        #expect(SurfacePushHTTPWire.captured.count == 1)
        SurfacePushHTTPWire.setup(Data("{}".utf8))
        await #expect(throws:(any Error).self) { _ = try await c.registerSurfacePush(request,isCurrent:{false}) }
        #expect(SurfacePushHTTPWire.captured.isEmpty)
    }
    @Test(.isolatedClientResources) func contextAndStatusAreMetadataOnlyAndDoNotRegister() async throws {
        let c = client()
        for kind in ["context","status"] {
            let fixture = try pushHTTPFixture(kind)
            SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject:fixture["response_body"]!))
            if kind == "context" { _ = try await c.surfacePushContext(sessionID:"synthetic-session",isCurrent:{true}) }
            else {
                let r = fixture["response_body"] as! [String:Any], registration = r["registration"] as! [String:Any]
                _ = try await c.surfacePushStatus(sessionID:"synthetic-session",registrationID:registration["registration_id"] as! String,isCurrent:{true})
            }
            #expect(SurfacePushHTTPWire.captured.count == 1 && SurfacePushHTTPWire.captured[0].url?.lastPathComponent == kind)
        }
    }
    @Test(.isolatedClientResources) func responsePrivacyEncodingAndSizeFailuresNeverRetry() async throws {
        let c = client()
        for patch in [["Cache-Control":"public"],["Content-Encoding":"gzip"],["Content-Type":"text/html"],["Referrer-Policy":"unsafe-url"]] {
            SurfacePushHTTPWire.setup(Data("{}".utf8),headers:patch)
            await #expect(throws:(any Error).self) { _ = try await c.surfacePushContext(sessionID:"synthetic-session",isCurrent:{true}) }
            #expect(SurfacePushHTTPWire.captured.count == 1)
        }
        SurfacePushHTTPWire.setup(Data(repeating:32,count:65537))
        await #expect(throws:(any Error).self) { _ = try await c.surfacePushContext(sessionID:"synthetic-session",isCurrent:{true}) }
        #expect(SurfacePushHTTPWire.captured.count == 1)
    }
    @Test(.isolatedClientResources) func strictWireRejectsDecodedDuplicateKeysAmbiguousNumbersAndDeepObjects() throws {
        for body in [#"{"success":true,"\u0073uccess":false}"#, #"{"x":{"id":1,"id":2}}"#, #"{"x":[{"id":1,"id":2}]}"#,
                     #"{"x":9007199254740992}"#, #"{"x":1.0}"#, #"{"x":1e2}"#, #"{"x":01}"#, #"{"x":"\ud800"}"#,
                     String(repeating:"{\"x\":",count:18)+"null"+String(repeating:"}",count:18)] {
            #expect(throws:(any Error).self) { try DJConnectSurfacePushJSON.validate(Data(body.utf8)) }
        }
        for kind in ["register","context","status","read","revoke"] {
            try DJConnectSurfacePushJSON.validate(JSONSerialization.data(withJSONObject:pushHTTPFixture(kind)["response_body"]!))
        }
    }
}

@MainActor private final class SurfaceHTTPAuthority { var current = true }
extension SurfacePushHTTPTests {
    @Test(.isolatedClientResources) func closedRequestRejectsUnconsentedRolesStartAndInvalidNativeTargets() throws {
        let raw = try #require(pushHTTPFixture("register")["request_json"] as? [String:Any])
        let identity = DJConnectIdentity(deviceID:"djconnect-ios-ABCDEF123456",deviceName:"Fixture",clientType:.ios,firmware:"4.0.0",platform:.ios)
        let target = raw["target"] as! [String:String], consent = raw["consent"] as! [String:Bool]
        func request(_ t: [String:String], _ c: [String:Bool], platform: String = "ios", version: String = "26.0", token: Data = Data(repeating:1,count:32)) -> DJConnectSurfacePushRequest? {
            .init(identity:identity,sessionID:raw["session_id"] as! String,operationID:raw["operation_id"] as! String,
                  platform:platform,osVersion:version,target:t,token:token,environment:"sandbox",consent:c,expected:nil)
        }
        #expect(request(target,consent) != nil)
        #expect(request(target,consent,version:"25.0") == nil)
        #expect(request(target,consent,platform:"watchos") == nil)
        #expect(request(target,consent,token:Data([1])) == nil)
        for (flag,value) in [("external_push_content",true),("allow_remote_start",true),("background_read",false),("os_snapshot_cache",false)] {
            var c = consent;c[flag] = value;#expect(request(target,c) == nil)
        }
        let activity = ["instance_id":"original-presentation","app_bundle_id":"dev.djconnect.ios","activity_id":"original-activity","attributes_type":"DJConnectSessionLiveActivityAttributes"]
        #expect(request(activity,consent) == nil) // Widget consent never becomes Activity export consent.
        var export = consent; export["locked_display"] = true;export["external_push_content"] = true
        #expect(request(activity,export) != nil) // Wire support only, not admitted operator rights.
        #expect(request(activity,export,platform:"ipados") != nil)
        for (key, value) in [("app_bundle_id","dev.djconnect.mac"), ("attributes_type","TrackInsightLiveActivityAttributes")] {
            var wrong = activity; wrong[key] = value
            #expect(request(wrong,export) == nil)
            #expect(DJConnectSurfacePushTaskOwner.Candidate(role:.liveActivityUpdate,token:Data(repeating:1,count:32),
                platform:"ios",osVersion:"26.0",environment:"sandbox",target:wrong) == nil)
        }
        var start = activity;start.removeValue(forKey:"activity_id")
        #expect(request(start,export) == nil)
    }
    @Test(.isolatedClientResources) func watchBackgroundReadUsesOnlyItsRegistrationAndGrant() async throws {
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let nowMS = Int64(now.timeIntervalSince1970 * 1000)
        let date = ISO8601DateFormatter()
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        let registration: [String: Any] = ["registration_id": "watch-reg", "generation": "reg-generation",
            "revision": 1, "state": "registered", "expires_at_ms": nowMS + 60_000,
            "token_role": "widget", "platform": "watchos", "cache_policy": "private,no-store", "last_error": NSNull()]
        let credential = "djcsurface_" + String(repeating: "A", count: 43)
        let read: [String: Any] = ["registration_id": "watch-reg", "credential": credential,
            "expires_at_ms": nowMS + 60_000, "scope": "exact_original_surface_read_only", "cache_policy": "private,no-store"]
        let original = try JSONDecoder().decode(DJConnectSurfacePushReceipt.self, from: JSONSerialization.data(withJSONObject: registration))
        let token = try JSONDecoder().decode(DJConnectSurfaceBackgroundRead.self, from: JSONSerialization.data(withJSONObject: read))
        let unavailable = ["state": "unavailable", "reason": "not_prepared"]
        let frame: [String: Any] = ["schema_version": 1, "scope": "paired_watch_widget_v1", "surface": "watch_widget",
            "binding_id": "watch-binding", "generation": "watch-generation", "session_id": "watch-session",
            "delivery_sequence": 2, "as_of": date.string(from: now), "observed_at": date.string(from: now.addingTimeInterval(-2)),
            "expires_at": date.string(from: now.addingTimeInterval(30)), "state": "active",
            "cache_policy": ["scope": "current_watch_widget_only", "maximum_seconds": 120, "renew_on_read": false,
                "locked_display": true, "os_pixel_erasure": "best_effort_when_learned"],
            "mood": ["value": "groove", "revision": 1], "artwork": [],
            "now_playing_status": unavailable, "artwork_status": unavailable, "revision": "watch-revision"]
        let grant = try JSONDecoder().decode(DJConnectWatchWidgetResponse.self, from: JSONSerialization.data(withJSONObject:
            ["success": true, "contract_version": 1, "grant_id": "watch-grant", "passive_session": frame]))
        let response: [String: Any] = ["success": true, "contract_version": 1, "registration": registration,
            "passive_session": frame, "cache_policy": "private,no-store", "artwork_b64": NSNull()]
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: response))
        let wire = try DJConnectSurfaceBackgroundHTTP(baseURL: URL(string: "http://127.0.0.1:18766")!,
            configuration: pushHTTPConfig(), nowMS: { nowMS })
        let result = try await wire.watchWidgetRead(token, original: original, grant: grant,
            originalDeadline: deadline, isCurrent: { true })
        #expect(result.projection.mood.value == "groove")
        let request = try #require(SurfacePushHTTPWire.captured.first)
        #expect(request.url?.path.hasSuffix("/push/surface/watch-read") == true)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + credential)
        for stale: [String: Any] in [["binding_id": "other-watch-binding"], ["delivery_sequence": 1]] {
            let rejectedFrame = frame.merging(stale) { _, next in next }
            var rejectedResponse = response
            rejectedResponse["passive_session"] = rejectedFrame
            SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: rejectedResponse))
            await #expect(throws: DJConnectError.invalidResponse) {
                _ = try await wire.watchWidgetRead(token, original: original, grant: grant,
                    originalDeadline: deadline, isCurrent: { true })
            }
        }

        // A later response cannot replay a still-valid frame from before an
        // earlier successful read, or renew the same observation's deadline.
        var newer = frame
        newer["observed_at"] = date.string(from: now.addingTimeInterval(-1))
        newer["delivery_sequence"] = 4
        newer["mood"] = ["value": "energy", "revision": 2]
        var acceptedResponse = response
        acceptedResponse["passive_session"] = newer
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: acceptedResponse))
        let accepted = try await wire.watchWidgetRead(token, original: original, grant: grant,
            originalDeadline: deadline, isCurrent: { true })
        let floor = try DJConnectWatchWidgetReadFloor(grant: grant).advancing(to: accepted.projection)
        for rewound: [String: Any] in [
            ["delivery_sequence": 3], ["observed_at": frame["observed_at"]!],
            ["mood": ["value": "chill", "revision": 1]],
            ["expires_at": date.string(from: now.addingTimeInterval(31))],
        ] {
            var rejectedResponse = response
            rejectedResponse["passive_session"] = newer.merging(rewound) { _, next in next }
            SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: rejectedResponse))
            await #expect(throws: DJConnectError.invalidResponse) {
                _ = try await wire.watchWidgetRead(token, original: original, grant: grant,
                    originalDeadline: deadline, floor: floor, isCurrent: { true })
            }
        }

        var extraRegistration = registration
        extraRegistration["session_id"] = "unverified-coordinate"
        for extra in [["profile": "unrecognized"], ["registration": extraRegistration]] as [[String: Any]] {
            let extended = response.merging(extra) { _, next in next }
            SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: extended))
            await #expect(throws: DJConnectError.invalidResponse) {
                _ = try await wire.watchWidgetRead(token, original: original, grant: grant,
                    originalDeadline: deadline, isCurrent: { true })
            }
        }
        let otherGrant = try JSONDecoder().decode(DJConnectWatchWidgetResponse.self,
            from: JSONSerialization.data(withJSONObject:
                ["success": true, "contract_version": 1, "grant_id": "unrelated-grant", "passive_session": newer]))
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: acceptedResponse))
        await #expect(throws: DJConnectError.invalidResponse) {
            _ = try await wire.watchWidgetRead(token, original: original, grant: otherGrant,
                originalDeadline: deadline, floor: floor, isCurrent: { true })
        }
        #expect(SurfacePushHTTPWire.captured.isEmpty)

        // A fresh extension has just the retained Watch receipt and floor. It
        // performs a live read, without any foreground owner or paired bearer.
        let origin = try #require(URL(string: "https://watch-ha.example.test"))
        let record = try DJConnectWatchWidgetRetainedRead.Record(origin: origin, environment: .sandbox,
            receipt: original, credential: token, floor: floor, savedAt: now, expiresAt: now.addingTimeInterval(50))
        let stored = try JSONEncoder().encode(record)
        #expect(!record.isCurrent(at: now.addingTimeInterval(-1), environment: .sandbox))
        #expect(!record.isCurrent(at: now.addingTimeInterval(50), environment: .sandbox))
        #expect(!record.isCurrent(at: now, environment: .production))

        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: acceptedResponse))
        let absent = try await DJConnectWatchWidgetRetainedRead.read(environment: .sandbox, load: { nil }) { _ in
            Issue.record("Missing shared Keychain item opened an HTTP transport")
            return wire
        }
        #expect(absent == nil && SurfacePushHTTPWire.captured.isEmpty)
        @MainActor final class SharedItem {
            var data: Data?
        }
        let shared = SharedItem()
        shared.data = stored
        let restored = try await DJConnectWatchWidgetRetainedRead.read(environment: .sandbox, load: { shared.data }) { selected in
            #expect(selected == origin)
            return try DJConnectSurfaceBackgroundHTTP(baseURL: selected, configuration: pushHTTPConfig())
        }
        #expect(restored?.playback.projection.delivery_sequence == 4)
        #expect(restored?.isCurrent == true)
        let coldRequest = try #require(SurfacePushHTTPWire.captured.first)
        #expect(coldRequest.url?.absoluteString == "https://watch-ha.example.test/api/djconnect/v1/push/surface/watch-read")
        #expect(coldRequest.value(forHTTPHeaderField: "Authorization") == "Bearer " + credential)
        #expect(coldRequest.value(forHTTPHeaderField: "X-Ambient-Identity") == nil)
        let body = try #require(coldRequest.httpBody)
        #expect(try DirectRichWireJSON.parse(body, maximumBytes: 512) ==
            .object(["contract_version": .integer(1), "registration_id": .string("watch-reg")]))
        shared.data = nil
        #expect(restored?.isCurrent == false)

        // The serialized floor cannot turn a stale frame or a server refusal into a timeline.
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject: response))
        await #expect(throws: DJConnectError.invalidResponse) {
            _ = try await DJConnectWatchWidgetRetainedRead.read(environment: .sandbox, load: { stored }) {
                try DJConnectSurfaceBackgroundHTTP(baseURL: $0, configuration: pushHTTPConfig())
            }
        }
        SurfacePushHTTPWire.setup(Data("{}".utf8), code: 403)
        await #expect(throws: DJConnectError.self) {
            _ = try await DJConnectWatchWidgetRetainedRead.read(environment: .sandbox, load: { stored }) {
                try DJConnectSurfaceBackgroundHTTP(baseURL: $0, configuration: pushHTTPConfig())
            }
        }
    }

    @Test(.isolatedClientResources) func backgroundReadCannotDispatchAfterWithdrawalOrOriginalExpiry() async throws {
        let raw = try pushHTTPFixture("register")
        let registration = try JSONDecoder().decode(DJConnectSurfacePushResponse.self,from:JSONSerialization.data(withJSONObject:raw["response_body"]!))
        let read = try #require(registration.background_read)
        SurfacePushHTTPWire.setup(Data("{}".utf8))
        let expired = try DJConnectSurfaceBackgroundHTTP(baseURL:URL(string:"http://127.0.0.1:18766")!,configuration:pushHTTPConfig(),nowMS:{read.expires_at_ms})
        await #expect(throws:(any Error).self) { _ = try await expired.read(read,isCurrent:{true}) }
        #expect(SurfacePushHTTPWire.captured.isEmpty)
        let wire = try DJConnectSurfaceBackgroundHTTP(baseURL:URL(string:"http://127.0.0.1:18766")!,configuration:pushHTTPConfig(),nowMS:{0})
        let authority = SurfaceHTTPAuthority()
        await #expect(throws:(any Error).self) {
            _ = try await wire.read(read,isCurrent:{ let captured = authority.current;authority.current = false;return captured })
        }
        #expect(SurfacePushHTTPWire.captured.isEmpty)
    }
    @Test(.isolatedClientResources) func actualIOSActivityDefaultCodecKeepsOriginalDatesAndOmitsUnadmittedRichContent() throws {
        let file = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/activity-surface-default-ios-20261023.json")
        let root = try #require(JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [String:Any])
        #expect(root["native_effects"] as? Bool == false)
        let rows = try #require(root["rows"] as? [[String:Any]])
        #expect(rows.count == 3)
        var originalExpiry: Date?
        for row in rows {
            let bytes = Data((try #require(row["default_encoded_utf8"] as? String)).utf8)
            let snapshot = try JSONDecoder().decode(DJConnectSessionSurfaceSnapshot.self,from:bytes)
            #expect(snapshot.rich == nil && row["external_content_admitted"] as? Bool == false)
            #expect(snapshot.expiresAt.timeIntervalSince(snapshot.observedAt) == 120)
            if let originalExpiry { #expect(snapshot.expiresAt == originalExpiry) } else { originalExpiry = snapshot.expiresAt }
            #expect(Int64(floor(snapshot.expiresAt.timeIntervalSince1970 * 1000)) == row["expires_at_ms"] as? Int64)
        }
    }
    @Test(.isolatedClientResources) func v2HTTPJoinsOriginalContextAndRegistrationWithoutLegacyFallback() async throws {
        let fixture = try pushHTTPFixture("register")
        let raw = try #require(fixture["request_json"] as? [String:Any])
        let sessionID = try #require(raw["session_id"] as? String)
        let operationID = try #require(raw["operation_id"] as? String)
        let target = try #require(raw["target"] as? [String:String])
        let consent = try #require(raw["consent"] as? [String:Bool])
        let request = try #require(DJConnectSurfacePushRequest(
            identity:.init(deviceID:"djconnect-ios-ABCDEF123456",deviceName:"Fixture",clientType:.ios,firmware:"4.0.0",platform:.ios),
            sessionID:sessionID, operationID:operationID, platform:"ios",osVersion:"26.0",target:target,
            token:Data(repeating:1,count:32),environment:"sandbox",consent:consent,expected:nil))
        let attempt = try #require(DJConnectSurfacePushContextAttempt(original:request,installation:"http://127.0.0.1:18766",ownerEpoch:UUID()))
        let expiry = Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000
        let handle = "djcctx_" + String(repeating:"A",count:43), purpose = "djcpref_" + String(repeating:"A",count:43)
        let context: [String:Any] = ["success":true,"contract_version":2,"available":true,"context_handle":handle,
            "operation_id":attempt.operationID,"purpose_ref":purpose,"expires_at_ms":expiry,
            "context_expires_at_ms":attempt.startedMS+30_000,"cache_policy":"private,no-store"]
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject:context))
        let c = client(), continuation = try await c.prepareSurfacePush(attempt,isCurrent:{true})
        let originalContextRequest = try #require(SurfacePushHTTPWire.captured.first)
        #expect(originalContextRequest.url?.path == "/api/djconnect/v1/push/surface/context")
        #expect(originalContextRequest.httpBody == attempt.contextBytes)
        var response = try #require(fixture["response_body"] as? [String:Any])
        response["contract_version"] = 2; response["context_handle"] = handle
        response["operation_id"] = attempt.operationID; response["purpose_ref"] = purpose
        var registration = try #require(response["registration"] as? [String:Any])
        registration["expires_at_ms"] = expiry; response["registration"] = registration
        var read = try #require(response["background_read"] as? [String:Any])
        read["expires_at_ms"] = expiry; response["background_read"] = read
        SurfacePushHTTPWire.setup(try JSONSerialization.data(withJSONObject:response))
        let ack = try await c.registerSurfacePush(continuation,isCurrent:{true})
        #expect(ack.success && ack.background_read?.expires_at_ms == expiry)
        #expect(SurfacePushHTTPWire.captured.count == 1)
        let registerRequest = try #require(SurfacePushHTTPWire.captured.first)
        #expect(registerRequest.url?.path == "/api/djconnect/v1/push/surface/register")
        #expect(registerRequest.httpBody == continuation.registerBytes)
        do { _ = try await c.registerSurfacePush(continuation,isCurrent:{false}); Issue.record("Withdrawn continuation dispatched") }
        catch {}
        #expect(SurfacePushHTTPWire.captured.count == 1)
        let expiredAttempt = try #require(DJConnectSurfacePushContextAttempt(original:request,
            installation:"http://127.0.0.1:18766",ownerEpoch:UUID(),previousPurpose:nil,
            nowMS:Int64(Date().timeIntervalSince1970 * 1000)-31_000,
            monotonicNow:ContinuousClock.now.advanced(by:.seconds(-31))))
        do { _ = try await c.prepareSurfacePush(expiredAttempt,isCurrent:{true}); Issue.record("Expired original context attempt dispatched") }
        catch {}
        #expect(SurfacePushHTTPWire.captured.count == 1)
    }

}

extension SurfacePushHTTPTests {
    @Test(.isolatedClientResources) func selectedWatchWidgetRequestKeepsOwnIdentityAndClosedCanonicalTarget() throws {
        let raw = try #require(pushHTTPFixture("register")["request_json"] as? [String: Any])
        let consent = try #require(raw["consent"] as? [String: Bool])
        let identity = DJConnectIdentity(deviceID: "djconnect-watchos-ABCDEF123456", deviceName: "Watch fixture", clientType: .watchos, firmware: "4.1.0", platform: .watchos)
        let target = ["instance_id": "watch-own-instance", "app_bundle_id": "dev.djconnect.ios.watch",
            "extension_bundle_id": "dev.djconnect.ios.watch.complications", "widget_kind": "DJConnectComplication"]
        func request(_ target: [String: String], version: String = "26.0") -> DJConnectSurfacePushRequest? {
            .init(identity: identity, sessionID: raw["session_id"] as! String, operationID: raw["operation_id"] as! String,
                platform: "watchos", osVersion: version, target: target, token: Data(repeating: 1, count: 32),
                environment: "sandbox", consent: consent, expected: nil)
        }
        let selected = try #require(request(target))
        let body = try #require(JSONSerialization.jsonObject(with: selected.bytes) as? [String: Any])
        #expect(body["client_type"] as? String == "watchos" && body["platform"] as? String == "watchos")
        #expect(body["target"] as? [String: String] == target)
        #expect(request(target, version: "25.0") == nil)
        var phone = target; phone["app_bundle_id"] = "dev.djconnect.ios"
        #expect(request(phone) == nil)
        var alias = target; alias["widget_kind"] = "DJConnectNowPlayingComplication"
        #expect(request(alias) == nil)
    }
}

// Synthetic paired HTTP only: these cases qualify consent sequencing, not
// App Attest, an issuer/clock grant, native SDK enrollment or provider delivery.
private final class OrdinaryWidgetConsentWire: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: OrdinaryWidgetConsentFixture] = [:]
    static func install(_ fixture: OrdinaryWidgetConsentFixture) { lock.withLock { fixtures[fixture.host] = fixture } }
    static func remove(_ fixture: OrdinaryWidgetConsentFixture) { _ = lock.withLock { fixtures.removeValue(forKey: fixture.host) } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".ordinary-widget.test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let host = request.url?.host, let fixture = Self.lock.withLock({ Self.fixtures[host] }) else { return }
        do {
            let reply = try fixture.reply(request)
            let headers = ["Content-Type": "application/json", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff"]
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.1); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
private final class OrdinaryWidgetConsentFixture: @unchecked Sendable {
    let host = UUID().uuidString.lowercased()+".ordinary-widget.test"
    let scenario: String
    let operation = UUID()
    private let lock = NSLock()
    private var calls: [URLRequest] = []
    private var live = true
    init(_ scenario: String) { self.scenario = scenario }
    var current: Bool { lock.withLock { live } }
    var requests: [URLRequest] { lock.withLock { calls } }
    func reply(_ request: URLRequest) throws -> (Int, Data) {
        var request = request
        if request.httpBody == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }; var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
            while true { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; bytes.append(buffer, count: count); if bytes.count > 4096 { throw DJConnectError.invalidResponse } }
            request.httpBody = bytes
        }
        let count = lock.withLock { calls.append(request); return calls.count }
        if scenario.hasPrefix("readiness") {
            if scenario == "readinessUnavailable" { return (503, Data()) }
            if scenario == "readinessMissingRoute" { return (404, Data()) }
            if scenario == "readinessLostOwner" { lock.withLock { live = false } }
            if scenario == "readinessDuplicate" {
                return (200, Data(#"{"contract_version":1,"ready":false,"ready":true,"session_id":"fixture-session","platform":"ios","apns_environment":"sandbox"}"#.utf8))
            }
            var value: [String: Any] = ["contract_version": 1, "ready": scenario != "readinessFalse",
                "session_id": "fixture-session", "platform": "ios", "apns_environment": "sandbox"]
            switch scenario {
            case "readinessTablet": value["platform"] = "ipados"; value["apns_environment"] = "production"
            case "readinessWrongSession": value["session_id"] = "another-session"
            case "readinessWrongPlatform": value["platform"] = "ipados"
            case "readinessWrongEnvironment": value["apns_environment"] = "production"
            case "readinessWrongContract": value["contract_version"] = 2
            case "readinessExtra": value["key_id"] = "never-part-of-readiness"
            case "readinessWrongType": value["ready"] = "true"
            default: break
            }
            return (200, try JSONSerialization.data(withJSONObject: value))
        }
        if scenario.hasPrefix("epoch") {
            let post = request.httpMethod == "POST"
            let current = String(repeating: "a", count: 64)
            let successor = String(repeating: "b", count: 64)
            if scenario == "epochBareRetired" {
                return (409, Data(#"{"error":"native_widget_registration_revoked"}"#.utf8))
            }
            if scenario == "epochV1" {
                return (200, Data(#"{"contract_version":1,"enabled":false,"revision":0}"#.utf8))
            }
            if count == 1, scenario == "epochRenewal" || scenario == "epochRetiredUnknownField" {
                var terminal: [String: Any] = ["error": "native_widget_registration_revoked",
                    "contract_version": 2, "consent_epoch": current]
                if scenario == "epochRetiredUnknownField" { terminal["unexpected"] = true }
                return (409, try JSONSerialization.data(withJSONObject: terminal))
            }
            if post, scenario == "epochConflict" {
                return (409, Data(#"{"error":"native_widget_consent_epoch_changed"}"#.utf8))
            }
            let epoch = scenario == "epochRenewal" || (scenario == "epochChangedReadback" && count > 2) ? successor : current
            var response: [String: Any] = ["contract_version": 2, "enabled": count > 1, "revision": count == 1 ? 0 : 1,
                "consent_epoch": epoch]
            if post { response["operation_id"] = operation.uuidString.lowercased() }
            return (200, try JSONSerialization.data(withJSONObject: response))
        }
        if scenario.hasPrefix("widgetOnlineStatus"), request.url?.lastPathComponent == "status" {
            switch scenario {
            case "widgetOnlineStatus403": return (403, Data())
            case "widgetOnlineStatus401": return (401, Data())
            case "widgetOnlineStatus404": return (404, Data())
            case "widgetOnlineStatus503": return (503, Data())
            default: break
            }
            let receipt: [String: Any] = ["registration_id": "surface-A", "generation": "generation-A",
                "revision": scenario.hasSuffix("Mismatch") ? 2 : 1,
                "state": scenario == "widgetOnlineStatusWithdrawn" ? "withdrawn" :
                    (scenario.hasPrefix("widgetOnlineStatusRevoked") ? "revoked" : "registered"),
                "expires_at_ms": 2_000_000_000_000, "token_role": "widget", "platform": scenario.hasSuffix("Mac") ? "macos" : "ios",
                "last_error": NSNull(), "cache_policy": "private,no-store"]
            return (200, try JSONSerialization.data(withJSONObject: ["contract_version": 1, "success": true,
                "registration": receipt]))
        }
        if scenario == "widgetRegisterDenied" || (scenario == "widgetSuccessorAccepted" && count == 1) {
            return (403, Data())
        }
        if scenario == "widgetRegisterOwnerLost" { lock.withLock { live = false }; throw URLError(.networkConnectionLost) }
        if scenario == "widgetRegisterUnavailable" { return (503, Data()) }
        if scenario.hasPrefix("widgetOnlineStatus") || ["widgetReadRecovery", "widgetRegistrationRecovery", "widgetReadDenied", "widgetReadOwnerLost", "widgetSuccessorAccepted"].contains(scenario) {
            if scenario == "widgetRegistrationRecovery", count == 1 { throw URLError(.networkConnectionLost) }
            if request.url?.lastPathComponent != "register-online" {
                if scenario == "widgetReadOwnerLost" {
                    lock.withLock { live = false }
                    throw URLError(.networkConnectionLost)
                }
                return (scenario == "widgetReadDenied" ? 403 : 503, Data())
            }
            let bytes = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let operation = try #require(body["operation_id"] as? String)
            let platform = try #require(body["platform"] as? String)
            let rotation = scenario == "widgetOnlineStatusCurrent" && body["expected_registration"] is [String: Any]
            let receipt: [String: Any] = ["registration_id": "surface-A", "generation": "generation-A",
                "revision": rotation ? 2 : 1, "state": "registered", "expires_at_ms": 2_000_000_000_000,
                "token_role": "widget", "platform": platform, "last_error": NSNull(), "cache_policy": "private,no-store"]
            return (200, try JSONSerialization.data(withJSONObject: ["contract_version": 1, "success": true,
                "operation_id": operation, "registration": receipt]))
        }
        if scenario.hasPrefix("widgetReleaseOffer") {
            if scenario == "widgetReleaseOfferRecovering", count == 1 { return (503, Data()) }
            if scenario == "widgetReleaseOfferConnectionLost" { throw URLError(.networkConnectionLost) }
            if scenario == "widgetReleaseOfferForbidden" { return (403, Data()) }
            if scenario == "widgetReleaseOfferLegacy" {
                return (200, Data(#"{"contract_version":1,"ready":true}"#.utf8))
            }
            if scenario == "widgetReleaseOfferInvalid" {
                return (200, Data(#"{"contract_version":1,"ready":true,"project_release_contract":2}"#.utf8))
            }
            return (200, Data(#"{"contract_version":1,"ready":true,"project_release_contract":1}"#.utf8))
        }
        if scenario == "ordinaryInstall" {
            if count == 1 { return (428, Data()) }
            if count == 2 { return (409, Data()) }
            if count == 3 { return (503, Data()) }
            return (200, Data(#"{"contract_version":1,"ready":true}"#.utf8))
        }
        if scenario == "owner", request.httpMethod == "POST" { lock.withLock { live = false } }
        if scenario == "lost", count == 2 { throw URLError(.networkConnectionLost) }
        if scenario == "auth", request.httpMethod == "POST" { return (401, Data()) }
        if scenario == "conflict", request.httpMethod == "POST" { return (409, Data()) }
        let post = request.httpMethod == "POST"
        let readback = !post && count > 1
        if (post && scenario == "terminalPOST") || (readback && scenario == "terminalReadback") {
            return (409, Data(#"{"error":"native_widget_registration_revoked"}"#.utf8))
        }
        if (post && scenario == "temporaryPOST") || (readback && scenario == "temporaryReadback") {
            return (503, Data(#"{"error":"rich_unavailable"}"#.utf8))
        }
        var payload: [String: Any] = ["contract_version": 1, "enabled": count > 1, "revision": count == 1 ? 0 : 1]
        if post { payload["operation_id"] = operation.uuidString.lowercased() }
        if readback && ["withdrawn", "conflict"].contains(scenario) { payload["enabled"] = false; payload["revision"] = 2 }
        if readback && scenario == "mismatch" { payload["enabled"] = false }
        if request.url?.lastPathComponent == "live-activity" {
            if scenario == "activityUnavailable" { return (503, Data()) }
            if scenario == "activityV1" { return (200, try JSONSerialization.data(withJSONObject: payload)) }
            let epoch = String(repeating: "a", count: 64)
            let changed = String(repeating: "b", count: 64)
            payload["contract_version"] = 2
            payload["consent_epoch"] = readback && scenario == "changedEpoch" ? changed : epoch
            if count > 1 { payload["operation_id"] = operation.uuidString.lowercased() }
            if scenario == "widgetOnly" || (scenario == "changedTransport" && readback) {
                payload["activity_transport_epoch"] = epoch
            }
            if scenario == "changedOperation", readback { payload["operation_id"] = UUID().uuidString.lowercased() }
            if scenario == "activityInvalidEpoch" { payload["consent_epoch"] = epoch.uppercased() }
            if scenario == "activityInvalidTransport" { payload["activity_transport_epoch"] = changed }
            if scenario == "activityNullTransport" { payload["activity_transport_epoch"] = NSNull() }
            if scenario == "activityZeroOperation" { payload["operation_id"] = operation.uuidString.lowercased() }
            if scenario == "activityExtra" { payload["extra"] = true }
            if scenario == "activityNoOperation" { payload["revision"] = 1 }
            if scenario == "activityBadOperation" {
                payload["revision"] = 1
                payload["operation_id"] = "12345678-1234-7234-8234-123456789abc"
            }
        }
        return (200, try JSONSerialization.data(withJSONObject: payload))
    }
    func client(clientType: DJConnectClientType = .ios) -> DJConnectClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [OrdinaryWidgetConsentWire.self]
        return DJConnectClient(baseURL: URL(string: "https://"+host)!,
            identity: .init(deviceID: "djconnect-\(clientType.rawValue)-ABCDEF123456", deviceName: "Synthetic fixture",
                clientType: clientType, firmware: "4.1.0", platform: clientType == .macos ? .macos : .ios),
            tokenStore: DJConnectInMemoryTokenStore(token: "synthetic-ordinary-device-token"), session: URLSession(configuration: configuration))
    }
}
@Test(.isolatedClientResources, arguments: ["committed", "widgetOnly", "withdrawn", "conflict", "auth", "owner",
                                            "changedEpoch", "changedOperation", "changedTransport", "temporaryPOST", "lost"])
@MainActor func liveActivityConsentUsesOrdinaryPairingAndRequiresCurrentReadback(_ scenario: String) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client()
    let current: @MainActor @Sendable () -> Bool = { fixture.current }
    let initial = try await client.readLiveActivityPushConsent(isCurrent: current)
    #expect(!initial.enabled && initial.revision == 0)
    #expect(initial.epoch == String(repeating: "a", count: 64) && initial.operationID == nil)
    #expect(initial.activityTransportEpoch == (scenario == "widgetOnly" ? initial.epoch : nil))
    let consent = try? await client.confirmLiveActivityPushConsent(enabled: true, operationID: fixture.operation,
        expectedRevision: initial.revision, expectedEpoch: initial.epoch,
        expectedTransport: initial.activityTransportEpoch, isCurrent: current)
    #expect((consent?.enabled == true) == ["committed", "widgetOnly"].contains(scenario))
    if let consent {
        #expect(consent.authorizes(epoch: initial.epoch, revision: 1, operation: fixture.operation,
                                   transport: initial.activityTransportEpoch))
        #expect(!consent.authorizes(epoch: initial.epoch, revision: 1, operation: UUID(),
                                    transport: initial.activityTransportEpoch))
        #expect(!consent.authorizes(epoch: String(repeating: "b", count: 64), revision: 1,
                                    operation: fixture.operation, transport: initial.activityTransportEpoch))
        #expect(!consent.authorizes(epoch: initial.epoch, revision: 1, operation: fixture.operation,
                                    transport: initial.activityTransportEpoch == nil ? initial.epoch : nil))
    }
    if scenario == "lost" {
        let recovered = try await client.readLiveActivityPushConsent(isCurrent: current)
        #expect(recovered.operationID == fixture.operation && recovered.epoch == initial.epoch)
    }
    let calls = fixture.requests
    #expect(calls.allSatisfy { $0.value(forHTTPHeaderField: "X-DJConnect-Live-Activity-Consent-Contract") == "2" })
    #expect(calls.allSatisfy { $0.value(forHTTPHeaderField: "X-DJConnect-Widget-Consent-Contract") == nil })
    #expect(calls.filter { $0.httpMethod == "POST" }.count == 1)
    #expect(calls.allSatisfy { $0.url?.path == "/api/djconnect/v1/push/native/consent/live-activity" })
    #expect(calls.allSatisfy { $0.value(forHTTPHeaderField: "X-DJConnect-Device-ID") == "djconnect-ios-ABCDEF123456" })
    #expect(calls.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-ordinary-device-token" })
    let requestBody = try #require(calls.dropFirst().first?.httpBody)
    let request = try #require(JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
    #expect(request["operation_id"] as? String == fixture.operation.uuidString.lowercased())
    #expect(request["expected_revision"] as? Int == 0)
    #expect(request["contract_version"] as? Int == 2 && request["expected_epoch"] as? String == initial.epoch)
    #expect(request.count == 5)
}

@Test(.isolatedClientResources, arguments: ["activityUnavailable", "activityV1", "activityInvalidEpoch",
    "activityInvalidTransport", "activityNullTransport", "activityZeroOperation", "activityNoOperation",
    "activityBadOperation", "activityExtra"])
@MainActor func liveActivityConsentRejectsUnknownGenerationWithoutDowngrade(_ scenario: String) async {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let result = try? await fixture.client().readLiveActivityPushConsent(isCurrent: { fixture.current })
    #expect(result == nil)
    #expect(fixture.requests.map(\.httpMethod) == ["GET"])
    #expect(fixture.requests.first?.value(forHTTPHeaderField: "X-DJConnect-Live-Activity-Consent-Contract") == "2")
}

@Test(.isolatedClientResources, arguments: [
    "readinessPhone", "readinessTablet", "readinessFalse", "readinessWrongSession", "readinessWrongPlatform",
    "readinessWrongEnvironment", "readinessWrongContract", "readinessExtra", "readinessWrongType",
    "readinessDuplicate", "readinessUnavailable", "readinessMissingRoute", "readinessLostOwner",
])
@MainActor func pairedLiveActivityReadinessAcceptsOnlyTheExactActiveScope(_ scenario: String) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let platform = scenario == "readinessTablet" ? "ipados" : "ios"
    let environment = scenario == "readinessTablet" ? "production" : "sandbox"
    let observed = try? await fixture.client().readPairedLiveActivityReadiness(
        sessionID: "fixture-session", platform: platform, environment: environment, isCurrent: { fixture.current })
    #expect((observed?.isFresh == true) == ["readinessPhone", "readinessTablet"].contains(scenario))
    let request = try #require(fixture.requests.first)
    #expect(fixture.requests.count == 1)
    #expect(request.httpMethod == "GET" && request.httpBody == nil)
    #expect(request.url?.path == "/api/djconnect/v1/push/native/readiness/live-activity-host")
    #expect(request.value(forHTTPHeaderField: "X-DJConnect-Device-ID") == "djconnect-ios-ABCDEF123456")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-ordinary-device-token")
    let query = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems })
    #expect(query == [.init(name: "session_id", value: "fixture-session"), .init(name: "platform", value: platform),
        .init(name: "apns_environment", value: environment)])
}

@Test(.isolatedClientResources)
@MainActor func macWidgetConsentUsesThePairedMacIdentity() async throws {
    let fixture = OrdinaryWidgetConsentFixture("committed")
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }

    let result = try await fixture.client(clientType: .macos).readWidgetPushConsent(isCurrent: { true })
    let request = try #require(fixture.requests.first)
    #expect(!result.enabled && result.revision == 0)
    #expect(request.value(forHTTPHeaderField: "X-DJConnect-Client-Type") == "macos")
    #expect(request.value(forHTTPHeaderField: "X-DJConnect-Device-ID") == "djconnect-macos-ABCDEF123456")
}

@Test(.isolatedClientResources)
@MainActor func macWidgetBootstrapsTheOrdinaryInstallationWithoutNotificationRegistration() async throws {
    let fixture = OrdinaryWidgetConsentFixture("ordinaryInstall")
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let proof = "djcboot_" + String(repeating: "A", count: 43)

    try await fixture.client(clientType: .macos).prepareWidgetFirstKey(
        installationProof: { proof }, isCurrent: { true })

    let requests = fixture.requests
    #expect(requests.count == 4)
    #expect(requests.allSatisfy {
        $0.url?.path == "/api/djconnect/v1/push/native/pair-witness/bootstrap"
            && $0.value(forHTTPHeaderField: "X-DJConnect-Client-Type") == "macos"
    })
    let proofs = try requests.map { request in
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return body["bootstrap_proof"] as? String
    }
    #expect(proofs == [nil, proof, nil, nil])
}
@Test(.isolatedClientResources, arguments: ["epochOrdinary", "epochRenewal", "epochChangedReadback", "epochConflict"])
@MainActor func widgetEpochWriteRequiresOriginalEpochAndIndependentReadback(_ scenario: String) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client(), renewing = scenario == "epochRenewal"
    let current: @MainActor @Sendable () -> Bool = { fixture.current }
    let old = String(repeating: "a", count: 64), new = String(repeating: "b", count: 64)
    do {
        let initial = try await client.readWidgetPushConsent(negotiatingEpoch: true, isCurrent: current)
        #expect(!renewing && initial.epoch == old && initial.revision == 0)
    } catch let terminal as DJConnectClient.WidgetPushRegistrationRevoked {
        #expect(renewing && terminal.epoch == old)
    }
    do {
        let result = try await client.confirmWidgetPushConsentEpoch(enabled: true,
            operationID: fixture.operation, expectedRevision: 0, expectedEpoch: old,
            renewingRetiredEpoch: renewing, isCurrent: current)
        #expect(["epochOrdinary", "epochRenewal"].contains(scenario))
        #expect(result.epoch == (renewing ? new : old) && result.enabled && result.revision == 1)
    } catch is DJConnectClient.WidgetPushConsentEpochChanged {
        #expect(["epochChangedReadback", "epochConflict"].contains(scenario))
    }
    let requests = fixture.requests
    #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "X-DJConnect-Widget-Consent-Contract") == "2" })
    #expect(requests.map(\.httpMethod) == (scenario == "epochConflict" ? ["GET", "POST"] : ["GET", "POST", "GET"]))
    let post = try #require(requests.first { $0.httpMethod == "POST" }?.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: post) as? [String: Any])
    #expect(body["contract_version"] as? Int == 2 && body["expected_epoch"] as? String == old)
    #expect(body["expected_revision"] as? Int == 0 && body["operation_id"] as? String == fixture.operation.uuidString.lowercased())
}

@Test(.isolatedClientResources, arguments: ["epochV1", "epochBareRetired", "epochRetiredUnknownField"])
@MainActor func widgetEpochDiscoveryRecognizesOnlyKnownReadEnvelopes(_ scenario: String) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    do {
        let result = try await fixture.client().readWidgetPushConsent(negotiatingEpoch: true, isCurrent: { true })
        #expect(scenario == "epochV1" && result.epoch == nil)
    } catch let terminal as DJConnectClient.WidgetPushRegistrationRevoked {
        #expect(scenario == "epochBareRetired" && terminal.epoch == nil)
    } catch {
        #expect(scenario == "epochRetiredUnknownField")
    }
    #expect(fixture.requests.map(\.httpMethod) == ["GET"])
}

@Test(.isolatedClientResources, arguments: ["terminalPOST", "terminalReadback", "temporaryPOST", "temporaryReadback"])
@MainActor func onlyExactTerminalWidgetConsentResponseCarriesRevocationAcrossBothPhases(_ scenario: String) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client()
    let current: @MainActor @Sendable () -> Bool = { fixture.current }
    let initial = try await client.readWidgetPushConsent(isCurrent: current)
    var authoritativeRevocation = false
    do {
        _ = try await client.confirmWidgetPushConsent(enabled: true, operationID: fixture.operation,
            expectedRevision: initial.revision, isCurrent: current)
        Issue.record("Expected the fixture response to refuse consent")
    } catch is DJConnectClient.WidgetPushRegistrationRevoked {
        authoritativeRevocation = true
    } catch {
        // Temporary backend failures retain the current local choice.
    }
    #expect(authoritativeRevocation == scenario.hasPrefix("terminal"))
    #expect(fixture.requests.map(\.httpMethod) == (scenario.hasSuffix("POST") ? ["GET", "POST"] : ["GET", "POST", "GET"]))
}

@Test(.isolatedClientResources, arguments: ["committed", "withdrawn", "mismatch", "conflict", "auth", "owner", "lost"])
@MainActor func ordinaryWidgetConsentRequiresIndependentCurrentReadback(_ scenario: String) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture); defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client()
    let current: @MainActor @Sendable () -> Bool = { fixture.current }
    let initial = try await client.readWidgetPushConsent(isCurrent: current)
    #expect(!initial.enabled && initial.revision == 0)
    var confirmed = false
    do {
        let ack = try await client.confirmWidgetPushConsent(enabled: true, operationID: fixture.operation,
            expectedRevision: initial.revision, isCurrent: current)
        confirmed = ack.enabled && ack.revision == 1
    } catch { }
    #expect(confirmed == (scenario == "committed"))
    if scenario == "lost" {
        // A lost write reply cannot mint a new operation or effect. Explicit
        // recovery resubmits the original idempotent intent and verifies GET.
        let recovered = try await client.confirmWidgetPushConsent(enabled: true, operationID: fixture.operation,
            expectedRevision: initial.revision, isCurrent: current)
        #expect(recovered.enabled && recovered.revision == 1)
    }
    let calls = fixture.requests
    #expect(calls.allSatisfy { $0.url?.path == "/api/djconnect/v1/push/native/consent/widgetkit" })
    #expect(calls.first?.httpMethod == "GET")
    for call in calls where call.httpMethod == "POST" {
        let data: Data
        if let body = call.httpBody { data = body }
        else if let stream = call.httpBodyStream {
            stream.open(); defer { stream.close() }; var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
            while true { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; bytes.append(buffer, count: count) }
            data = bytes
        } else { throw DJConnectError.invalidResponse }
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["operation_id"] as? String == fixture.operation.uuidString.lowercased())
        #expect(body["expected_revision"] as? Int == 0)
    }
    if scenario == "committed" { #expect(calls.map(\.httpMethod) == ["GET", "POST", "GET"]) }
}

@Test(.isolatedClientResources, arguments: ["production", "ha-dev", "hash", "extra", "expired"])
func ordinaryWidgetChallengeBindsExactProductionAudienceAndTranscript(_ mutation: String) throws {
    // Deliberately synthetic API challenge. A decoder pass is DATA, never an
    // Apple attestation, enrolled key, signed app tuple or native permission.
    let now: Int64 = 1_800_000_000_000
    let operation = "12345678-1234-4234-8234-123456789abc"
    let audience = mutation == "ha-dev" ? "djc-native-push-ha-dev/1" : "djc-native-push/1"
    let nonce = String(repeating: "A", count: 43)
    let expiry = now + (mutation == "expired" ? -1 : 60_000)
    let identifiers = ["api-installation", "credential", "challenge", "pair-generation"]
    let digests = (1...4).map { String(repeating: String($0), count: 64) }
    let transcript: [Any] = ["djc-native-pair-witness/1", audience, "POST", "/v1/push/native/key/register",
        "widget-first-key", operation, identifiers[0], identifiers[1], identifiers[2], nonce, expiry, 0, identifiers[3]] + digests
    let hash = Data(SHA256.hash(data: try JSONSerialization.data(withJSONObject: transcript, options: [.withoutEscapingSlashes])))
    var object: [String: Any] = ["contract_version": 1, "api_audience": audience, "operation_id": operation,
        "challenge_nonce": nonce, "expires_at_ms": expiry, "expected_key_revision": 0,
        "client_data_hash_b64": mutation == "hash" ? Data(repeating: 0, count: 32).base64EncodedString() : hash.base64EncodedString(),
        "api_installation_id": identifiers[0], "install_credential_id": identifiers[1], "challenge_id": identifiers[2], "pairing_generation": identifiers[3],
        "pair_binding": digests[0], "owner_binding": digests[1], "device_binding": digests[2], "core_key_thumbprint": digests[3]]
    if mutation == "extra" { object["approved"] = true }
    var accepted = false
    do {
        let challenge = try DJConnectClient.WidgetFirstKeyChallenge.parse(JSONSerialization.data(withJSONObject: object),
            nowMS: now, requestedUptime: 100, uptime: 101, pairingBinding: Data(repeating: 1, count: 32))
        #expect(challenge.clientDataHash == hash && challenge.isCurrent(nowMS: now + 1, uptime: 102))
        accepted = true
    } catch { }
    #expect(accepted == (mutation == "production"))
}

extension SurfacePushHTTPTests {
    @Test(.isolatedClientResources, arguments: ["prepared", "mac-prepared", "operation", "session", "extra", "version", "state", "duplicate", "bad-uuid", "cancelled"])
    func widgetPurposePreparationACKIsClosedMetadataAndNeverStartsContext(_ scenario: String) async throws {
        let operation = scenario == "bad-uuid" ? "12345678-1234-4234-8234-123456789abc" : "12345678-1234-7234-8234-123456789abc"
        var reply: [String: Any] = ["contract_version": 1, "state": "prepared", "operation_id": operation, "session_id": "model-original-session"]
        if scenario == "operation" { reply["operation_id"] = "12345678-1234-7234-8234-123456789abd" }
        if scenario == "session" { reply["session_id"] = "different-session" }
        if scenario == "extra" { reply["native_clock_permission"] = true }
        if scenario == "version" { reply["contract_version"] = 3 }
        if scenario == "state" { reply["state"] = "registered" }
        var bytes = try JSONSerialization.data(withJSONObject: reply)
        if scenario == "duplicate" { bytes = Data(("{\"state\":\"prepared\"," + String(decoding: bytes.dropFirst(), as: UTF8.self)).utf8) }
        SurfacePushHTTPWire.setup(bytes)
        let clientType: DJConnectClientType = scenario == "mac-prepared" ? .macos : .ios
        var accepted = false
        do {
            try await client(clientType: clientType).prepareNativeWidgetSurface(sessionID: "model-original-session", operationID: operation,
                isCurrent: { scenario != "cancelled" })
            accepted = true
        } catch { }
        #expect(accepted == (scenario == "prepared" || scenario == "mac-prepared"))
        let calls = SurfacePushHTTPWire.captured
        #expect(calls.count == (["bad-uuid", "cancelled"].contains(scenario) ? 0 : 1))
        #expect(calls.allSatisfy { $0.url?.path == "/api/djconnect/v1/push/surface/widget/prepare" && $0.httpMethod == "POST" })
        if let call = calls.first {
            let requestBytes = try #require(call.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: requestBytes) as? [String: Any])
            #expect(Set(body.keys) == ["contract_version", "operation_id", "device_id", "client_type", "session_id"])
            #expect(body["contract_version"] as? Int == 1 && body["operation_id"] as? String == operation)
            #expect(body["client_type"] as? String == clientType.rawValue)
            #expect(body["device_id"] as? String == "djconnect-\(clientType.rawValue)-ABCDEF123456")
            #expect(call.value(forHTTPHeaderField: "Authorization") == "Bearer paired-fixture-token")
            #expect(call.value(forHTTPHeaderField: "X-Ambient-Identity") == nil)
        }
        // No response path here constructs a context clock, role owner,
        // registration, native SDK candidate or background-read credential.
    }
}

@Test(.isolatedClientResources, arguments: [("widgetReleaseOfferCurrent", true), ("widgetReleaseOfferLegacy", false)])
@MainActor func widgetReleaseLocatorUsesOnlyAnAdvertisedContract(_ scenario: String, _ expected: Bool) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let projectSupported = try await fixture.client().prepareWidgetFirstKey(
        negotiatingProjectRelease: true, isCurrent: { true })
    #expect(projectSupported == expected)
    #expect(fixture.requests.first?.value(forHTTPHeaderField: "X-DJConnect-Widget-Release-Contract") == "1")
}

@Test(.isolatedClientResources, arguments: ["Current", "Withdrawn", "Revoked", "Mismatch", "403", "401", "404", "503"])
@MainActor func suspendedOnlineWidgetChecksExactPairedStatusOnly(_ scenario: String) async {
    let fixture = OrdinaryWidgetConsentFixture("widgetOnlineStatus" + scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client(clientType: .ios)
    let result = await DJConnectSurfacePushTaskOwner.checkOnlineStatus(client, session: "fixture-session",
        coordinate: .init(registration_id: "surface-A", generation: "generation-A", revision: 1),
        platform: "ios", expiry: 2_000_000_000_000, current: { fixture.current })
    switch scenario {
    case "Current": #expect(result == .current)
    case "Withdrawn", "Revoked", "403": #expect(result == .rejected)
    default: #expect(result == .unconfirmed)
    }
    #expect(fixture.requests.compactMap { $0.url?.lastPathComponent } == ["status"])
}

@Test(.isolatedClientResources, arguments: ["Current", "Revoked", "RevokedMac", "RevokedMismatch", "503", "WatchGrant"], [false, true])
@MainActor func widgetOriginalMustBeCheckedBeforeReuseOrRotation(_ mode: String, _ rotate: Bool) async throws {
    let watch = mode == "WatchGrant"
    let revoked = mode == "Revoked" || mode == "RevokedMac"
    let fixture = OrdinaryWidgetConsentFixture(watch ? "widgetReadRecovery" : "widgetOnlineStatus" + mode)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client(clientType: watch ? .watchos : (mode == "RevokedMac" ? .macos : .ios))
    let owner = DJConnectSurfacePushTaskOwner(role: .widget)
    let platform = client.identity.clientType.rawValue
    let scope = try #require(DJConnectSurfacePushTaskOwner.Scope(installation: "install", binding: "binding",
        sessionID: "fixture-session", origin: client.baseURL, deviceID: client.identity.deviceID,
        clientType: platform, consentGeneration: UUID()))
    let bundle = watch ? "dev.djconnect.ios.watch" : (mode == "RevokedMac" ? "dev.djconnect.mac" : "dev.djconnect.ios")
    let target = ["instance_id": "widget-A", "app_bundle_id": bundle,
        "extension_bundle_id": bundle + (watch ? ".complications" : ".track-insight-widget"),
        "widget_kind": watch ? "DJConnectComplication" : "DJConnectSessionWidget"]
    func token(_ byte: UInt8) throws -> DJConnectSurfacePushTaskOwner.Candidate {
        try #require(DJConnectSurfacePushTaskOwner.Candidate(role: .widget, token: Data(repeating: byte, count: 32),
            platform: platform, osVersion: "27.0", environment: "sandbox", target: target))
    }
    typealias Evidence = DJConnectClient.WidgetFirstKeyEvidence
    let first = Evidence(operationID: "key", expiresAtMS: 2_000_000_000_000, projectPublicationID: "first")
    let next = Evidence(operationID: "key", expiresAtMS: 2_000_000_000_000,
        projectPublicationID: "second", replacedPublicationID: "first")
    var notifications = 0
    func submit(_ evidence: Evidence, _ generation: UUID) async throws {
        owner.registerOnline(using: client, observationGeneration: generation, lockedDisplay: watch,
            evidence: evidence, onRejection: { notifications += 1 }, authorityIsCurrent: { fixture.current })
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while owner.hasOwnedTask && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!owner.hasOwnedTask)
    }
    owner.bind(scope)
    owner.observe(try token(1))
    try await submit(first, owner.observationGeneration)
    try #require(owner.phase == .registeredWithoutReadCustody)
    let old = try #require(owner.coordinate)
    if watch {
        owner.withdrawWatchWidgetGrant(first)
        owner.bind(scope)
        #expect(owner.coordinate == nil && !owner.hasCurrentOnlineReadCustody)
    } else {
        owner.observe(nil)
        #expect(owner.phase == .withdrawn && owner.coordinate == old)
    }
    let fresh = try token(rotate ? 2 : 1)
    owner.observe(fresh)
    try await submit(first, owner.observationGeneration)
    let writes = { fixture.requests.filter { $0.url?.lastPathComponent == "register-online" } }
    #expect(fixture.requests.filter { $0.url?.lastPathComponent == "status" }.count == (watch ? 0 : 1))
    #expect(notifications == (revoked ? 1 : 0))
    if mode == "Current" {
        #expect(writes().count == (rotate ? 2 : 1))
        #expect(owner.coordinate?.revision == (rotate ? 2 : 1))
        #expect(owner.phase == .registeredWithoutReadCustody)
        // A simulated 503 permits one bounded retry of the identical read per round.
        let reads = fixture.requests.filter { $0.url?.lastPathComponent == "authorize-online-read" }
        try #require(reads.count == 4)
        #expect(reads[0].httpBody == reads[1].httpBody)
        #expect(reads[2].httpBody == reads[3].httpBody)
        return
    }
    #expect(writes().count == 1)
    if !watch && !revoked {
        #expect(owner.rejectedOnlinePublicationID == nil && !owner.acceptReplacementPreparation(next))
        return
    }
    #expect(owner.rejectedOnlinePublicationID == "first")
    #expect(!owner.acceptReplacementPreparation(first))
    let stale = owner.observationGeneration
    try #require(owner.acceptReplacementPreparation(next))
    owner.observe(fresh)
    try await submit(next, stale)
    #expect(writes().count == 1)
    try await submit(next, owner.observationGeneration)
    try #require(writes().count == 2)
    let data = try #require(writes().last?.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(body["expected_registration"] is NSNull)
    #expect(owner.phase == .registeredWithoutReadCustody)
}

@Test(.isolatedClientResources, arguments: [DJConnectClientType.ios, .macos], ["widgetRegisterDenied", "widgetSuccessorAccepted", "widgetRegisterUnavailable"])
@MainActor func rejectedWidgetSubmitRequiresVerifiedSuccessorAndFreshInventory(
    _ type: DJConnectClientType, _ scenario: String
) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client(clientType: type)
    let owner = DJConnectSurfacePushTaskOwner(role: .widget)
    let scope = try #require(DJConnectSurfacePushTaskOwner.Scope(installation: "installation", binding: "binding",
        sessionID: "fixture-session", origin: client.baseURL, deviceID: client.identity.deviceID,
        clientType: type.rawValue, consentGeneration: UUID()))
    let bundle = type == .macos ? "dev.djconnect.mac" : "dev.djconnect.ios"
    let candidate = try #require(DJConnectSurfacePushTaskOwner.Candidate(role: .widget, token: Data(repeating: 1, count: 32),
        platform: type.rawValue, osVersion: "27.0", environment: "sandbox",
        target: ["instance_id": "widget-A", "app_bundle_id": bundle, "extension_bundle_id": bundle + ".track-insight-widget",
                 "widget_kind": "DJConnectSessionWidget"]))
    typealias Evidence = DJConnectClient.WidgetFirstKeyEvidence
    let original = Evidence(operationID: "key", expiresAtMS: 2_000_000_000_000, projectPublicationID: "first")
    let successor = Evidence(operationID: "key", expiresAtMS: 2_000_000_000_000,
        projectPublicationID: "second", replacedPublicationID: "first")
    var recoveries = 0
    func submit(_ evidence: Evidence, _ generation: UUID) async throws {
        owner.registerOnline(using: client, observationGeneration: generation, lockedDisplay: false,
            evidence: evidence, onRejection: { recoveries += 1 }, authorityIsCurrent: { fixture.current })
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while owner.hasOwnedTask && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!owner.hasOwnedTask)
    }
    owner.bind(scope)
    owner.observe(candidate)
    try await submit(original, owner.observationGeneration)
    let uncertain = try #require(owner.uncertainOperationID)
    #expect(owner.phase == .uncertain)
    owner.bind(nil)
    #expect(!owner.acceptReplacementPreparation(successor))
    owner.bind(scope)
    if scenario == "widgetRegisterUnavailable" {
        owner.observe(candidate)
        try await submit(original, owner.observationGeneration)
        #expect(!owner.acceptReplacementPreparation(successor))
        #expect(recoveries == 0 && fixture.requests.count == 2 && owner.uncertainOperationID == uncertain)
        #expect(fixture.requests.first?.httpBody == fixture.requests.last?.httpBody)
        return
    }
    #expect(recoveries == 1)
    for _ in 0..<2 {
        owner.suspendOnlineWidget(ifMatching: scope)
        owner.observe(candidate)
        try await submit(original, owner.observationGeneration)
        #expect(owner.uncertainOperationID == uncertain && fixture.requests.count == 1)
    }
    #expect(!owner.acceptReplacementPreparation(original))
    #expect(!owner.acceptReplacementPreparation(.init(operationID: "key", expiresAtMS: 1,
        projectPublicationID: "second", replacedPublicationID: "first")))
    #expect(!owner.acceptReplacementPreparation(.init(operationID: "key", expiresAtMS: 2_000_000_000_000,
        projectPublicationID: "second", replacedPublicationID: "other")))
    let stale = owner.observationGeneration
    #expect(owner.acceptReplacementPreparation(successor))
    #expect(!owner.acceptReplacementPreparation(successor))
    try await submit(successor, owner.observationGeneration)
    owner.observe(candidate)
    try await submit(successor, stale)
    try await submit(original, owner.observationGeneration)
    #expect(fixture.requests.count == 1)
    try await submit(successor, owner.observationGeneration)
    let submits = fixture.requests.filter { $0.url?.lastPathComponent == "register-online" }
    try #require(submits.count == 2)
    #expect(submits[0].httpBody != submits[1].httpBody)
    #expect(recoveries == 1)
    if scenario == "widgetSuccessorAccepted" {
        // The authorized registration is acknowledged. The fixture withholds
        // read custody to isolate registration from actual Keychain writes.
        #expect(owner.phase == .registeredWithoutReadCustody && owner.uncertainOperationID == nil)
        #expect(fixture.requests.last?.url?.lastPathComponent == "authorize-online-read")
    } else {
        #expect(owner.phase == .uncertain && owner.uncertainOperationID != uncertain)
        #expect(fixture.requests.count == 2)
    }
}

@Test(.isolatedClientResources, arguments: [("widgetRegisterDenied", 1), ("widgetRegisterOwnerLost", 1),
                                             ("widgetRegisterUnavailable", 2)])
@MainActor func widgetRegistrationRecoveryRespectsOwnerAndDenial(_ scenario: String, _ calls: Int) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client(clientType: .macos)
    let request = try #require(DJConnectSurfacePushRequest(
        identity: client.identity, sessionID: "fixture-session",
        operationID: "019a5c90-8420-7a13-8b10-d97f4d123456", platform: "macos", osVersion: "27.0",
        target: ["instance_id": "widget-A", "app_bundle_id": "dev.djconnect.mac",
                 "extension_bundle_id": "dev.djconnect.mac.track-insight-widget", "widget_kind": "DJConnectSessionWidget"],
        token: Data(repeating: 1, count: 32), environment: "production",
        consent: ["background_read": true, "os_snapshot_cache": true, "locked_display": false,
                  "external_push_content": false, "allow_remote_start": false], expected: nil))
    await #expect(throws: (any Error).self) {
        try await client.registerPreparedWidgetOnline(request, isCurrent: { fixture.current })
    }
    #expect(fixture.requests.count == calls)
    #expect(fixture.requests.allSatisfy { $0.httpBody == request.bytes })
}

@Test(.isolatedClientResources, arguments: [DJConnectClientType.ios, .macos], ["widgetReadRecovery", "widgetRegistrationRecovery"])
@MainActor func widgetReadRecoveryUsesTheAcknowledgedRegistration(_ clientType: DJConnectClientType, _ scenario: String) async throws {
    for suspended in [false, true] {
        try await checkWidgetReadRecovery(clientType, scenario, suspended: suspended)
    }
}

@MainActor private func checkWidgetReadRecovery(_ clientType: DJConnectClientType, _ scenario: String, suspended: Bool) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario)
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client(clientType: clientType)
    let bundle = clientType == .macos ? "dev.djconnect.mac" : "dev.djconnect.ios"
    let owner = DJConnectSurfacePushTaskOwner(role: .widget)
    let scope = DJConnectSurfacePushTaskOwner.Scope(installation: "fixture-install",
        binding: "fixture-binding", sessionID: "fixture-session", origin: client.baseURL,
        deviceID: client.identity.deviceID, clientType: clientType.rawValue, consentGeneration: UUID())
    owner.bind(scope)
    let candidate = DJConnectSurfacePushTaskOwner.Candidate(role: .widget,
        token: Data(repeating: 1, count: 32), platform: clientType.rawValue, osVersion: "27.0", environment: "production",
        target: ["instance_id": "widget-A", "app_bundle_id": bundle,
                 "extension_bundle_id": bundle + ".track-insight-widget",
                 "widget_kind": "DJConnectSessionWidget"])
    owner.observe(candidate)

    var reports: [DJConnectSurfacePushTaskOwner.Phase] = []
    for attempt in 0..<2 {
        if suspended && attempt == 1 {
            let previous = owner.observationGeneration
            owner.suspendOnlineWidget()
            owner.suspendOnlineWidget(ifMatching: scope)
            owner.suspendOnlineWidget(ifMatching: scope)
            #expect(owner.phase == .withdrawn && !owner.hasCurrentOnlineReadCustody)
            owner.bind(scope)
            owner.observe(candidate)
            owner.registerOnline(using: client, observationGeneration: previous,
                lockedDisplay: false, authorityIsCurrent: { true })
            #expect(!owner.hasOwnedTask && !owner.hasCurrentOnlineReadCustody)
        }
        owner.registerOnline(using: client, observationGeneration: owner.observationGeneration,
            lockedDisplay: false, reportPhase: { reports.append($0) }, authorityIsCurrent: { true })
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while owner.hasOwnedTask, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!owner.hasOwnedTask)
        #expect(owner.phase == .registeredWithoutReadCustody)
    }

    #expect(reports == [.registeredWithoutReadCustody, .registeredWithoutReadCustody])
    let writes = scenario == "widgetRegistrationRecovery" ? 2 : 1
    let reads = Array(fixture.requests.dropFirst(writes))
    #expect(fixture.requests.compactMap { $0.url?.lastPathComponent } ==
        Array(repeating: "register-online", count: writes) + Array(repeating: "authorize-online-read", count: 4))
    #expect(Set(fixture.requests.prefix(writes).compactMap(\.httpBody)).count == 1)
    for request in reads {
        let bytes = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(body["registration_id"] as? String == "surface-A")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-ordinary-device-token")
    }
    try #require(reads.count == 4)
    for index in [0, 2] {
        #expect(reads[index].httpBody == reads[index + 1].httpBody)
    }
}

@Test(.isolatedClientResources, arguments: ["expired", "suspended", "missingToken", "withdrawn", "widgetReadDenied",
                                             "widgetReadOwnerLost", "widgetRegisterDenied"])
@MainActor func widgetRegistrationExpiryRequiresNewInventoryAndNeverRevivesDenial(_ scenario: String) async throws {
    let fixture = OrdinaryWidgetConsentFixture(scenario.hasPrefix("widget") ? scenario : "widgetReadRecovery")
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let client = fixture.client(clientType: .macos)
    let owner = DJConnectSurfacePushTaskOwner(role: .widget)
    owner.bind(DJConnectSurfacePushTaskOwner.Scope(installation: "fixture-install",
        binding: "fixture-binding", sessionID: "fixture-session", origin: client.baseURL,
        deviceID: client.identity.deviceID, clientType: "macos", consentGeneration: UUID()))
    let candidate = try #require(DJConnectSurfacePushTaskOwner.Candidate(role: .widget,
        token: Data(repeating: 1, count: 32), platform: "macos", osVersion: "27.0", environment: "production",
        target: ["instance_id": "widget-A", "app_bundle_id": "dev.djconnect.mac",
                 "extension_bundle_id": "dev.djconnect.mac.track-insight-widget",
                 "widget_kind": "DJConnectSessionWidget"]))
    func submit(_ generation: UUID) async throws {
        owner.registerOnline(using: client, observationGeneration: generation,
            lockedDisplay: false, authorityIsCurrent: { fixture.current })
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while owner.hasOwnedTask, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!owner.hasOwnedTask)
    }
    owner.observe(candidate)
    let original = owner.observationGeneration
    try await submit(original)
    let priorCount = fixture.requests.count
    let expectedCalls: [String]
    switch scenario {
    case "widgetRegisterDenied": expectedCalls = ["register-online"]
    case "widgetReadDenied", "widgetReadOwnerLost": expectedCalls = ["register-online", "authorize-online-read"]
    default: expectedCalls = ["register-online", "authorize-online-read", "authorize-online-read"]
    }
    #expect(fixture.requests.compactMap { $0.url?.lastPathComponent } == expectedCalls)
    if scenario == "withdrawn" || scenario == "suspended" { owner.suspendOnlineWidget() }
    if scenario == "withdrawn" { owner.withdrawLocally() }
    if scenario == "missingToken" {
        let prior = try #require(owner.coordinate)
        owner.observe(nil)
        owner.observe(nil)
        #expect(owner.phase == .withdrawn && owner.coordinate == prior && !owner.hasCurrentOnlineReadCustody)
        #expect(owner.observationGeneration != original)
    }
    let canRenew = ["expired", "suspended", "missingToken"].contains(scenario)
    let hasRetirableReceipt = canRenew || scenario == "widgetReadOwnerLost"
    let expiry: Int64 = 2_000_000_000_000
    #expect(!owner.retireExpiredOnlineRegistration(atMS: expiry - 1))
    #expect(owner.retireExpiredOnlineRegistration(atMS: expiry) == hasRetirableReceipt)
    #expect(!owner.retireExpiredOnlineRegistration(atMS: expiry + 1))
    owner.observe(candidate)
    try await submit(original)
    #expect(fixture.requests.count == priorCount)
    try await submit(owner.observationGeneration)
    if !canRenew {
        #expect(fixture.requests.count == priorCount)
        return
    }
    let writes = fixture.requests.filter { $0.url?.lastPathComponent == "register-online" }
    try #require(writes.count == 2)
    let operations = try writes.map { request in
        let bytes = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(body["expected_registration"] is NSNull)
        return try #require(body["operation_id"] as? String)
    }
    #expect(operations[0] != operations[1])
}

@Test(.isolatedClientResources)
@MainActor func widgetBootstrapRetriesOnlyTheProofFreeCheckEvenWithFullArtworkBudget() async throws {
    let fixture = OrdinaryWidgetConsentFixture("widgetReleaseOfferRecovering")
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let artwork = DJConnectTransportResources.current.artwork
    try await artwork.acquire()
    try await artwork.acquire()
    let ready = try await fixture.client().prepareWidgetFirstKey(
        installationProof: { throw DJConnectError.invalidResponse }, negotiatingProjectRelease: true,
        isCurrent: { true })
    await artwork.release()
    await artwork.release()
    #expect(ready)
    #expect(fixture.requests.count == 2)
    for request in fixture.requests {
        #expect(request.url?.path == "/api/djconnect/v1/push/native/pair-witness/bootstrap")
        let bytes = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(body["bootstrap_proof"] == nil)
    }
}

@Test(.isolatedClientResources)
@MainActor func widgetBootstrapReportsLocalBudgetPressureWithoutSendingARequest() async throws {
    let fixture = OrdinaryWidgetConsentFixture("widgetReleaseOfferRecovering")
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    let budget = DJConnectTransportResources.current.widgetEnrollment
    try await budget.acquire()
    try await budget.acquire()

    await #expect(throws: URLError(.resourceUnavailable)) {
        try await fixture.client(clientType: .macos).prepareWidgetFirstKey(
            installationProof: { throw DJConnectError.invalidResponse }, isCurrent: { true })
    }
    #expect(fixture.requests.isEmpty)
    await budget.release()
    await budget.release()
}

@Test(.isolatedClientResources)
@MainActor func widgetBootstrapDoesNotRetryForbiddenRequests() async {
    let fixture = OrdinaryWidgetConsentFixture("widgetReleaseOfferForbidden")
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    await #expect(throws: DJConnectError.profile(code: .profileAccessDenied, statusCode: 403, message: nil)) {
        try await fixture.client().prepareWidgetFirstKey(
            installationProof: { throw DJConnectError.invalidResponse }, isCurrent: { true })
    }
    #expect(fixture.requests.count == 1)
}

@Test(.isolatedClientResources)
@MainActor func widgetBootstrapPreservesAnInterruptedConnection() async {
    let fixture = OrdinaryWidgetConsentFixture("widgetReleaseOfferConnectionLost")
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    await #expect(throws: URLError(.networkConnectionLost)) {
        try await fixture.client().prepareWidgetFirstKey(negotiatingProjectRelease: true, isCurrent: { true })
    }
    #expect(fixture.requests.count == 1)
}

@Test(.isolatedClientResources)
@MainActor func widgetReleaseRejectsAnUnknownContract() async {
    let fixture = OrdinaryWidgetConsentFixture("widgetReleaseOfferInvalid")
    OrdinaryWidgetConsentWire.install(fixture)
    defer { OrdinaryWidgetConsentWire.remove(fixture) }
    await #expect(throws: DJConnectError.invalidResponse) {
        try await fixture.client().prepareWidgetFirstKey(negotiatingProjectRelease: true, isCurrent: { true })
    }
}

@Test func widgetReleaseLocatorPreservesTheExactSignedBuildAndPlatform() {
    let locator = DJConnectWidgetProjectReleaseLocator(build: "812345", client: .ios,
        mobilePlatform: "ipados", environment: .sandbox, negotiated: true)
    #expect(locator?.fields == ["project_release_build": "812345", "project_release_platform": "ipados",
                               "apns_environment": "sandbox"])
    #expect(DJConnectWidgetProjectReleaseLocator(build: "0812345", client: .ios, mobilePlatform: "ipados",
        environment: .sandbox, negotiated: true) == nil)
    #expect(DJConnectWidgetProjectReleaseLocator(build: "812345", client: .ios, mobilePlatform: "watchos",
        environment: .sandbox, negotiated: true) == nil)
    #expect(DJConnectWidgetProjectReleaseLocator(build: "812345", client: .ios, mobilePlatform: "ipados",
        environment: .sandbox, negotiated: false) == nil)
    #expect(DJConnectWidgetProjectReleaseLocator(build: "812345", client: .ios, mobilePlatform: "ipados",
        environment: .production, negotiated: true) == nil)
}

extension SurfacePushHTTPTests {
    @Test(.isolatedClientResources)
    func widgetConnectionRetryStopsAtFailureExpiryAndCancellation() async throws {
        let origin = try #require(URL(string: "https://example.test"))
        let wire = try DJConnectSurfaceBackgroundHTTP(baseURL: origin, configuration: pushHTTPConfig())
        func record(expires: Date) -> DJConnectWidgetOnlineRead.Record {
            let receipt = DJConnectSurfacePushReceipt(registration_id: "widget-registration", generation: "generation-A",
                revision: 1, state: "registered", expires_at_ms: Int64(expires.timeIntervalSince1970 * 1000),
                token_role: "widget", platform: "ipados", cache_policy: "private,no-store")
            let grant = DJConnectOnlineWidgetReadAuthorization(contract_version: 1, success: true,
                registration: receipt, credential: "djcwread_" + String(repeating: "a", count: 43),
                scope: "online_widget_read_only", cache_policy: "private,no-store")
            return .init(origin: origin, sessionID: "session-A", environment: .sandbox, authorization: grant)
        }
        let active = record(expires: Date().addingTimeInterval(3600))
        SurfacePushHTTPWire.setup(Data(), failures: [.cannotFindHost, .cannotFindHost])
        await #expect(throws: URLError.self) { try await wire.readOnlineWidget(active, isCurrent: { true }) }
        #expect(SurfacePushHTTPWire.captured.count == 2)

        SurfacePushHTTPWire.setup(Data(), failures: [.serverCertificateUntrusted])
        await #expect(throws: DJConnectError.invalidResponse) { try await wire.readOnlineWidget(active, isCurrent: { true }) }
        #expect(SurfacePushHTTPWire.captured.count == 1)

        SurfacePushHTTPWire.setup(Data(), failures: [.dnsLookupFailed])
        let expired = record(expires: Date().addingTimeInterval(-1))
        await #expect(throws: CancellationError.self) { try await wire.readOnlineWidget(expired, isCurrent: { true }) }
        #expect(SurfacePushHTTPWire.captured.isEmpty)

        let pending = Task { @MainActor in try await wire.readOnlineWidget(active, isCurrent: { true }) }
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while SurfacePushHTTPWire.captured.isEmpty && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(1))
        }
        pending.cancel()
        await #expect(throws: (any Error).self) { try await pending.value }
        #expect(SurfacePushHTTPWire.captured.count == 1)
    }

    @Test(.isolatedClientResources, arguments: ["ios", "ipados", "macos"])
    func widgetRereadIsPureBoundedAndNeverOutlivesItsRegistration(_ platform: String) async throws {
        let origin = try #require(URL(string: "https://example.test"))
        let wire = try DJConnectSurfaceBackgroundHTTP(baseURL: origin, configuration: pushHTTPConfig())
        let receipt = DJConnectSurfacePushReceipt(registration_id: "widget-registration", generation: "generation-A",
            revision: 1, state: "registered", expires_at_ms: Int64(Date().timeIntervalSince1970 * 1000) + 3600000,
            token_role: "widget", platform: platform, cache_policy: "private,no-store")
        let grant = DJConnectOnlineWidgetReadAuthorization(contract_version: 1, success: true,
            registration: receipt, credential: "djcwread_" + String(repeating: "a", count: 43),
            scope: "online_widget_read_only", cache_policy: "private,no-store")
        var cover: [String: Any] = [:]
        let projection = try passiveCurrentWidgetV4 { projection in
            cover = (projection["artwork"] as? [[String: Any]])?.first ?? [:]
            cover["image_path"] = "/api/djconnect/v1/push/surface/widget/read-cover-v1"
            projection["artwork"] = []
            projection["artwork_status"] = ["state": "unavailable", "reason": "not_prepared"]
        }.passive_session
        let record = DJConnectWidgetOnlineRead.Record(origin: origin, sessionID: projection.session_id,
            environment: .sandbox, authorization: grant)
        #expect(record.valid)
        var payload: [String: Any] = ["success": true, "contract_version": 1, "cache_policy": "private,no-store",
            "registration": try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)),
            "passive_session": try JSONSerialization.jsonObject(with: JSONEncoder().encode(projection))]
        let metadata = try JSONSerialization.data(withJSONObject: payload)
        SurfacePushHTTPWire.setup(metadata, initial: [503])
        guard case .widget(let cache) = try await wire.readOnlineWidget(record, isCurrent: { true }) else {
            Issue.record("Expected a newly confirmed widget frame"); return
        }
        #expect(cache.projection == projection)
        let sent = SurfacePushHTTPWire.captured
        #expect(sent.count == 2)
        #expect(sent.first?.httpBody == sent.last?.httpBody)
        #expect(sent.allSatisfy {
            $0.url?.path.hasSuffix("/widget/read-rendering-v1") == true &&
                $0.value(forHTTPHeaderField: "Authorization") == "Bearer " + grant.credential
        })
        SurfacePushHTTPWire.setup(metadata, failures: [.cannotConnectToHost])
        guard case .widget(let recovered) = try await wire.readOnlineWidget(record, isCurrent: { true }) else {
            Issue.record("Expected a fresh frame after a transient host failure"); return
        }
        #expect(recovered.projection == projection)
        let retried = SurfacePushHTTPWire.captured
        #expect(retried.count == 2)
        #expect(retried.first?.httpBody == retried.last?.httpBody)
        #expect(retried.last?.timeoutInterval == 3)
        for code in [401, 403, 410, 429, 503] {
            SurfacePushHTTPWire.setup(metadata, code: code)
            await #expect(throws: (any Error).self) { try await wire.readOnlineWidget(record, isCurrent: { true }) }
            #expect(SurfacePushHTTPWire.captured.count == (code == 503 ? 2 : 1))
        }
        SurfacePushHTTPWire.setup(metadata, initial: [503])
        await #expect(throws: (any Error).self) {
            try await wire.readOnlineWidget(record, isCurrent: { SurfacePushHTTPWire.captured.isEmpty })
        }
        #expect(SurfacePushHTTPWire.captured.count == 1)
        payload["cover"] = cover
        payload["cover_authorization"] = String(repeating: "a", count: 64)
        let withCover = try JSONSerialization.data(withJSONObject: payload)
        let pixels = try passivePNG()
        let image = try JSONSerialization.data(withJSONObject: ["success": true, "contract_version": 1,
            "cover_authorization": String(repeating: "a", count: 64), "image_b64": pixels.base64EncodedString()])
        SurfacePushHTTPWire.setup(withCover, cover: image)
        guard case .widget(let rendered) = try await wire.readOnlineWidget(record, isCurrent: { true }) else {
            Issue.record("Expected the authorized cover"); return
        }
        #expect(rendered.pixels["now_playing"] == pixels)
        SurfacePushHTTPWire.setup(withCover, cover: image, failures: [nil, .dnsLookupFailed])
        guard case .widget(let recoveredCover) = try await wire.readOnlineWidget(record, isCurrent: { true }) else {
            Issue.record("Expected a cover after a transient host failure"); return
        }
        #expect(recoveredCover.pixels["now_playing"] == pixels)
        #expect(SurfacePushHTTPWire.captured.compactMap { $0.url?.lastPathComponent } ==
            ["read-rendering-v1", "read-cover-v1", "read-cover-v1"])
        let replacementAuthorization = String(repeating: "b", count: 64)
        payload["cover_authorization"] = replacementAuthorization
        let replacement = try JSONSerialization.data(withJSONObject: payload)
        let replacementImage = try JSONSerialization.data(withJSONObject: ["success": true, "contract_version": 1,
            "cover_authorization": replacementAuthorization, "image_b64": pixels.base64EncodedString()])
        SurfacePushHTTPWire.setup(withCover, initial: [200, 404, 200, 200],
                                 cover: replacementImage, bodies: [nil, nil, replacement])
        guard case .widget(let replacedCover) = try await wire.readOnlineWidget(record, isCurrent: { true }) else {
            Issue.record("Expected the cover from refreshed rendering metadata"); return
        }
        #expect(replacedCover.pixels["now_playing"] == pixels)
        let coverReads = SurfacePushHTTPWire.captured
        #expect(coverReads.compactMap { $0.url?.lastPathComponent } ==
            ["read-rendering-v1", "read-cover-v1", "read-rendering-v1", "read-cover-v1"])
        let updatedRequest = try #require(coverReads.last?.httpBody)
        let updatedPayload = try #require(JSONSerialization.jsonObject(with: updatedRequest) as? [String: Any])
        #expect(updatedPayload["cover_authorization"] as? String == replacementAuthorization)
        SurfacePushHTTPWire.setup(withCover, initial: [200, 404, 200, 404])
        guard case .widget(let missingReplacement) = try await wire.readOnlineWidget(record, isCurrent: { true }) else {
            Issue.record("Expected metadata when the refreshed cover also disappeared"); return
        }
        #expect(missingReplacement.pixels.isEmpty && SurfacePushHTTPWire.captured.count == 4)
        for code in [401, 403, 410] {
            SurfacePushHTTPWire.setup(withCover, code: code, initial: [200])
            await #expect(throws: (any Error).self) { try await wire.readOnlineWidget(record, isCurrent: { true }) }
            #expect(SurfacePushHTTPWire.captured.count == 2)
            #expect(SurfacePushHTTPWire.captured.last?.url?.path.hasSuffix("/widget/read-cover-v1") == true)
        }
        SurfacePushHTTPWire.setup(withCover, code: 503, initial: [503, 200])
        guard case .widget(let noCover) = try await wire.readOnlineWidget(record, isCurrent: { true }) else {
            Issue.record("Expected independently authorized metadata"); return
        }
        #expect(noCover.pixels.isEmpty && SurfacePushHTTPWire.captured.count == 3)
        #expect(DJConnectSurfaceBackgroundHTTP.transientWidgetReadFailure(URLError(.timedOut)))
        #expect(!DJConnectSurfaceBackgroundHTTP.transientWidgetReadFailure(URLError(.serverCertificateUntrusted)))
        #expect(!DJConnectSurfaceBackgroundHTTP.transientWidgetReadFailure(CancellationError()))
    }
}
