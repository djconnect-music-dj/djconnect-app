import Foundation

#if os(iOS) && canImport(ActivityKit)
import ActivityKit

@available(iOS 16.1, *)
public struct TrackInsightLiveActivityAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public var title: String
        public var artist: String
        public var deviceName: String?
        public var progressMS: Int?
        public var durationMS: Int?
        public var artworkURL: URL?
        public var isPlaying: Bool
        public var volumePercent: Int?
        public var isLiked: Bool?
        public var animationSeed: Int

        public init(
            title: String,
            artist: String,
            deviceName: String? = nil,
            progressMS: Int? = nil,
            durationMS: Int? = nil,
            artworkURL: URL? = nil,
            isPlaying: Bool = false,
            volumePercent: Int? = nil,
            isLiked: Bool? = nil,
            animationSeed: Int = 0
        ) {
            self.title = title
            self.artist = artist
            self.deviceName = deviceName
            self.progressMS = progressMS
            self.durationMS = durationMS
            self.artworkURL = artworkURL
            self.isPlaying = isPlaying
            self.volumePercent = volumePercent
            self.isLiked = isLiked
            self.animationSeed = animationSeed
        }
    }

    public var sessionID: String

    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}

@available(iOS 16.1, *)
public extension TrackInsightLiveActivityAttributes.ContentState {
    init(playback: DJConnectPlayback) {
        self.init(
            title: playback.trackName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? playback.trackName! : "DJConnect",
            artist: playback.artistName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? playback.artistName! : "Speelt Nu",
            deviceName: playback.device?.name,
            progressMS: playback.progressMS,
            durationMS: playback.durationMS,
            artworkURL: playback.albumImageURL,
            isPlaying: playback.isPlaying == true,
            volumePercent: playback.volumePercent ?? playback.device?.volumePercent,
            isLiked: playback.isLiked ?? playback.favoriteStatus,
            animationSeed: TrackInsightLiveActivityAttributes.ContentState.seed(for: playback)
        )
    }

    static func seed(for playback: DJConnectPlayback) -> Int {
        let value = "\(playback.trackName ?? "")|\(playback.artistName ?? "")|\(playback.device?.name ?? "")"
        return value.unicodeScalars.reduce(0) { result, scalar in
            ((result &* 31) &+ Int(scalar.value)) & 0x7fffffff
        }
    }

    var progress: Double {
        guard let progressMS, let durationMS, durationMS > 0 else {
            return 0
        }
        return min(1, max(0, Double(progressMS) / Double(durationMS)))
    }
}
#endif


/// Shared renderer palette, not personal content or a new backend Mood model.
/// Only closed color tokens are retained as bounded device UI state.
public enum DJConnectSessionMoodTheme: String, Codable, CaseIterable, Sendable {
    case brand, chill, groove, energy, party

    public init(sessionMood: String?) {
        self = sessionMood.flatMap(Self.init(rawValue:)) ?? .brand
    }
    public var colorValues: [UInt32] {
        switch self {
        case .brand: [0x3285FF, 0x843DF5, 0xCB27F5]
        case .chill: [0x4DA3FF, 0x7B61FF, 0xD184FF]
        case .groove: [0x06C7AD, 0x169BC8, 0x10B981]
        case .energy: [0xDDFF00, 0x00B8FF, 0x39FF78]
        case .party: [0xFF287F, 0xAA38F5, 0xF43DCE]
        }
    }
    public var horizonHeroColorValues: [UInt32] {
        self == .groove ? [0x10B5D2, 0x169BC8, 0x169BC0] : colorValues
    }

    public var glow: Double {
        switch self {
        case .brand, .chill: 0.36
        case .groove: 0.46
        case .energy: 0.58
        case .party: 0.66
        }
    }
}

/// Explicit, short-lived local demonstration. Never contains authenticated content,
/// artwork URLs, Profile identity or passive-surface grants.
public struct DJConnectDemoWidgetSnapshot: Codable, Equatable, Sendable {
    public static let storageKey = "DJConnectDemoWidget.v1"
    public static let enabledKey = "DJConnectDemoWidget.enabled.v1"
    public let observedAt: Date
    public let theme: DJConnectSessionMoodTheme
    public let track: String?
    public let artist: String?
    public let album: String?
    public let isPlaying: Bool
    public var expiresAt: Date { observedAt.addingTimeInterval(120) }
    public init(theme: DJConnectSessionMoodTheme, track: String?, artist: String?, album: String?, isPlaying: Bool, at now: Date) {
        self.theme = theme; self.track = track; self.artist = artist; self.album = album
        self.isPlaying = isPlaying; observedAt = now
    }
    public func isCurrent(at now: Date) -> Bool { now >= observedAt && now < expiresAt }
    public func sameContent(as other: Self) -> Bool {
        theme == other.theme && track == other.track && artist == other.artist && album == other.album && isPlaying == other.isPlaying
    }
    public static func load(from defaults: UserDefaults, at now: Date) -> Self? {
        guard defaults.bool(forKey: enabledKey), let data = defaults.data(forKey: storageKey),
              let value = try? JSONDecoder().decode(Self.self, from: data), value.isCurrent(at: now) else { return nil }
        return value
    }
    public static func replace(_ value: Self?, in defaults: UserDefaults) {
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: storageKey)
            defaults.set(true, forKey: enabledKey)
        } else {
            defaults.removeObject(forKey: storageKey)
            defaults.removeObject(forKey: enabledKey)
        }
    }
}

/// Closed, expiring renderer preference only; never proof of an active Session.
public struct DJConnectWidgetPaletteSnapshot: Codable, Equatable, Sendable {
    public static let storageKey = "DJConnectWidgetPalette.v1"
    public let observedAt: Date
    public let theme: DJConnectSessionMoodTheme
    public var expiresAt: Date { observedAt.addingTimeInterval(120) }
    public init(theme: DJConnectSessionMoodTheme, at now: Date) { self.theme = theme; observedAt = now }
    public static func resolve(session: String?, trackInsight: DJConnectSessionMoodTheme?, profile: String?) -> DJConnectSessionMoodTheme {
        if let session, let theme = DJConnectSessionMoodTheme(rawValue: session), theme != .brand { return theme }
        return trackInsight ?? DJConnectSessionMoodTheme(sessionMood: profile)
    }
    public func renderingTheme(at now: Date) -> DJConnectSessionMoodTheme {
        now >= observedAt && now < expiresAt ? theme : .brand
    }
    public static func load(from defaults: UserDefaults, at now: Date) -> Self? {
        guard let data = defaults.data(forKey: storageKey), let value = try? JSONDecoder().decode(Self.self, from: data),
              now >= value.observedAt, now < value.expiresAt else { return nil }
        return value
    }
}

/// Closed ActivityKit-only push rendering. The notification service does
/// not send URLs, cache references, credentials, or owner contribution text.
public struct DJConnectDirectActivityPlayback: Codable, Equatable, Hashable, Sendable {
    public static let schema = "djc_activity_playback/1"
    public static let maximumLifetimeMilliseconds: Int64 = 120_000
    public struct Playback: Codable, Equatable, Hashable, Sendable {
        public let itemID: String
        public let title: String
        public let artist: String
        public let positionMS: Int64
        public let durationMS: Int64
        public let isPlaying: Bool
        public let mood: DJConnectSessionMoodTheme?
        private enum CodingKeys: String, CodingKey {
            case itemID = "item_id", title, artist, positionMS = "position_ms", durationMS = "duration_ms", isPlaying = "is_playing", mood
        }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            var keys: Set<String> = ["item_id","title","artist","position_ms","duration_ms","is_playing"]
            if c.contains(.mood) {
                keys.insert("mood")
                mood = try c.decode(DJConnectSessionMoodTheme.self, forKey: .mood)
                guard mood != .brand else { throw DJConnectError.invalidResponse }
            } else { mood = nil }
            try DJConnectDirectActivityPlayback.requireKeys(decoder, keys)
            itemID = try c.decode(String.self, forKey: .itemID)
            title = try c.decode(String.self, forKey: .title); artist = try c.decode(String.self, forKey: .artist)
            positionMS = try c.decode(Int64.self, forKey: .positionMS)
            durationMS = try c.decode(Int64.self, forKey: .durationMS)
            isPlaying = try c.decode(Bool.self, forKey: .isPlaying)
            guard itemID.range(of: #"\A[a-f0-9]{24}\z"#, options: .regularExpression) != nil,
                  Self.safe(title), Self.safe(artist), (1...86_400_000).contains(durationMS),
                  (0...durationMS).contains(positionMS) else { throw DJConnectError.invalidResponse }
        }
        private static func safe(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count <= 256 && value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
                !value.unicodeScalars.contains {
                    [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
                }
        }
    }

    private let schema: String
    public let presentationID: String
    public let presentationGeneration: String
    public let revision: Int64
    public let observedAtMS: Int64
    public let expiresAtMS: Int64
    public let playback: Playback
    public let activityUpdateTimestamp: Int64?
    public var artworkRedrawTimestamp: Date {
        activityUpdateTimestamp.map { Date(timeIntervalSince1970: Double($0)) } ?? observedAt
    }
    public var observedAt: Date { Date(timeIntervalSince1970: Double(observedAtMS) / 1000) }
    public var expiresAt: Date { Date(timeIntervalSince1970: Double(expiresAtMS) / 1000) }
    private enum CodingKeys: String, CodingKey {
        case schema, presentationID = "presentation_id", presentationGeneration = "presentation_generation"
        case revision, observedAtMS = "source_observed_at_ms", expiresAtMS = "source_expires_at_ms", playback
        case activityUpdateTimestamp = "activity_update_timestamp"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var keys: Set<String> = ["schema","presentation_id","presentation_generation","revision",
                                 "source_observed_at_ms","source_expires_at_ms","playback"]
        if c.contains(.activityUpdateTimestamp) {
            keys.insert(CodingKeys.activityUpdateTimestamp.rawValue)
            activityUpdateTimestamp = try c.decode(Int64.self, forKey: .activityUpdateTimestamp)
        } else {
            activityUpdateTimestamp = nil
        }
        try Self.requireKeys(decoder, keys)
        schema = try c.decode(String.self, forKey: .schema)
        presentationID = try c.decode(String.self, forKey: .presentationID)
        presentationGeneration = try c.decode(String.self, forKey: .presentationGeneration)
        revision = try c.decode(Int64.self, forKey: .revision)
        observedAtMS = try c.decode(Int64.self, forKey: .observedAtMS)
        expiresAtMS = try c.decode(Int64.self, forKey: .expiresAtMS)
        playback = try c.decode(Playback.self, forKey: .playback)
        guard schema == Self.schema, UUID(uuidString: presentationID) != nil,
              UUID(uuidString: presentationGeneration) != nil,
              (1...9_007_199_254_740_991).contains(revision),
              (1...253_402_300_799_999).contains(observedAtMS),
              (1...253_402_300_799_999).contains(expiresAtMS),
              expiresAtMS > observedAtMS, expiresAtMS - observedAtMS <= Self.maximumLifetimeMilliseconds
        else { throw DJConnectError.invalidResponse }
        if let activityUpdateTimestamp {
            guard activityUpdateTimestamp >= observedAtMS / 1000,
                  activityUpdateTimestamp < expiresAtMS / 1000 else { throw DJConnectError.invalidResponse }
        }
    }

    private static func requireKeys(_ decoder: any Decoder, _ expected: Set<String>) throws {
        let c = try decoder.container(keyedBy: ObservationKey.self)
        guard Set(c.allKeys.map(\.stringValue)) == expected else { throw DJConnectError.invalidResponse }
    }

    /// The local affirmative ceiling AND this exact retained presentation are
    /// necessary. An APNs frame by itself cannot opt in or renew a read lease.
    public func render(for presentation: String, permission: DJConnectDirectActivityPlaybackPermission?,
        at now: Date, systemStale: Bool) -> Playback? {
        guard !systemStale, let permission, presentationID == presentation,
              permission.retains(self, at: now), observedAt <= now, now < expiresAt else { return nil }
        return playback
    }

    public var trackTimer: ClosedRange<Date>? {
        guard playback.isPlaying, playback.positionMS < playback.durationMS else { return nil }
        let start = observedAt.addingTimeInterval(-Double(playback.positionMS) / 1000)
        return start...start.addingTimeInterval(Double(playback.durationMS) / 1000)
    }
}

/// A renderer permission persisted only after the owning, current native
/// target returns the exact private-mode registration receipt. It is not a
/// user preference, Profile identifier, bearer, relay grant, or artwork cache.
public struct DJConnectDirectActivityPlaybackPermission: Codable, Equatable, Sendable {
    private static let key = "DJConnectDirectActivityPlaybackPermission.v1"
    private let presentationID: String
    private let presentationGeneration: String
    private let expiresAtMS: Int64

    public init?(presentationID: String, generation: String, receipt: DJConnectOrdinaryLiveActivityRegistration,
        at now: Date = Date()) {
        guard UUID(uuidString: presentationID) != nil, UUID(uuidString: generation) != nil,
              receipt.isCurrent(updateScope: .privateExistingActivityPlayback,
                                nowMilliseconds: Int64(now.timeIntervalSince1970 * 1000)) else { return nil }
        self.presentationID = presentationID; presentationGeneration = generation
        expiresAtMS = receipt.expiresAtMilliseconds
    }

    fileprivate func retains(_ frame: DJConnectDirectActivityPlayback, at now: Date) -> Bool {
        let nowMS = now.timeIntervalSince1970 * 1000
        return frame.presentationID == presentationID && frame.presentationGeneration == presentationGeneration &&
            nowMS < Double(expiresAtMS) && frame.expiresAtMS <= expiresAtMS
    }

    public static func load(from shared: UserDefaults, at now: Date = Date()) -> Self? {
        guard let data = shared.data(forKey: key), data.count <= 512,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              UUID(uuidString: value.presentationID) != nil, UUID(uuidString: value.presentationGeneration) != nil,
              now.timeIntervalSince1970 * 1000 < Double(value.expiresAtMS) else { return nil }
        return value
    }

    /// Negative-only cleanup for the one already admitted presentation. A
    /// relaunched host may retire it; it cannot adopt or write it.
    public static func withdraw(in shared: UserDefaults) -> String? {
        let presentation = load(from: shared)?.presentationID
        replace(nil, in: shared)
        return presentation
    }

    public static func replace(_ value: Self?, in shared: UserDefaults) {
        shared.removeObject(forKey: DJConnectActivityPlaybackCover.key)
        if let value, let data = try? JSONEncoder().encode(value) { shared.set(data, forKey: key) }
        else { shared.removeObject(forKey: key) }
    }
}

/// Passive surfaces carry neutral runtime status and closed UI styling until
/// an independently qualified passive grant supplies explicit rich content. Owner Moments and
/// authenticated no-store artwork must never be copied into this store.
public struct DJConnectSessionSurfaceSnapshot: Codable, Equatable, Hashable, Sendable {
    public static let storageKey = "DJConnectSessionSurfaceSnapshot.v1"
    public static let widgetKind = "DJConnectSessionWidget"
    public static let maximumLifetime: TimeInterval = 120
    public let observedAt: Date
    public let expiresAt: Date
    /// Optional for existing caches. This is a renderer-only palette token;
    /// it never grants permission to export Moment/artwork or generated copy.
    public let theme: DJConnectSessionMoodTheme?
    public let rich: DJConnectPassiveActivityContent?
    public let playbackObservation: DJConnectSessionPlaybackObservation?
    public let directActivityPlayback: DJConnectDirectActivityPlayback?
    /// Negative-only privacy latch. It cannot establish an OS choice, native
    /// target, original grant or publication authority.
    public static let statusPrivacyLatchKey = "DJConnectSessionSurfaceSnapshot.suppressPrivateFallback.v1"

    public init(observedAt: Date, theme: DJConnectSessionMoodTheme? = nil, rich: DJConnectPassiveActivityContent? = nil) {
        self.observedAt = observedAt
        self.expiresAt = min(observedAt.addingTimeInterval(Self.maximumLifetime), rich?.expiresAt ?? .distantFuture)
        self.theme = theme
        self.rich = rich
        playbackObservation = nil; directActivityPlayback = nil
    }

    init(playbackObservation: DJConnectSessionPlaybackObservation) {
        self.playbackObservation = playbackObservation; directActivityPlayback = nil
        observedAt = playbackObservation.observedAt; expiresAt = observedAt
        theme = nil; rich = nil // No invented field/window expiry or private fallback.
    }
    private init(directActivityPlayback: DJConnectDirectActivityPlayback) {
        self.directActivityPlayback = directActivityPlayback
        observedAt = directActivityPlayback.observedAt; expiresAt = directActivityPlayback.expiresAt
        theme = nil; rich = nil; playbackObservation = nil
    }
    private enum CodingKeys: String, CodingKey { case observedAt, expiresAt, theme, rich }
    private init(decodedObservedAt: Date, decodedExpiresAt: Date,
        theme: DJConnectSessionMoodTheme?, rich: DJConnectPassiveActivityContent?) {
        observedAt = decodedObservedAt; expiresAt = decodedExpiresAt
        self.theme = theme; self.rich = rich; playbackObservation = nil; directActivityPlayback = nil
    }
    public init(from decoder: any Decoder) throws {
        let probe = try decoder.container(keyedBy: ObservationKey.self)
        let keys = Set(probe.allKeys.map(\.stringValue))
        if keys.contains("schema") || keys.contains("playback") || keys.contains("source_observed_at_ms") {
            self.init(directActivityPlayback: try DJConnectDirectActivityPlayback(from: decoder))
            return
        }
        if keys.contains("playback_state") || keys.contains("observed_at_ms") {
            self.init(playbackObservation: try DJConnectSessionPlaybackObservation(from: decoder))
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(decodedObservedAt: try c.decode(Date.self, forKey: .observedAt),
            decodedExpiresAt: try c.decode(Date.self, forKey: .expiresAt),
            theme: try c.decodeIfPresent(DJConnectSessionMoodTheme.self, forKey: .theme),
            rich: try c.decodeIfPresent(DJConnectPassiveActivityContent.self, forKey: .rich))
    }
    public func encode(to encoder: any Encoder) throws {
        if let directActivityPlayback { try directActivityPlayback.encode(to: encoder); return }
        if let playbackObservation { try playbackObservation.encode(to: encoder); return }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(observedAt, forKey: .observedAt); try c.encode(expiresAt, forKey: .expiresAt)
        try c.encodeIfPresent(theme, forKey: .theme); try c.encodeIfPresent(rich, forKey: .rich)
    }
    /// Content-free freshness cannot authorize artwork, playback commands, or
    /// reopening an earlier private frame across this ActivityKit replacement.
    public func neutralActivityFreshness(at now: Date, systemStale: Bool) -> Date? {
        guard !systemStale, theme == nil, rich == nil, playbackObservation == nil, directActivityPlayback == nil,
              expiresAt > observedAt, expiresAt.timeIntervalSince(observedAt) <= Self.maximumLifetime,
              isCurrent(at: now) else { return nil }
        return observedAt
    }

    /// Local expiry must not end an exact owned Activity over a newer neutral
    /// status. This compares diagnostics data only; the app must independently
    /// prove current registration and native ownership before preserving it.
    public func hasNewerNeutralActivityStatus(than priorObservation: Date, at now: Date,
                                              systemStale: Bool) -> Bool {
        guard let status = neutralActivityFreshness(at: now, systemStale: systemStale) else { return false }
        return priorObservation < status
    }

    public static func privateCacheFallbackSuppressed(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: statusPrivacyLatchKey)
    }
    public static func suppressPrivateCacheFallback(in defaults: UserDefaults) {
        defaults.set(true, forKey: statusPrivacyLatchKey)
    }

    /// A field downgrade cannot extend the original aggregate observation or
    /// expiry. Internal local-v2 data assembly; never original permission.
    init(preserving original: Self, replacingRich rich: DJConnectPassiveActivityContent) {
        observedAt = original.observedAt; expiresAt = original.expiresAt
        let permitsRich = original.playbackObservation == nil && original.directActivityPlayback == nil
        theme = permitsRich ? original.theme : nil
        self.rich = permitsRich ? rich : nil
        playbackObservation = original.playbackObservation; directActivityPlayback = original.directActivityPlayback
    }

    public static func observe(runtimeState: String?, authorized: Bool, isDemo: Bool,
                               confirmedMood: String? = nil, at now: Date) -> Self? {
        guard runtimeState == "active", authorized, !isDemo else { return nil }
        // Deliberately independent of playback: pause/wait retains the Session.
        return Self(observedAt: now, theme: confirmedMood.map { DJConnectSessionMoodTheme(sessionMood: $0) })
    }

    public func renderingTheme(at now: Date) -> DJConnectSessionMoodTheme {
        isCurrent(at: now) ? (theme ?? .brand) : .brand
    }

    /// A separately confirmed Session palette outranks an older rich-content
    /// cache. Neither source extends the other's original lifetime.
    public static func widgetTheme(confirmedSession: Self?, passiveMood: String?,
                                   fallback: DJConnectSessionMoodTheme, at now: Date) -> DJConnectSessionMoodTheme {
        if confirmedSession?.playbackObservation != nil { return .brand }
        if let confirmedSession, confirmedSession.isCurrent(at: now), let theme = confirmedSession.theme { return theme }
        return passiveMood.map { DJConnectSessionMoodTheme(sessionMood: $0) } ?? fallback
    }

    public static func needsWidgetReload(current: Self?, previous: Self?, lastReloadAt: Date?, at now: Date) -> Bool {
        if current?.playbackObservation != previous?.playbackObservation { return true }
        if (current == nil) != (previous == nil) || current?.theme != previous?.theme { return true }
        guard current != nil else { return false }
        guard let lastReloadAt else { return true }
        // Reload cadence is independent of fresh observations written to cache.
        return now.timeIntervalSince(lastReloadAt) >= 60
    }

    public func isCurrent(at now: Date) -> Bool {
        if rich?.directFrameID != nil || rich?.directRenderDeadlines != nil {
            guard rich?.directRenderDeadlines?.isCurrent(.frame) == true else { return false }
        }
        return observedAt <= now && expiresAt > now && expiresAt > observedAt
            && expiresAt.timeIntervalSince(observedAt) <= Self.maximumLifetime
    }

    /// Rich fields may expire earlier than the independently observed Session.
    /// Removing them preserves its original observation, never a sliding lease.
    public func neutral(at now: Date) -> Self? {
        if directActivityPlayback != nil { return nil }
        if playbackObservation != nil { return self }
        let value = Self(observedAt: observedAt, theme: theme)
        return value.isCurrent(at: now) ? value : nil
    }

    public static func load(from defaults: UserDefaults, at now: Date = Date()) -> Self? {
        guard let data = defaults.data(forKey: storageKey),
              let snapshot = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        if snapshot.directActivityPlayback != nil { return nil } // Never admit APNs playback to WidgetKit cache.
        if snapshot.playbackObservation != nil { return snapshot } // Accepted stale OS observation DATA only.
        guard !privateCacheFallbackSuppressed(in: defaults), snapshot.isCurrent(at: now) else { return nil }
        return snapshot
    }

    @discardableResult
    public static func replace(_ snapshot: Self?, in defaults: UserDefaults) throws -> Bool {
        try replace(snapshot, in: defaults, now: { Date() }, uptime: { ProcessInfo.processInfo.systemUptime })
    }
    @discardableResult
    static func replace(_ snapshot: Self?, in defaults: UserDefaults,
                        now: () -> Date, uptime: () -> TimeInterval) throws -> Bool {
        guard snapshot?.playbackObservation == nil, snapshot?.directActivityPlayback == nil, !privateCacheFallbackSuppressed(in: defaults) else {
            throw DJConnectError.invalidResponse // DATA/legacy work cannot replace the owned status projection.
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try snapshot.map { try encoder.encode($0) }
        var changed = defaults.data(forKey: storageKey) != encoded
        // Only retired transient rendering caches; never chat/history/settings.
        for key in [DJConnectNowPlayingWidgetSnapshot.storageKey, DJConnectQueueWidgetSnapshot.storageKey,
                    DJConnectTrackInsightWidgetSnapshot.storageKey, DJConnectAskDJWidgetSnapshot.storageKey,
                    DJConnectPlaylistsWidgetSnapshot.storageKey] {
            if defaults.object(forKey: key) != nil { changed = true; defaults.removeObject(forKey: key) }
        }
        if changed {
            if let encoded, let snapshot {
                let invocationDate = now(), invocationUptime = uptime()
                guard !Task.isCancelled, snapshot.isCurrent(at: invocationDate) else { throw DJConnectError.invalidResponse }
                if let rich = snapshot.rich {
                    guard rich.isCurrent(at: invocationDate, uptime: invocationUptime),
                          rich.contribution == nil || rich.currentContribution(at: invocationDate, uptime: invocationUptime) != nil,
                          rich.nowPlaying == nil || rich.currentPlayback(at: invocationDate, uptime: invocationUptime) != nil else { throw DJConnectError.invalidResponse }
                }
                defaults.set(encoded, forKey: storageKey)
            }
            else { defaults.removeObject(forKey: storageKey) }
        }
        return changed
    }
}

#if os(iOS) && canImport(ActivityKit)
@available(iOS 16.1, *)
public struct DJConnectSessionLiveActivityAttributes: ActivityAttributes, Sendable {
    public typealias ContentState = DJConnectSessionSurfaceSnapshot
    // Random local runtime identity, never a Profile/session credential or text.
    public let presentationID: String
    public init(presentationID: String) { self.presentationID = presentationID }
}
#endif


/// Device-private presentation bookkeeping, never the App Group projection.
/// Keeping the random ID stable lets ActivityKit dismissal survive app restart.
public enum DJConnectSessionSurfacePresentation {
    /// Presentation identity only; foreground owner/session authorization must
    /// be checked independently before any command is sent.
    public static func matches(_ presentationID: String, sessionID: String, in defaults: UserDefaults) -> Bool {
        UUID(uuidString: presentationID) != nil && !sessionID.isEmpty &&
            defaults.string(forKey: "DJConnectSessionSurface.localBinding") == sessionID &&
            defaults.string(forKey: "DJConnectSessionSurface.localPresentation") == presentationID
    }
    // Separate request/build and exact-instance dismissal markers distinguish
    // OS retirement from a user action. No content or authorization is migrated.
    public static let requestedKey = "DJConnectSessionSurface.requested.v2"
    private static let requestedBuildKey = "DJConnectSessionSurface.requestedBuild.v2"
    private static let requestedActivityKey = "DJConnectSessionSurface.requestedActivity.v3"
    private static let dismissedKey = "DJConnectSessionSurface.dismissed.v3"
    /// Exact local presentation bookkeeping only, never server authorization.
    /// UI must additionally obtain the token from the current native Activity.
    public static func ownsPushToken(presentationID: String, activityID: String, in defaults: UserDefaults) -> Bool {
        defaults.string(forKey: "DJConnectSessionSurface.localPresentation") == presentationID &&
            defaults.string(forKey: requestedKey) == presentationID &&
            defaults.string(forKey: requestedActivityKey) == activityID &&
            defaults.string(forKey: dismissedKey) != presentationID
    }
    public static func canRequest(_ presentationID: String, build: String, in defaults: UserDefaults) -> Bool {
        guard defaults.string(forKey: dismissedKey) != presentationID else { return false }
        return defaults.string(forKey: requestedKey) != presentationID || defaults.string(forKey: requestedBuildKey) != build
    }
    public static func requested(_ presentationID: String, build: String, activityID: String? = nil, in defaults: UserDefaults) {
        defaults.set(presentationID, forKey: requestedKey)
        defaults.set(build, forKey: requestedBuildKey)
        defaults.set(activityID, forKey: requestedActivityKey)
    }
    public static func userDismissed(_ presentationID: String, activityID: String? = nil, in defaults: UserDefaults) {
        guard defaults.string(forKey: requestedKey) == presentationID,
              activityID == nil || defaults.string(forKey: requestedActivityKey) == activityID else { return }
        defaults.set(presentationID, forKey: dismissedKey)
    }
    public static func observedSystemEnd(_ presentationID: String, activityID: String, in defaults: UserDefaults) {
        guard ownsPushToken(presentationID: presentationID, activityID: activityID, in: defaults) else { return }
        applicationEnded(presentationID, wasDismissed: false, activityID: activityID, in: defaults)
    }
    public static func applicationEnded(_ presentationID: String, wasDismissed: Bool, activityID: String? = nil, in defaults: UserDefaults) {
        if wasDismissed { userDismissed(presentationID, activityID: activityID, in: defaults) }
        guard activityID == nil || defaults.string(forKey: requestedActivityKey) == activityID else { return }
        guard !wasDismissed, defaults.string(forKey: requestedKey) == presentationID else { return }
        defaults.removeObject(forKey: requestedKey)
        defaults.removeObject(forKey: requestedBuildKey)
        defaults.removeObject(forKey: requestedActivityKey)
    }
    public static func identity(for sessionID: String, in deviceDefaults: UserDefaults) -> String {
        let bindingKey = "DJConnectSessionSurface.localBinding"
        let identityKey = "DJConnectSessionSurface.localPresentation"
        if deviceDefaults.string(forKey: bindingKey) == sessionID,
           let existing = deviceDefaults.string(forKey: identityKey), UUID(uuidString: existing) != nil { return existing }
        let identity = UUID().uuidString
        deviceDefaults.set(sessionID, forKey: bindingKey)
        deviceDefaults.set(identity, forKey: identityKey)
        return identity
    }
    public static func end(in deviceDefaults: UserDefaults) {
        deviceDefaults.removeObject(forKey: "DJConnectSessionSurface.localBinding")
        deviceDefaults.removeObject(forKey: "DJConnectSessionSurface.localPresentation")
    }
}

/// Registered only by the owning app process. The extension never receives
/// paired credentials or permission to turn passive snapshots into commands.
@MainActor public enum DJConnectSessionPlaybackIntentBridge {
    public static var nextTrack: (@MainActor (String) async -> Bool)?
}

/// Installation-local delivery plumbing only, separate from ordinary app APNs.
/// This pending token is not server registration and grants no content authority.
public struct DJConnectWidgetPushToken: Codable, Equatable, Sendable {
    public static let storageKey = "DJConnectWidgetPushToken.pending.v1"
    public let token: Data
    public let extensionBundleID: String
    public let widgetKinds: [String]
    public let observedAt: Date
    public let signedEnvironment: DJConnectPushEnvironment?

    public init?(token: Data, extensionBundleID: String, widgetKinds: [String],
                 at now: Date = Date(), signedEnvironment: DJConnectPushEnvironment? = nil) {
        guard !token.isEmpty, token.count <= 4096,
              ["dev.djconnect.mac.track-insight-widget", "dev.djconnect.ios.track-insight-widget"].contains(extensionBundleID),
              widgetKinds.contains(DJConnectSessionSurfaceSnapshot.widgetKind) else { return nil }
        self.token = token; self.extensionBundleID = extensionBundleID
        self.widgetKinds = [DJConnectSessionSurfaceSnapshot.widgetKind]; observedAt = now
        self.signedEnvironment = signedEnvironment
    }
    public func environment(matching currentToken: Data, extensionBundleID: String) -> DJConnectPushEnvironment? {
        guard token == currentToken, self.extensionBundleID == extensionBundleID else { return nil }
        return signedEnvironment
    }
    /// The callback may lag behind WidgetCenter, but it cannot override
    /// the copy of the widget embedded and signed in the active app.
    public static func reconcileEnvironment(embedded: DJConnectPushEnvironment?,
                                            callback: DJConnectPushEnvironment?) -> DJConnectPushEnvironment? {
        guard let embedded, callback == nil || callback == embedded else { return nil }
        return embedded
    }
    public static func replace(_ value: Self?, in defaults: UserDefaults) throws {
        if let value { defaults.set(try JSONEncoder().encode(value), forKey: storageKey) }
        else { defaults.removeObject(forKey: storageKey) }
    }
    public static func load(from defaults: UserDefaults) -> Self? {
        guard let data = defaults.data(forKey: storageKey), data.count <= 8192,
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        return Self(token: value.token, extensionBundleID: value.extensionBundleID,
                    widgetKinds: value.widgetKinds, at: value.observedAt, signedEnvironment: value.signedEnvironment)
    }
}

/// Watch extension-local delivery candidate. It grants neither enrollment nor a
/// background read; it cannot be loaded as an iPhone widget token.
/// Separate backward-compatible cached presentation from canonical push placement.
public struct DJConnectWatchWidgetPlacement: Equatable, Sendable {
    private static let migrationKinds: Set<String> = [
        "DJConnectNowPlayingComplication", "DJConnectQueueComplication",
        "DJConnectPlaylistsComplication", "DJConnectTrackInsightComplication",
        "DJConnectAskDJComplication",
    ]
    /// All rectangular session timelines supplied by the same Watch extension.
    public static let sessionTimelineKinds = [DJConnectWatchWidgetPushToken.widgetKind] + migrationKinds.sorted()

    public let canonical: Bool
    public let passive: Bool

    /// Caller supplies accessoryRectangular configurations only.
    public init(rectangularKinds: [String]) {
        let kinds = Set(rectangularKinds)
        canonical = kinds.contains(DJConnectWatchWidgetPushToken.widgetKind)
        passive = canonical || !Self.migrationKinds.isDisjoint(with: kinds)
    }
}

public struct DJConnectWatchWidgetPushToken: Codable, Equatable, Sendable {
    public static let storageKey = "DJConnectWatchWidgetPushToken.pending.v1"
    public static let extensionBundleID = "dev.djconnect.ios.watch.complications"
    public static let widgetKind = "DJConnectComplication"
    public let token: Data
    public let observedAt: Date
    public let signedEnvironment: DJConnectPushEnvironment?
    public init?(token: Data, extensionBundleID: String, widgetKinds: [String], at now: Date = Date(),
                 signedEnvironment: DJConnectPushEnvironment? = nil) {
        guard (16...2048).contains(token.count), extensionBundleID == Self.extensionBundleID,
              widgetKinds.contains(Self.widgetKind) else { return nil }
        self.token = token; observedAt = now; self.signedEnvironment = signedEnvironment
    }
    public static func replace(_ value: Self?, in defaults: UserDefaults) throws {
        if let value { defaults.set(try JSONEncoder().encode(value), forKey: storageKey) }
        else { defaults.removeObject(forKey: storageKey) }
    }
    public static func load(from defaults: UserDefaults) -> Self? {
        guard let data = defaults.data(forKey: storageKey), data.count <= 4096,
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        return Self(token: value.token, extensionBundleID: extensionBundleID,
                    widgetKinds: [widgetKind], at: value.observedAt, signedEnvironment: value.signedEnvironment)
    }

    /// Ignore stale or unattested entries without rewriting the extension-local store.
    public static func load(from defaults: UserDefaults, matching environment: DJConnectPushEnvironment) -> Self? {
        guard let value = load(from: defaults), value.signedEnvironment == environment else { return nil }
        return value
    }

    /// Prefer a newly arrived matching callback. Do not relabel identical bytes
    /// already seen via a stale or unsigned callback as a new framework token.
    public static func registrationCandidate(from defaults: UserDefaults,
        matching environment: DJConnectPushEnvironment, framework: Self?) -> (token: Self, fromCallback: Bool)? {
        let callback = load(from: defaults)
        if let callback, callback.signedEnvironment == environment { return (callback, true) }
        guard let framework, framework.signedEnvironment == environment,
              callback?.token != framework.token else { return nil }
        return (framework, false)
    }

    /// Reconcile the current Watch inventory with a callback that may have arrived
    /// during the framework read. A pre-existing matching callback is not proof
    /// that its bytes are still installed.
    public static func currentInventoryCandidate(
        matching environment: DJConnectPushEnvironment, framework: Self?,
        callbackBeforeRead: Self?, callbackAfterRead: Self?
    ) -> (token: Self, requiredCallback: Self?)? {
        guard let framework, framework.signedEnvironment == environment else { return nil }
        if let latest = callbackAfterRead, latest.token == framework.token,
           latest.signedEnvironment != environment { return nil }
        if callbackBeforeRead?.token == framework.token,
           callbackBeforeRead?.signedEnvironment != environment,
           !(callbackAfterRead?.token == framework.token && callbackAfterRead?.signedEnvironment == environment) {
            return nil
        }
        if callbackAfterRead != callbackBeforeRead {
            guard let latest = callbackAfterRead, latest.signedEnvironment == environment else { return nil }
            return (latest, latest)
        }
        return (framework, callbackAfterRead)
    }

    /// Keep a framework token valid while the pre-read callback is unchanged,
    /// or if its own matching callback arrives; any other rotation is new work.
    public func matchesInventorySelection(in defaults: UserDefaults, requiredCallback: Self?) -> Bool {
        guard let signedEnvironment else { return false }
        let latest = Self.load(from: defaults)
        if latest == requiredCallback { return true }
        return latest?.token == token && latest?.signedEnvironment == signedEnvironment
    }

    /// The matching callback also fences any later async work. If it carried
    /// the original candidate, its disappearance invalidates that candidate.
    public func matchesCurrentCallback(in defaults: UserDefaults, fromCallback: Bool) -> Bool {
        guard let signedEnvironment else { return false }
        if let latest = Self.load(from: defaults) {
            if latest.signedEnvironment == signedEnvironment { return latest.token == token }
            if latest.token == token { return false }
        }
        return !fromCallback
    }
}

/// ActivityKit delivery token for an already admitted local presentation.
/// Separate from widget/app tokens. Pending plumbing grants no server authority.
public struct DJConnectActivityPushToken: Codable, Equatable, Sendable {
    public static let storageKey = "DJConnectActivityPushToken.pending.v1"
    public let token: Data
    public let activityID: String
    public let presentationID: String
    public let observedAt: Date
    public init?(token: Data, activityID: String, presentationID: String, at now: Date = Date()) {
        guard !token.isEmpty, token.count <= 4096,
              !activityID.isEmpty, activityID.utf8.count <= 256,
              !presentationID.isEmpty, presentationID.utf8.count <= 256 else { return nil }
        self.token = token; self.activityID = activityID; self.presentationID = presentationID; observedAt = now
    }
    /// Re-observing the same ActivityKit token does not change its target.
    public func matchesDeliveryTarget(_ other: Self) -> Bool {
        activityID == other.activityID && presentationID == other.presentationID && token == other.token
    }

    public static func replace(_ value: Self?, in defaults: UserDefaults) throws {
        if let value { defaults.set(try JSONEncoder().encode(value), forKey: storageKey) }
        else { defaults.removeObject(forKey: storageKey) }
    }
    @discardableResult
    public static func recordIfCurrent(_ value: Self, in defaults: UserDefaults) throws -> Bool {
        // An old Activity's asynchronous token stream may still yield after its
        // replacement starts. It must neither overwrite that target nor revive
        // an ended/dismissed presentation. This is local custody, not a grant.
        guard DJConnectSessionSurfacePresentation.ownsPushToken(
            presentationID: value.presentationID, activityID: value.activityID, in: defaults) else { return false }
        try replace(value, in: defaults)
        return true
    }
    public static func load(from defaults: UserDefaults) -> Self? {
        guard let data = defaults.data(forKey: storageKey), data.count <= 8192,
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        return Self(token: value.token, activityID: value.activityID, presentationID: value.presentationID, at: value.observedAt)
    }
    public static func withdraw(activityID: String, in defaults: UserDefaults) {
        guard load(from: defaults)?.activityID == activityID else { return }
        defaults.removeObject(forKey: storageKey)
    }
}

/// Only the original iPhone host obtains bytes. The extension cannot renew their lease.
public struct DJConnectActivityPlaybackCover: Codable, Sendable {
    fileprivate static let key = "DJConnectActivityPlaybackCover.v1"
    private let presentation, generation, item: String
    private let revision, expiry: Int64
    private let received: Date
    private let uptime: TimeInterval
    private let bytes: Data

    static func request(_ frame: DJConnectDirectActivityPlayback, activity: String, operation: String) -> [String: DirectRichWireJSON] {
        ["contract_version": .integer(1), "activity_id": .string(activity), "registration_operation_id": .string(operation),
         "presentation_id": .string(frame.presentationID), "presentation_generation": .string(frame.presentationGeneration),
         "revision": .integer(frame.revision), "item_id": .string(frame.playback.itemID)]
    }

    init(reply: Data, frame: DJConnectDirectActivityPlayback, activity: String, operation: String, now: Date) throws {
        guard var fields = try DirectRichWireJSON.parse(reply, maximumBytes: 350_000).object,
              case .string(let encoded)? = fields.removeValue(forKey: "image_b64"),
              case .string(let mime)? = fields.removeValue(forKey: "mime_type"),
              case .string(let digest)? = fields.removeValue(forKey: "bytes_sha256"),
              case .integer(let width)? = fields.removeValue(forKey: "width"),
              case .integer(let height)? = fields.removeValue(forKey: "height"),
              case .integer(let end)? = fields.removeValue(forKey: "expires_at_ms"),
              fields == Self.request(frame, activity: activity, operation: operation),
              frame.observedAt <= now, now.timeIntervalSince1970 * 1000 < Double(end), end <= frame.expiresAtMS,
              let data = Data(base64Encoded: encoded), data.base64EncodedString() == encoded,
              let w = Int(exactly: width), let h = Int(exactly: height) else { throw DJConnectError.invalidResponse }
        bytes = try DirectRichOriginalArtwork.validate(data, matching: .init(sha256: digest,
            byteLength: data.count, mimeType: mime, width: w, height: h)).bytes
        received = now
        uptime = ProcessInfo.processInfo.systemUptime
        presentation = frame.presentationID
        generation = frame.presentationGeneration
        revision = frame.revision
        item = frame.playback.itemID
        expiry = end
    }

    private func matches(_ frame: DJConnectDirectActivityPlayback, in shared: UserDefaults, at now: Date) -> Bool {
        let age = ProcessInfo.processInfo.systemUptime - uptime
        return age >= 0 && received <= now && max(now, received.addingTimeInterval(age)).timeIntervalSince1970 * 1000 < Double(expiry)
            && generation == frame.presentationGeneration && revision == frame.revision && item == frame.playback.itemID
            && expiry <= frame.expiresAtMS && frame.render(for: presentation,
                permission: .load(from: shared, at: now), at: now, systemStale: false) != nil
    }

    public func store(for frame: DJConnectDirectActivityPlayback, in shared: UserDefaults, at now: Date) throws {
        guard matches(frame, in: shared, at: now) else { throw CancellationError() }
        shared.set(try PropertyListEncoder().encode(self), forKey: Self.key)
    }

    private static func current(for frame: DJConnectDirectActivityPlayback, in shared: UserDefaults, at now: Date) -> Self? {
        guard let data = shared.data(forKey: key), data.count <= 270_000,
              let value = try? PropertyListDecoder().decode(Self.self, from: data),
              value.matches(frame, in: shared, at: now) else { return nil }
        return value
    }

    public static func image(for frame: DJConnectDirectActivityPlayback, in shared: UserDefaults, at now: Date) -> Data? {
        current(for: frame, in: shared, at: now)?.bytes
    }

    /// A separately registered wake may refer to a replacement capture of the same item.
    /// A short-lived cached image must not suppress the new authorized read.
    public static func needsRead(for frame: DJConnectDirectActivityPlayback, in shared: UserDefaults,
                                 at now: Date, registeredWake: Bool) -> Bool {
        guard let stored = current(for: frame, in: shared, at: now) else { return true }
        return registeredWake && stored.expiry < frame.expiresAtMS
    }
}
