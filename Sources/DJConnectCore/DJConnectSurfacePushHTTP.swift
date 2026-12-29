import Foundation

/// Closed request bytes captured once by the owning registration attempt.
/// No operation ID, consent, purpose or native token is created here.
public struct DJConnectSurfacePushRequest: Sendable {
    static func matchesLiveActivityTarget(platform: String, target: [String: String]) -> Bool {
        ["ios", "ipados"].contains(platform) && target["app_bundle_id"] == "dev.djconnect.ios"
            && target["attributes_type"] == "DJConnectSessionLiveActivityAttributes"
    }

    let bytes: Data
    public let deviceID: String
    public let clientType: String
    public let sessionID: String
    public let tokenRole: String
    public let instanceID: String
    let operationID: String
    let platform: String
    let expected: DJConnectSurfacePushCoordinate?
    public init?(identity: DJConnectIdentity, sessionID: String, operationID: String,
                 platform: String, osVersion: String, target: [String: String], token: Data,
                 environment: String, consent: [String: Bool], expected: DJConnectSurfacePushCoordinate?) {
        let id = DJConnectSurfacePushCoordinate.identifier
        let role = target["widget_kind"] == nil ? "live_activity_update" : "widget"
        let fields: Set<String> = role == "widget"
            ? ["instance_id", "app_bundle_id", "extension_bundle_id", "widget_kind"]
            : ["instance_id", "app_bundle_id", "activity_id", "attributes_type"]
        let consentFields: Set<String> = ["background_read", "os_snapshot_cache", "locked_display", "external_push_content", "allow_remote_start"]
        let version = osVersion.split(separator: ".").compactMap { Int($0) }
        guard id(sessionID), id(identity.deviceID), identity.deviceID.hasPrefix(platform == "watchos" ? "djconnect-watchos-" : platform == "macos" ? "djconnect-macos-" : "djconnect-ios-"), let instance = target["instance_id"], id(instance),
              operationID.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$", options: .regularExpression) != nil,
              ["ios", "ipados", "macos", "watchos"].contains(platform),
              role == "widget" || Self.matchesLiveActivityTarget(platform: platform, target: target),
              platform != "watchos" || (role == "widget" && target["app_bundle_id"] == "dev.djconnect.ios.watch" &&
                target["extension_bundle_id"] == DJConnectWatchWidgetPushToken.extensionBundleID &&
                target["widget_kind"] == DJConnectWatchWidgetPushToken.widgetKind),
              identity.clientType.rawValue == (platform == "watchos" ? "watchos" : platform == "macos" ? "macos" : "ios"),
              osVersion.range(of: "^[1-9][0-9]?(?:\\.[0-9]{1,2}){1,2}$", options: .regularExpression) != nil,
              version.count >= 2, role == "widget" ? version[0] >= 26 :
                (platform != "macos" && (version[0] > (platform == "ipados" ? 17 : 16) ||
                    (version[0] == (platform == "ipados" ? 17 : 16) && version[1] >= (platform == "ipados" ? 0 : 1)))),
              (16...2048).contains(token.count), ["sandbox", "production"].contains(environment),
              Set(target.keys) == fields, target.allSatisfy({ key, value in
                  value.utf8.count <= 200 && (key.hasSuffix("bundle_id")
                      ? value.range(of: "^[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)+$", options: .regularExpression) != nil : id(value))
              }), Set(consent.keys) == consentFields, consent["os_snapshot_cache"] == true,
              consent["allow_remote_start"] == false,
              role == "widget" ? (consent["background_read"] == true && consent["external_push_content"] == false) :
                (consent["locked_display"] == true && consent["external_push_content"] == true),
              expected?.isValid ?? true else { return nil }
        var body: [String: Any] = ["contract_version":1,"device_id":identity.deviceID,"client_type":identity.clientType.rawValue,
            "session_id":sessionID,"operation_id":operationID,"platform":platform,"os_version":osVersion,
            "token_role":role,"target":target,"apns_token":token.map { String(format:"%02x",$0) }.joined(),
            "apns_environment":environment,"consent":consent,"expected_registration":NSNull()]
        if let expected { body["expected_registration"] = ["registration_id":expected.registration_id,"generation":expected.generation,"revision":expected.revision] }
        guard let bytes = try? JSONSerialization.data(withJSONObject:body,options:[.sortedKeys]), bytes.count <= 16384 else { return nil }
        self.bytes = bytes; deviceID = identity.deviceID; clientType = identity.clientType.rawValue
        self.sessionID = sessionID; tokenRole = role; instanceID = instance
        self.operationID = operationID; self.platform = platform; self.expected = expected
    }
}

public struct DJConnectSurfacePushContext: Decodable, Sendable {
    public let success: Bool
    public let contract_version: Int
    public let available: Bool
    public let expires_at_ms: Int64
    public let cache_policy: String
    /// Discovery metadata only; this is not an original owner/purpose witness.
    public var hasValidShape: Bool {
        success && contract_version == 1 && available && expires_at_ms > 0 &&
        expires_at_ms <= 9_007_199_254_740_991 && cache_policy == "private,no-store"
    }
}

public struct DJConnectSurfacePushStatus: Decodable, Sendable {
    public let success: Bool
    public let contract_version: Int
    public let registration: DJConnectSurfacePushReceipt
}

/// A fixed HA POST only. No WS/HTTP fallback, retry, redirects, cookie/auth
/// storage, ambient headers, credential minting or persistent response cache.
@MainActor final class SurfacePushBudget {
    var active = 0
    nonisolated init() {}
}
@MainActor final class DJConnectSurfacePushHTTP {
    private let budget: SurfacePushBudget
    private let session: URLSession
    nonisolated init(configuration: URLSessionConfiguration = .ephemeral) {
        budget = DJConnectTransportResources.current.surfacePush
        configuration.httpAdditionalHeaders = nil; configuration.urlCache = nil
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil; configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10; configuration.timeoutIntervalForResource = 10
        session = URLSession(configuration: configuration)
    }
    deinit { session.invalidateAndCancel() }
    func send(_ request: URLRequest, maximumBytes: Int = 65_536,
              networkErrors: DJConnectBoundedHTTPTransport.NetworkErrorPolicy = .standard,
              isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        guard budget.active < 2, request.httpMethod == "POST", let bytes = request.httpBody, bytes.count <= 16384,
              let url = request.url, let c = URLComponents(url:url,resolvingAgainstBaseURL:false),
              ["https","http"].contains(c.scheme), c.host?.isEmpty == false,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              isCurrent(), !Task.isCancelled else { throw DJConnectError.invalidResponse }
        budget.active += 1; defer { budget.active -= 1 }
        let result = try await DJConnectBoundedHTTPTransport.send(request,using:session,maximumBytes:maximumBytes,
            networkErrors: networkErrors,
            beforeDispatch:{ guard isCurrent() else { throw CancellationError() } },validateResponse:{ response in
                switch response.statusCode {
                case 200: break
                case 401: throw DJConnectError.authStale(statusCode:401,message:nil)
                case 403: throw DJConnectError.profile(code:.profileAccessDenied,statusCode:403,message:nil)
                default: throw DJConnectError.server(statusCode:response.statusCode,message:nil)
                }
                guard response.mimeType?.lowercased() == "application/json",
                      response.textEncodingName.map({ ["utf-8","utf8"].contains($0.lowercased()) }) ?? true,
                      response.value(forHTTPHeaderField:"Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
                      response.value(forHTTPHeaderField:"Cache-Control")?.lowercased().split(separator:",").contains(where:{ $0.trimmingCharacters(in:.whitespaces) == "no-store" }) == true,
                      response.value(forHTTPHeaderField:"Referrer-Policy")?.lowercased() == "no-referrer",
                      response.value(forHTTPHeaderField:"X-Content-Type-Options")?.lowercased() == "nosniff"
                else { throw DJConnectError.invalidResponse }
                return "application/json"
            })
        guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
        try DJConnectSurfacePushJSON.validate(result.data, maximumBytes: maximumBytes)
        return result.data
    }
}

/// Comparison state for one retained Watch grant. It contains no credentials
/// and can never establish registration, consent or a local clock deadline.
struct DJConnectWatchWidgetReadFloor: Codable, Sendable {
    private let grantID: String
    private let session: String
    private let binding: String
    private let generation: String
    private var sequence: Int
    private var moodRevision: Int
    private var observedAt: Date
    private var expiresAt: Date
    private var asOf: Date

    init(grant: DJConnectWatchWidgetResponse) throws {
        let frame = grant.passive_session
        guard grant.validates(sessionID: frame.session_id),
              let observed = DJConnectHistoryEntry.date(frame.observed_at),
              let expiry = DJConnectHistoryEntry.date(frame.expires_at),
              let asOf = DJConnectHistoryEntry.date(frame.as_of) else { throw DJConnectError.invalidResponse }
        grantID = grant.grant_id
        session = frame.session_id
        binding = frame.binding_id
        generation = frame.generation
        sequence = frame.delivery_sequence
        moodRevision = frame.mood.revision
        observedAt = observed
        expiresAt = expiry
        self.asOf = asOf
    }

    func matches(_ grant: DJConnectWatchWidgetResponse) -> Bool {
        grant.validates(sessionID: session) && grant.grant_id == grantID
            && matches(grant.passive_session)
    }

    var isValidForRetention: Bool {
        [grantID, session, binding, generation].allSatisfy(DJConnectSurfacePushCoordinate.identifier)
            && sequence >= 0 && moodRevision >= 0 && observedAt <= asOf && asOf < expiresAt
    }

    func advancing(to frame: DJConnectWatchWidgetProjection) throws -> Self {
        guard matches(frame), frame.delivery_sequence >= sequence, frame.mood.revision >= moodRevision,
              let observed = DJConnectHistoryEntry.date(frame.observed_at), observed >= observedAt,
              let expiry = DJConnectHistoryEntry.date(frame.expires_at),
              observed > observedAt || expiry <= expiresAt,
              let receivedAsOf = DJConnectHistoryEntry.date(frame.as_of), receivedAsOf >= asOf else {
            throw DJConnectError.invalidResponse
        }
        var result = self
        result.sequence = frame.delivery_sequence
        result.moodRevision = frame.mood.revision
        result.observedAt = observed
        result.expiresAt = expiry
        result.asOf = receivedAsOf
        return result
    }

    private func matches(_ frame: DJConnectWatchWidgetProjection) -> Bool {
        frame.session_id == session && frame.binding_id == binding && frame.generation == generation
    }
}

private struct DJConnectOnlineWidgetBackgroundFrame: Decodable {
    let success: Bool
    let contract_version: Int
    let registration: DJConnectSurfacePushReceipt
    let passive_session: DJConnectPassiveSession
    let cache_policy: String
    let cover: DJConnectPassiveSession.Artwork?
    let cover_authorization: String?
}

private struct DJConnectOnlineWidgetCover: Decodable {
    let success: Bool
    let contract_version: Int
    let cover_authorization: String
    let image_b64: String

    func image(matching authorization: String) throws -> Data {
        guard success, contract_version == 1, cover_authorization == authorization,
              image_b64.utf8.count <= 256_000, let bytes = Data(base64Encoded: image_b64),
              !bytes.isEmpty, bytes.base64EncodedString() == image_b64 else {
            throw DJConnectError.invalidResponse
        }
        return bytes
    }
}

private struct DJConnectWatchWidgetBackgroundRead: Decodable {
    let success: Bool
    let contract_version: Int
    let registration: DJConnectSurfacePushReceipt
    let passive_session: DJConnectWatchWidgetProjection
    let artwork_b64: String?
    let cache_policy: String

    static func decode(_ data: Data) throws -> Self {
        let required: Set<String> = ["registration_id", "generation", "revision", "state",
            "expires_at_ms", "token_role", "platform", "cache_policy"]
        guard let fields = try DirectRichWireJSON.parse(data, maximumBytes: 65_536).object,
              Set(fields.keys) == ["success", "contract_version", "registration", "passive_session",
                                  "artwork_b64", "cache_policy"],
              let registration = fields["registration"]?.object,
              required.isSubset(of: Set(registration.keys)),
              registration.keys.allSatisfy({ required.contains($0) || $0 == "last_error" }) else {
            throw DJConnectError.invalidResponse
        }
        if let error = registration["last_error"], error != .null, error.string == nil {
            throw DJConnectError.invalidResponse
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

/// This client owns no paired token store. Its only request authentication is
/// the separately scoped original read credential, never an app/issuer bearer.
@MainActor public final class DJConnectSurfaceBackgroundHTTP {
    private let url: URL
    private let transport: DJConnectSurfacePushHTTP
    private let nowMS: @MainActor @Sendable () -> Int64
    public convenience init(baseURL: URL) throws { try self.init(baseURL:baseURL,configuration:.ephemeral) }
    init(baseURL: URL, configuration: URLSessionConfiguration, nowMS: @escaping @MainActor @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) throws {
        guard let c = URLComponents(url:baseURL,resolvingAgainstBaseURL:false),
              ["https","http"].contains(c.scheme), c.host?.isEmpty == false,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else { throw DJConnectError.invalidResponse }
        url = baseURL.appendingPathComponent("api/djconnect/v1/push/surface")
        transport = DJConnectSurfacePushHTTP(configuration:configuration)
        self.nowMS = nowMS
    }
    public func read(_ original: DJConnectSurfaceBackgroundRead,
                     isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectSurfacePushReadResponse {
        guard original.credential.range(of:"^djcsurface_[A-Za-z0-9_-]{43}$",options:.regularExpression) != nil,
              original.scope == "exact_original_surface_read_only", original.cache_policy == "private,no-store",
              DJConnectSurfacePushCoordinate.identifier(original.registration_id),
              original.expires_at_ms > nowMS(), original.expires_at_ms <= 9_007_199_254_740_991 else { throw DJConnectError.invalidResponse }
        let data = try await sendRead(path: "read", registrationID: original.registration_id, credential: original.credential,
            isCurrent: { isCurrent() && self.nowMS() < original.expires_at_ms })
        guard let response = try? JSONDecoder().decode(DJConnectSurfacePushReadResponse.self,from:data) else { throw DJConnectError.invalidResponse }
        return response // Original admission, IDs/rights/deadlines still checked by the owner.
    }

    func watchWidgetRead(_ credential: DJConnectSurfaceBackgroundRead,
                         original: DJConnectSurfacePushReceipt, grant: DJConnectWatchWidgetResponse,
                         originalDeadline: ContinuousClock.Instant, floor: DJConnectWatchWidgetReadFloor? = nil,
                         isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectWatchWidgetCache {
        let grantFloor = try DJConnectWatchWidgetReadFloor(grant: grant)
        guard floor?.matches(grant) ?? true else { throw DJConnectError.invalidResponse }
        return try await watchWidgetRead(credential, original: original, originalDeadline: originalDeadline,
            floors: [grantFloor] + (floor.map { [$0] } ?? []), isCurrent: isCurrent)
    }

    func watchWidgetRead(_ credential: DJConnectSurfaceBackgroundRead,
                         original: DJConnectSurfacePushReceipt, originalDeadline: ContinuousClock.Instant,
                         floors: [DJConnectWatchWidgetReadFloor],
                         isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectWatchWidgetCache {
        guard credential.matches(original), original.coordinate.isValid, original.state == "registered",
              original.platform == "watchos", original.token_role == "widget", original.cache_policy == "private,no-store",
              !floors.isEmpty, nowMS() < original.expires_at_ms,
              original.expires_at_ms <= 9_007_199_254_740_991, ContinuousClock.now < originalDeadline else {
            throw DJConnectError.invalidResponse
        }
        let data = try await sendRead(path: "watch-read", registrationID: original.registration_id,
            credential: credential.credential, isCurrent: {
                isCurrent() && ContinuousClock.now < originalDeadline && self.nowMS() < original.expires_at_ms
            })
        let read = try DJConnectWatchWidgetBackgroundRead.decode(data)
        let frame = read.passive_session
        let now = Date(timeIntervalSince1970: Double(nowMS()) / 1000)
        guard read.success, read.contract_version == 1, read.cache_policy == original.cache_policy,
              read.registration.coordinate == original.coordinate, read.registration.state == original.state,
              read.registration.platform == original.platform, read.registration.token_role == original.token_role,
              read.registration.expires_at_ms == original.expires_at_ms, read.registration.cache_policy == original.cache_policy,
              frame.isCurrent(at: now),
              let frameExpiry = DJConnectHistoryEntry.date(frame.expires_at),
              frameExpiry <= Date(timeIntervalSince1970: Double(original.expires_at_ms) / 1000),
              ContinuousClock.now.advanced(by: .seconds(frameExpiry.timeIntervalSince(now))) <= originalDeadline else {
            throw DJConnectError.invalidResponse
        }
        for floor in floors { _ = try floor.advancing(to: frame) }
        let image: Data?
        if let encoded = read.artwork_b64 {
            guard encoded.utf8.count <= 32_000, let decoded = Data(base64Encoded: encoded),
                  !decoded.isEmpty, decoded.base64EncodedString() == encoded, frame.currentArtwork(at: now) != nil else {
                throw DJConnectError.invalidResponse
            }
            image = decoded
        } else {
            guard frame.artwork.isEmpty else { throw DJConnectError.invalidResponse }
            image = nil
        }
        guard isCurrent(), !Task.isCancelled, ContinuousClock.now < originalDeadline,
              nowMS() < original.expires_at_ms else { throw CancellationError() }
        return try DJConnectWatchWidgetCache(projection: frame, image: image, at: now)
    }

    func retainedWidgetRead(_ authorization: DJConnectRetainedWidgetAuthorization,
                            original: DJConnectSurfacePushReceipt, grant: DJConnectRetainedWidgetGrant,
                            originalDeadline: ContinuousClock.Instant,
                            isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectPassiveSession {
        guard authorization.matches(original), DJConnectSurfacePushCoordinate.identifier(grant.sessionID),
              DJConnectSurfacePushCoordinate.identifier(grant.bindingID),
              DJConnectSurfacePushCoordinate.identifier(grant.generation) else {
            throw DJConnectError.invalidResponse
        }
        let data = try await sendRead(path: "retained-read", registrationID: original.registration_id,
            credential: authorization.credential, isCurrent: {
                isCurrent() && ContinuousClock.now < originalDeadline && self.nowMS() < original.expires_at_ms
            })
        guard let response = try? JSONDecoder().decode(DJConnectRetainedWidgetRead.self, from: data),
              response.matches(original, grant: grant, now: Date(timeIntervalSince1970: Double(nowMS()) / 1000)) else {
            throw DJConnectError.invalidResponse
        }
        guard isCurrent(), !Task.isCancelled, ContinuousClock.now < originalDeadline else {
            throw CancellationError()
        }
        return response.passive_session
    }

    func readOnlineWidget(_ record: DJConnectWidgetOnlineRead.Record,
        isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectWidgetOnlineRead.Result {
        let auth = record.authorization
        let remoteExpiry = Date(timeIntervalSince1970: Double(auth.registration.expires_at_ms) / 1000)
        let current: @MainActor @Sendable () -> Bool = { isCurrent() && Date() < remoteExpiry }
        // A single short retry is shared by the pure rendering and cover
        // reads. Never replay registration or fall back to private app data.
        // The first request may consume its full ten-second timeout. Allow
        // the delay to finish, then cap the one additional request at 3s.
        let retryUntil = ContinuousClock.now.advanced(by: .seconds(11))
        var retried = false
        func fetch(_ path: String, cover: String? = nil, timeout: TimeInterval = 10,
                   whileValid valid: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
            guard valid(), !Task.isCancelled else { throw CancellationError() }
            DJConnectWidgetOnlineRead.trace(cover == nil ? .readAttempt : .coverAttempt)
            do {
                return try await sendRead(path: path, registrationID: auth.registration.registration_id,
                    credential: auth.credential, coverAuthorization: cover, timeout: timeout, isCurrent: valid)
            } catch {
                guard !retried, Self.transientWidgetReadFailure(error),
                      ContinuousClock.now < retryUntil, valid(), !Task.isCancelled else { throw error }
                retried = true
                try await Task.sleep(for: .milliseconds(250))
                guard valid(), !Task.isCancelled else { throw CancellationError() }
                guard ContinuousClock.now < retryUntil else { throw error }
                return try await sendRead(path: path, registrationID: auth.registration.registration_id,
                    credential: auth.credential, coverAuthorization: cover, timeout: 3, isCurrent: valid)
            }
        }
        let data: Data
        let supportsCover = ["ios", "ipados", "macos"].contains(auth.registration.platform)
        if supportsCover {
            do {
                data = try await fetch("widget/read-rendering-v1", whileValid: current)
            } catch DJConnectError.server(statusCode: 404, message: _) {
                data = try await fetch("widget/read-online", whileValid: current)
            }
        } else {
            data = try await fetch("widget/read-online", whileValid: current)
        }
        DJConnectWidgetOnlineRead.trace(.responseReceived)
        let now = Date()
        guard current() else { throw CancellationError() }
        if auth.registration.platform == "watchos" {
            let frame = try DJConnectWatchWidgetBackgroundRead.decode(data)
            guard frame.success && frame.contract_version == 1 && frame.cache_policy == "private,no-store",
                  auth.matches(frame.registration), frame.passive_session.session_id == record.sessionID,
                  let expires = DJConnectHistoryEntry.date(frame.passive_session.expires_at), expires <= remoteExpiry,
                  frame.passive_session.isCurrent(at: now) else { throw DJConnectError.invalidResponse }
            let image: Data?
            if let encoded = frame.artwork_b64 {
                guard encoded.utf8.count <= 32_000, let decoded = Data(base64Encoded: encoded),
                      !decoded.isEmpty, decoded.base64EncodedString() == encoded,
                      frame.passive_session.currentArtwork(at: now) != nil else { throw DJConnectError.invalidResponse }
                image = decoded
            } else {
                guard frame.passive_session.artwork.isEmpty else { throw DJConnectError.invalidResponse }
                image = nil
            }
            return .watch(try .init(projection: frame.passive_session, image: image, at: now))
        }
        var rendering = data
        var rereadCover = false
        while true {
            let now = Date()
            guard current(), !Task.isCancelled else { throw CancellationError() }
            try DJConnectSurfacePushJSON.validate(rendering)
            let frame = try JSONDecoder().decode(DJConnectOnlineWidgetBackgroundFrame.self, from: rendering)
            guard frame.success && frame.contract_version == 1 && frame.cache_policy == "private,no-store",
                  auth.matches(frame.registration), frame.passive_session.session_id == record.sessionID,
                  let expires = DJConnectHistoryEntry.date(frame.passive_session.expires_at), expires <= remoteExpiry,
                  frame.passive_session.surface == .widget, frame.passive_session.isCurrent(at: now)
            else { throw DJConnectError.invalidResponse }
            let cache = try DJConnectPassiveSurfaceCache(projection: frame.passive_session, at: now)
            guard supportsCover, let authorization = frame.cover_authorization,
                  authorization.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                  let artwork = frame.cover, let artworkExpiry = DJConnectHistoryEntry.date(artwork.expires_at),
                  let qualifiedProjection = try? frame.passive_session.admittingOnlineWidgetCover(artwork, at: now)
            else {
                DJConnectWidgetOnlineRead.trace(frame.cover == nil ? .coverAbsent : .coverRejected)
                return .widget(cache)
            }
            let coveredCache = try DJConnectPassiveSurfaceCache(projection: qualifiedProjection, at: now)
            let coverCurrent: @MainActor @Sendable () -> Bool = {
                let time = Date()
                return current() && time < artworkExpiry && cache.isCurrent(at: time)
            }
            do {
                let body = try await fetch("widget/read-cover-v1", cover: authorization,
                                           timeout: rereadCover ? 3 : 10, whileValid: coverCurrent)
                let cover = try JSONDecoder().decode(DJConnectOnlineWidgetCover.self, from: body)
                let pixels = try cover.image(matching: authorization)
                guard coverCurrent() else { throw CancellationError() }
                return .widget(try coveredCache.staging(pixels: ["now_playing": pixels], at: Date()))
            } catch DJConnectError.authStale {
                throw CancellationError()
            } catch DJConnectError.profile {
                throw CancellationError()
            } catch DJConnectError.server(statusCode: 410, message: _) {
                throw CancellationError()
            } catch DJConnectError.server(statusCode: 404, message: _) where !retried
                        && ContinuousClock.now < retryUntil && coverCurrent() && !Task.isCancelled {
                // A new playback sample or artwork can invalidate the exact cover
                // descriptor between reads. Start from fresh rendering metadata.
                retried = true
                rereadCover = true
                rendering = try await fetch("widget/read-rendering-v1", timeout: 3, whileValid: current)
            } catch {
                DJConnectWidgetOnlineRead.trace(.coverUnavailable)
                guard !Task.isCancelled, current(), cache.isCurrent(at: Date()) else { throw CancellationError() }
                return .widget(cache)
            }
        }
    }

    static func transientWidgetReadFailure(_ error: Error) -> Bool {
        switch error {
        case let DJConnectError.server(status, _): return [500, 502, 503, 504].contains(status)
        case let network as URLError:
            return DJConnectBoundedHTTPTransport.NetworkErrorPolicy.includeHostFailures.preserves(network.code)
        default: return false
        }
    }

    private func sendRead(path: String, registrationID: String, credential: String, coverAuthorization: String? = nil,
                          timeout: TimeInterval = 10, isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        var request = URLRequest(url: url.appendingPathComponent(path))
        request.httpMethod = "POST"; request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer " + credential,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        var payload: [String: Any] = ["contract_version": 1, "registration_id": registrationID]
        if let coverAuthorization { payload["cover_authorization"] = coverAuthorization }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        // Only these pure reads participate in the single widget retry budget.
        let onlineRead = ["widget/read-rendering-v1", "widget/read-online", "widget/read-cover-v1"].contains(path)
        return try await transport.send(request, maximumBytes: coverAuthorization == nil ? 65_536 : 260_000,
                                        networkErrors: onlineRead ? .includeHostFailures : .standard, isCurrent: isCurrent)
    }
}
