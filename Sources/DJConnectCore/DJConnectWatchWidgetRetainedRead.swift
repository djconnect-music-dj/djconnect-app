import Foundation
import Security

/// Retains only the revocable Watch projection reader supplied by Core.
@MainActor public enum DJConnectWatchWidgetRetainedRead {
    public enum Result {
        case unavailable
        case unconfirmed
        case temporarilyUnavailable
        case confirmed(Snapshot)
    }

    public struct Snapshot {
        public let playback: DJConnectWatchWidgetCache
        fileprivate let sourceIsCurrent: @MainActor @Sendable () -> Bool

        @MainActor public var isCurrent: Bool {
            sourceIsCurrent() && playback.isCurrent(at: Date())
        }
    }

    struct Record: Codable, Sendable {
        let version: Int
        let origin: URL
        let environment: DJConnectPushEnvironment
        let receipt: DJConnectSurfacePushReceipt
        let credential: DJConnectSurfaceBackgroundRead
        let floor: DJConnectWatchWidgetReadFloor
        let savedAt: Date
        let expiresAt: Date

        init(origin: URL, environment: DJConnectPushEnvironment, receipt: DJConnectSurfacePushReceipt,
             credential: DJConnectSurfaceBackgroundRead, floor: DJConnectWatchWidgetReadFloor,
             savedAt: Date, expiresAt: Date) throws {
            guard let origin = DJConnectClient.neutralPairedHTTPSOrigin(origin) else { throw DJConnectError.invalidResponse }
            version = 1
            self.origin = origin
            self.environment = environment
            self.receipt = receipt
            self.credential = credential
            self.floor = floor
            self.savedAt = savedAt
            self.expiresAt = expiresAt
            guard isCurrent(at: savedAt, environment: environment) else { throw DJConnectError.invalidResponse }
        }

        func isCurrent(at now: Date, environment: DJConnectPushEnvironment) -> Bool {
            version == 1 && self.environment == environment && DJConnectClient.neutralPairedHTTPSOrigin(origin) == origin
                && receipt.platform == "watchos" && receipt.token_role == "widget" && receipt.state == "registered"
                && receipt.cache_policy == "private,no-store" && receipt.coordinate.isValid && credential.matches(receipt)
                && (1...9_007_199_254_740_991).contains(receipt.expires_at_ms)
                && floor.isValidForRetention && savedAt <= now && now < expiresAt
                && expiresAt.timeIntervalSince1970 <= Double(receipt.expires_at_ms) / 1000
        }
    }

    /// Reads only from the actual signed complication and from its explicitly
    /// shared device-only Keychain item. App, simulator and unavailable Keychain cannot dispatch.
    public static func read() async -> Result {
        #if os(watchOS) && !targetEnvironment(simulator)
        guard let environment = signingEnvironment(bundleID: DJConnectWatchWidgetPushToken.extensionBundleID) else {
            return .unavailable
        }
        do {
            // Only definitive absence permits the bounded local timeline.
            // A Keychain error must not be mistaken for an absent grant.
            guard try load() != nil else { return .unavailable }
            guard let snapshot = try await read(environment: environment, load: load, transport: {
                try DJConnectSurfaceBackgroundHTTP(baseURL: $0)
            }) else { return .unconfirmed }
            return .confirmed(snapshot)
        } catch where DJConnectSurfaceBackgroundHTTP.transientWidgetReadFailure(error) {
            return .temporarilyUnavailable
        } catch { return .unconfirmed }
        #else
        return .unavailable
        #endif
    }

    static func read(environment: DJConnectPushEnvironment, load: @escaping @MainActor @Sendable () throws -> Data?,
                     transport: (URL) throws -> DJConnectSurfaceBackgroundHTTP) async throws -> Snapshot? {
        guard let data = try load(), data.count <= 4096,
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
        let now = Date()
        guard record.isCurrent(at: now, environment: environment) else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .seconds(record.expiresAt.timeIntervalSince(now)))
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && ContinuousClock.now < deadline && record.isCurrent(at: Date(), environment: environment)
                && (try? load()) == data
        }
        guard current() else { return nil }
        let playback = try await transport(record.origin).watchWidgetRead(record.credential,
            original: record.receipt, originalDeadline: deadline, floors: [record.floor], isCurrent: current)
        guard current(), playback.isCurrent(at: Date()) else { return nil }
        return .init(playback: playback, sourceIsCurrent: current)
    }

    static func retain(origin: URL, environment: DJConnectPushEnvironment, receipt: DJConnectSurfacePushReceipt,
                       credential: DJConnectSurfaceBackgroundRead, floor: DJConnectWatchWidgetReadFloor,
                       originalDeadline: ContinuousClock.Instant) throws {
        #if os(watchOS) && !targetEnvironment(simulator)
        guard signingEnvironment(bundleID: appBundleID) == environment else { throw DJConnectError.invalidResponse }
        let now = Date()
        let remaining = ContinuousClock.now.duration(to: originalDeadline).components
        let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        let expiry = min(Date(timeIntervalSince1970: Double(receipt.expires_at_ms) / 1000), now.addingTimeInterval(seconds))
        let record = try Record(origin: origin, environment: environment, receipt: receipt, credential: credential,
            floor: floor, savedAt: now, expiresAt: expiry)
        let bytes = try JSONEncoder().encode(record)
        let update: [String: Any] = [kSecValueData as String: bytes,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw DJConnectError.invalidResponse }
        let attributes = query.merging(update) { _, value in value }
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw DJConnectError.invalidResponse }
        #endif
    }

    /// The original Watch owner closes local access independently of the relay.
    @discardableResult public static func withdraw() -> Bool {
        #if os(watchOS) && !targetEnvironment(simulator)
        guard !DJConnectLocalization.isQualificationProcess, Bundle.main.bundleIdentifier == appBundleID else { return false }
        return SecItemDelete(query as CFDictionary) == errSecSuccess
        #else
        return false
        #endif
    }

    #if os(watchOS) && !targetEnvironment(simulator)
    private static let appBundleID = "dev.djconnect.ios.watch"
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.djconnect.watch-widget.retained-read-v1",
         kSecAttrAccount as String: DJConnectWatchWidgetPushToken.widgetKind,
         kSecAttrAccessGroup as String: DJConnectLocalization.appGroupIdentifier,
         kSecAttrSynchronizable as String: false]
    }

    private static func signingEnvironment(bundleID: String) -> DJConnectPushEnvironment? {
        guard !DJConnectLocalization.isQualificationProcess, Bundle.main.bundleIdentifier == bundleID else { return nil }
        return DJConnectPushEnvironment(signedAppleEnvironment: DJConnectPushEnvironment.internalSigningEnvironment)
    }

    private static func load() throws -> Data? {
        var lookup = query
        lookup[kSecReturnAttributes as String] = true
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let value = item as? [String: Any],
              value[kSecAttrAccessGroup as String] as? String == DJConnectLocalization.appGroupIdentifier,
              value[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
              let bytes = value[kSecValueData as String] as? Data else { throw DJConnectError.invalidResponse }
        return bytes
    }
    #endif
}
