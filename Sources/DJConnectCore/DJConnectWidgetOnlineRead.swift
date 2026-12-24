import Foundation
import OSLog
import Security

struct DJConnectOnlineWidgetReadAuthorization: Codable, Sendable {
    let contract_version: Int
    let success: Bool
    let registration: DJConnectSurfacePushReceipt
    let credential: String
    let scope: String
    let cache_policy: String

    var isValid: Bool {
        success && contract_version == 1 && scope == "online_widget_read_only" && cache_policy == "private,no-store"
            && credential.range(of: "^djcwread_[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
            && matches(registration) && registration.coordinate.isValid
            && ["ios", "ipados", "macos", "watchos"].contains(registration.platform)
            && (1...9_007_199_254_740_991).contains(registration.expires_at_ms)
    }

    func matches(_ receipt: DJConnectSurfacePushReceipt) -> Bool {
        receipt.coordinate == registration.coordinate && receipt.expires_at_ms == registration.expires_at_ms
            && receipt.platform == registration.platform && receipt.state == "registered"
            && receipt.token_role == "widget" && receipt.cache_policy == "private,no-store"
    }
}

/// A device-only credential to ask Core for a current rendering. Every fetch
/// needs fresh admission from Core, including after app or extension restart.
@MainActor public enum DJConnectWidgetOnlineRead {
    public enum Result: Sendable {
        case unavailable
        case unconfirmed
        case temporarilyUnavailable
        case widget(DJConnectPassiveSurfaceCache)
        case watch(DJConnectWatchWidgetCache)

        /// Ask for new authorization before expiry. This is a scheduling hint
        /// only. The timeline still redacts every field at its own deadline.
        public func refreshDate(at now: Date) -> Date? {
            let deadlines: [Date]
            switch self {
            case .temporarilyUnavailable: return now.addingTimeInterval(60)
            case .widget(let cache) where cache.isCurrent(at: now): deadlines = cache.projection.deadlines
            case .watch(let cache) where cache.isCurrent(at: now): deadlines = cache.projection.deadlines
            default: return nil
            }
            guard let first = deadlines.first(where: { $0 > now }) else { return nil }
            let lead = min(15, first.timeIntervalSince(now) / 4)
            let expiryRefresh = first.addingTimeInterval(-lead)
            // WidgetKit may coalesce the track-change push. Ask for a new
            // authorized read when the visible timer runs out, without
            // predicting another track or changing any redaction deadline.
            guard case .widget(let cache) = self,
                  let track = cache.projection.currentPlayback(at: now),
                  let progress = track.progress, progress.playback_state == "playing",
                  let fraction = progress.fraction(at: now, playback: track, state: cache.projection.playback_state),
                  fraction < 1, let observed = DJConnectHistoryEntry.date(progress.observed_at)
            else { return expiryRefresh }
            let end = observed.addingTimeInterval(Double(progress.duration_ms - progress.position_ms) / 1000)
            return end > now ? min(expiryRefresh, end) : expiryRefresh
        }
    }

    struct Record: Codable, Sendable {
        let origin: URL
        let sessionID: String
        let environment: DJConnectPushEnvironment
        let authorization: DJConnectOnlineWidgetReadAuthorization

        var valid: Bool {
            DJConnectClient.neutralPairedHTTPSOrigin(origin) == origin
                && DJConnectSurfacePushCoordinate.identifier(sessionID)
                && authorization.isValid
        }

        func matches(origin: URL, sessionID: String, environment: DJConnectPushEnvironment,
                     platform: String, coordinate: DJConnectSurfacePushCoordinate, expiry: Int64, now: Int64) -> Bool {
            let receipt = authorization.registration
            return valid && self.origin == origin && self.sessionID == sessionID && self.environment == environment
                && receipt.platform == platform && receipt.coordinate == coordinate
                && receipt.expires_at_ms == expiry && now < expiry
        }
    }

    /// Foreground status only. The extension still needs a fresh authorized read for every timeline.
    static func hasRetainedRead(origin: URL, sessionID: String, environment: DJConnectPushEnvironment,
                                platform: String, coordinate: DJConnectSurfacePushCoordinate, expiry: Int64) -> Bool {
        guard hostBundle == Bundle.main.bundleIdentifier, signedEnvironment == environment,
              let bytes = try? load(), bytes.count <= 4096,
              let record = try? JSONDecoder().decode(Record.self, from: bytes) else { return false }
        return record.matches(origin: origin, sessionID: sessionID, environment: environment, platform: platform,
                              coordinate: coordinate, expiry: expiry, now: Int64(Date().timeIntervalSince1970 * 1000))
    }

    static func retain(_ record: Record) throws {
        guard record.valid, Self.hostBundle == Bundle.main.bundleIdentifier,
              Self.signedEnvironment == record.environment else { throw DJConnectError.invalidResponse }
        let bytes = try JSONEncoder().encode(record)
        guard bytes.count <= 4096 else { throw DJConnectError.invalidResponse }
        let update: [String: Any] = [kSecValueData as String: bytes,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let result = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if result == errSecSuccess { return }
        guard result == errSecItemNotFound,
              SecItemAdd(query.merging(update) { _, rhs in rhs } as CFDictionary, nil) == errSecSuccess
        else { throw DJConnectError.invalidResponse }
    }

    /// Multiple configured widget families can ask for today's timeline together.
    /// Share only their in-flight request, with no reuse after completion.
    @MainActor final class TimelineReadFlight {
        private var pending: (scope: Data, id: UUID, task: Task<Result, Never>)?

        func start(scope: Data, operation: @escaping @MainActor @Sendable () async -> Result) -> Task<Result, Never> {
            if let pending, pending.scope == scope { return pending.task }
            cancel()
            let id = UUID()
            let task = Task { @MainActor in
                defer { if pending?.id == id { pending = nil } }
                return await operation()
            }
            pending = (scope, id, task)
            return task
        }

        func cancel() {
            pending?.task.cancel()
            pending = nil
        }
    }

    // Mirror only the local Debug preference. The extension records fixed
    // stages in Unified Logging, never payloads, errors, IDs or credentials.
    private static let debugKey = "DJConnectWidgetTimelineDebug.v1"
    private static let logger = Logger(subsystem: "dev.djconnect", category: "widget-timeline")
    public static func setTimelineDebug(_ enabled: Bool) {
        guard !DJConnectLocalization.isQualificationProcess, Bundle.main.bundleIdentifier == hostBundle else { return }
        UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier)?.set(enabled, forKey: debugKey)
    }

    enum Stage: String {
        case requested, readerMissing, readerInvalid, readerUnavailable, readAttempt, responseReceived
        case coverAbsent, coverRejected, coverAttempt, coverUnavailable
        case transientFailure, unconfirmed, scopeChanged, accepted, acceptedWithCover
    }

    static func trace(_ stage: Stage) {
        #if !os(watchOS)
        guard !DJConnectLocalization.isQualificationProcess, Bundle.main.bundleIdentifier == extensionBundle,
              UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier)?.bool(forKey: debugKey) == true else { return }
        logger.debug("stage=\(stage.rawValue, privacy: .public)")
        #endif
    }

    private static let timelineReadFlight = TimelineReadFlight()

    public static func read() async -> Result {
        trace(.requested)
        guard Self.extensionBundle == Bundle.main.bundleIdentifier,
              let environment = Self.signedEnvironment else {
            trace(.readerUnavailable)
            return .unavailable
        }
        do {
            guard let bytes = try load() else {
                trace(.readerMissing)
                timelineReadFlight.cancel()
                return .unavailable
            }
            guard bytes.count <= 4096, let record = try? JSONDecoder().decode(Record.self, from: bytes),
                  record.valid, record.environment == environment else {
                trace(.readerInvalid)
                timelineReadFlight.cancel()
                return .unconfirmed
            }
            let current: @MainActor @Sendable () -> Bool = {
                !Task.isCancelled && (try? load()) == bytes
            }
            let request = timelineReadFlight.start(scope: bytes) {
                do {
                    let result = try await DJConnectSurfaceBackgroundHTTP(baseURL: record.origin)
                        .readOnlineWidget(record, isCurrent: current)
                    return current() ? result : .unconfirmed
                } catch where current() && DJConnectSurfaceBackgroundHTTP.transientWidgetReadFailure(error) {
                    trace(.transientFailure)
                    return .temporarilyUnavailable
                } catch {
                    trace(.unconfirmed)
                    return .unconfirmed
                }
            }
            let result = await request.value
            guard current() else {
                trace(.scopeChanged)
                return .unconfirmed
            }
            if case .widget(let cache) = result {
                trace(cache.pixels["now_playing"] == nil ? .accepted : .acceptedWithCover)
            }
            return result
        } catch {
            trace(.readerUnavailable)
            timelineReadFlight.cancel()
            return .unconfirmed
        }
    }

    @discardableResult public static func withdraw() -> Bool {
        guard !DJConnectLocalization.isQualificationProcess, Bundle.main.bundleIdentifier == Self.hostBundle else {
            return false
        }
        return SecItemDelete(query as CFDictionary) == errSecSuccess
    }

    private static let hostBundle: String = {
        #if os(watchOS)
        "dev.djconnect.ios.watch"
        #elseif os(macOS)
        "dev.djconnect.mac"
        #else
        "dev.djconnect.ios"
        #endif
    }()

    private static let extensionBundle: String = {
        #if os(watchOS)
        DJConnectWatchWidgetPushToken.extensionBundleID
        #else
        hostBundle + ".track-insight-widget"
        #endif
    }()

    private static var signedEnvironment: DJConnectPushEnvironment? {
        guard !DJConnectLocalization.isQualificationProcess else { return nil }
        #if targetEnvironment(simulator)
        return nil
        #elseif os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let raw = SecTaskCopyValueForEntitlement(task, "com.apple.developer.aps-environment" as CFString, nil)
                as? String else { return nil }
        return DJConnectPushEnvironment(signedAppleEnvironment: raw)
        #else
        return DJConnectPushEnvironment(signedAppleEnvironment: DJConnectPushEnvironment.internalSigningEnvironment)
        #endif
    }

    private static var query: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.djconnect.widget.online-read-v1",
            kSecAttrAccount as String: Self.hostBundle,
            kSecAttrAccessGroup as String: DJConnectLocalization.appGroupIdentifier,
            kSecAttrSynchronizable as String: false,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    private static func load() throws -> Data? {
        var request = query
        request[kSecReturnAttributes as String] = true
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let value = item as? [String: Any],
              value[kSecAttrAccessGroup as String] as? String == DJConnectLocalization.appGroupIdentifier,
              value[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
              let bytes = value[kSecValueData as String] as? Data else { throw DJConnectError.invalidResponse }
        return bytes
    }
}
