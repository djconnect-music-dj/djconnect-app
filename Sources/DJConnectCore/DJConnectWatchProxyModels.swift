import Darwin
import Foundation

public struct DJConnectWatchProxyDJResponseRequest: Codable, Sendable {
    public var text: String?
    public var djText: String?
    public var audioURL: String?
    public var audioType: String?

    public init(text: String? = nil, djText: String? = nil, audioURL: String? = nil, audioType: String? = nil) {
        self.text = text
        self.djText = djText
        self.audioURL = audioURL
        self.audioType = audioType
    }

    enum CodingKeys: String, CodingKey {
        case text
        case djText = "dj_text"
        case audioURL = "audio_url"
        case audioType = "audio_type"
    }
}

/// The Watch's independently chosen visible notification channels for one pairing.
public struct DJConnectWatchVisiblePushChoice: Codable, Equatable, Sendable {
    private static let key = "DJConnectWatchVisiblePushChoice.v2"
    private let scope: String
    public private(set) var askDJ = false
    public private(set) var moments = false
    private var activeID: String?
    private var revokedID: String?
    private var revokedCategories: Set<String>?
    private var canReplace = false

    public init(scope: String) {
        self.scope = scope
    }

    public static func load(from defaults: UserDefaults, scope: String) -> Self {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode(Self.self, from: data),
              stored.scope == scope else { return Self(scope: scope) }
        return stored
    }

    public func save(in defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }

    public static func clear(in defaults: UserDefaults) {
        defaults.removeObject(forKey: key)
    }

    public var allowsRegistration: Bool { revokedID == nil || canReplace }
    public var replacingRevokedID: String? { canReplace ? revokedID : nil }

    public mutating func choose(askDJ: Bool, moments: Bool) {
        if let revokedCategories {
            canReplace = (askDJ && revokedCategories.contains("ask_dj") && (!self.askDJ || canReplace))
                || (moments && revokedCategories.contains("dj_moments_v1") && (!self.moments || canReplace))
        }
        self.askDJ = askDJ
        self.moments = moments
    }

    /// The caller checks the paired device, token and current task before applying a readback.
    @discardableResult public mutating func observeRevocation(id: String, categories: [String]) -> Bool {
        let categoriesSet = Set(categories)
        guard Self.validID(id), revokedID != id, activeID == nil || activeID == id,
              !categories.isEmpty, categories.count == categoriesSet.count,
              categoriesSet.isSubset(of: ["ask_dj", "dj_moments_v1"]) else { return false }
        revokedID = id
        revokedCategories = categoriesSet
        canReplace = false
        if categoriesSet.contains("ask_dj") { askDJ = false }
        if categoriesSet.contains("dj_moments_v1") { moments = false }
        return true
    }

    /// A success flag or bare response cannot confirm replacement of a revoked recipient.
    @discardableResult public mutating func confirmRegistration(_ confirmed: Bool?, id: String?) -> Bool {
        guard confirmed == true else { return false }
        guard let id else { return revokedID == nil }
        guard Self.validID(id), allowsRegistration, id != revokedID else { return false }
        activeID = id
        revokedID = nil
        revokedCategories = nil
        canReplace = false
        return true
    }

    private static func validID(_ value: String) -> Bool {
        (1...160).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}

/// Own paired-watch purpose. This is never an iPhone widget projection or grant.
/// Installation-local UI choice only, never a server grant or bearer.
public struct DJConnectWatchWidgetConsent: Codable, Equatable, Sendable {
    public static let storageKey = "DJConnectOwnWatchWidgetConsent.v1"
    public let owner: String
    public let binding: String
    public let pairing: String
    public let purpose: String
    public init(owner: String, binding: String, pairing: String) {
        self.owner = owner; self.binding = binding; self.pairing = pairing
        purpose = "paired_watch_widget_v1:track_cover_locked_display"
    }
    public func matches(owner: String, binding: String, pairing: String) -> Bool {
        !owner.isEmpty && !binding.isEmpty && !pairing.isEmpty && self.owner == owner &&
            self.binding == binding && self.pairing == pairing &&
            purpose == "paired_watch_widget_v1:track_cover_locked_display"
    }

    /// The foreground observation fences pixels. A mood change alone does
    /// not replace the independently authorized Watch grant or its lifetime.
    public struct Observation: Equatable, Sendable {
        public let owner: String
        public let binding: String
        public let pairing: String
        public let session: String
        public let moodRevision: Int?

        public init(owner: String, binding: String, pairing: String, session: String, moodRevision: Int?) {
            self.owner = owner
            self.binding = binding
            self.pairing = pairing
            self.session = session
            self.moodRevision = moodRevision
        }

        public func sharesGrantScope(with previous: Self?) -> Bool {
            guard let previous else { return false }
            return owner == previous.owner && binding == previous.binding &&
                pairing == previous.pairing && session == previous.session
        }

        public enum Change: Equatable, Sendable { case replaceScope, refreshMood, unchanged, stale }

        public func change(from previous: Self?) -> Change {
            guard sharesGrantScope(with: previous) else { return .replaceScope }
            if previous?.moodRevision == moodRevision { return .unchanged }
            guard let moodRevision, moodRevision > (previous?.moodRevision ?? -1) else { return .stale }
            return .refreshMood
        }

        public func acceptsFrame(mood: Int, sequence: Int, previousSequence: Int?) -> Bool {
            (moodRevision == nil || mood == moodRevision) && sequence >= (previousSequence ?? 0)
        }
    }

    /// Local intent awaiting the Watch's own authoritative Core revision.
    public struct PushChoice: Codable, Sendable {
        public let pairing: String
        public let enabled: Bool
        public let operationID: UUID
        public var expectedRevision: Int64?
        public var confirmed: Bool?
        public var superseded: Bool?
        public var revoked: Bool?
        public var followsWithdrawal: UUID?
        public let canBindConsentEpoch: Bool?
        public var expectedConsentEpoch: String?
        public var confirmedConsentEpoch: String?
        public var consentEpochSuperseded: Bool?

        public init(pairing: String, enabled: Bool, operationID: UUID = UUID(),
                    expectedRevision: Int64? = nil, revoked: Bool? = nil, followsWithdrawal: UUID? = nil,
                    canBindConsentEpoch: Bool? = nil, expectedConsentEpoch: String? = nil) {
            self.pairing = pairing; self.enabled = enabled; self.operationID = operationID
            self.expectedRevision = expectedRevision; self.revoked = revoked
            self.followsWithdrawal = followsWithdrawal; self.canBindConsentEpoch = canBindConsentEpoch
            self.expectedConsentEpoch = expectedConsentEpoch
        }

        public mutating func pinActiveConsentEpoch(_ epoch: String, revision: Int64) -> Bool {
            guard canBindConsentEpoch == true, consentEpochSuperseded != true,
                  expectedConsentEpoch == epoch || (expectedConsentEpoch == nil && expectedRevision == nil) else { return false }
            expectedConsentEpoch = epoch
            expectedRevision = expectedRevision ?? revision
            return true
        }

        public func renewal(afterRevokedWithdrawal withdrawal: Self, displayEnabled: Bool, retiredEpoch: String? = nil) -> Self? {
            guard displayEnabled, !withdrawal.enabled, enabled, pairing == withdrawal.pairing,
                  operationID != withdrawal.operationID, followsWithdrawal == withdrawal.operationID,
                  confirmed != true, superseded != true, expectedRevision == nil else { return nil }
            var renewal = self
            renewal.expectedRevision = 0
            renewal.revoked = true
            renewal.expectedConsentEpoch = retiredEpoch
            return renewal
        }

        public var firstKeyRenewalOperationID: UUID? {
            enabled && expectedRevision == 0 && revoked == true ? operationID : nil
        }
    }
}

public struct DJConnectWatchWidgetProjection: Codable, Equatable, Sendable {
    public struct Track: Codable, Equatable, Sendable {
        public let item_id: String
        public let subject_uri: String
        public let track: String
        public let observed_at: String
        public let expires_at: String
        public let source_url: String
        public let attribution: [String: String]
        public let usage_basis: String
        enum CodingKeys: String, CodingKey { case item_id, subject_uri, track, observed_at, expires_at, source_url, attribution, usage_basis }
        public init(from decoder: Decoder) throws {
            try self.init(from: decoder, includesDetails: false)
        }

        fileprivate init(from decoder: Decoder, includesDetails: Bool) throws {
            let keys = try decoder.container(keyedBy: WatchWidgetKey.self)
            let allowed = Set(CodingKeys.all).union(includesDetails ? ["artist", "album", "progress"] : [])
            guard Set(keys.allKeys.map(\.stringValue)).isSubset(of: allowed) else { throw DJConnectError.invalidResponse }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            item_id = try c.decode(String.self, forKey: .item_id); subject_uri = try c.decode(String.self, forKey: .subject_uri)
            track = try c.decode(String.self, forKey: .track); observed_at = try c.decode(String.self, forKey: .observed_at)
            expires_at = try c.decode(String.self, forKey: .expires_at); source_url = try c.decode(String.self, forKey: .source_url)
            attribution = try c.decode([String: String].self, forKey: .attribution); usage_basis = try c.decode(String.self, forKey: .usage_basis)
        }
    }
    public let schema_version: Int
    public let scope: String
    public let surface: String
    public let binding_id: String
    public let generation: String
    public let session_id: String
    public let delivery_sequence: Int
    public let as_of: String
    public let observed_at: String
    public let expires_at: String
    public let state: String
    public let cache_policy: DJConnectPassiveSession.CachePolicy
    public let mood: DJConnectPassiveSession.Mood
    public let now_playing: Track?
    public let artwork: [DJConnectPassiveSession.Artwork]
    public let now_playing_status: DJConnectBackgroundSession.Status
    public let artwork_status: DJConnectBackgroundSession.Status
    public let revision: String
    enum CodingKeys: String, CodingKey, CaseIterable {
        case schema_version, scope, surface, binding_id, generation, session_id, delivery_sequence, as_of, observed_at, expires_at, state, cache_policy, mood, now_playing, artwork, now_playing_status, artwork_status, revision
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema_version = try c.decode(Int.self, forKey: .schema_version); scope = try c.decode(String.self, forKey: .scope)
        let includesDetails = schema_version == 2 && scope == "paired_watch_widget_v2"
        let keys = try decoder.container(keyedBy: WatchWidgetKey.self)
        let allowed = Set(CodingKeys.allCases.map(\.rawValue)).union(includesDetails ? ["contribution"] : [])
        guard Set(keys.allKeys.map(\.stringValue)).isSubset(of: allowed) else { throw DJConnectError.invalidResponse }
        surface = try c.decode(String.self, forKey: .surface); binding_id = try c.decode(String.self, forKey: .binding_id)
        generation = try c.decode(String.self, forKey: .generation); session_id = try c.decode(String.self, forKey: .session_id)
        delivery_sequence = try c.decode(Int.self, forKey: .delivery_sequence); as_of = try c.decode(String.self, forKey: .as_of)
        observed_at = try c.decode(String.self, forKey: .observed_at); expires_at = try c.decode(String.self, forKey: .expires_at)
        state = try c.decode(String.self, forKey: .state); cache_policy = try c.decode(DJConnectPassiveSession.CachePolicy.self, forKey: .cache_policy)
        mood = try c.decode(DJConnectPassiveSession.Mood.self, forKey: .mood)
        // Core can send a detailed Watch projection. The current Smart Stack card
        // keeps only the shared track fields and never persists its extra copy.
        if c.contains(.now_playing), try !c.decodeNil(forKey: .now_playing) {
            now_playing = try Track(from: c.superDecoder(forKey: .now_playing), includesDetails: includesDetails)
        } else {
            now_playing = nil
        }
        artwork = try c.decode([DJConnectPassiveSession.Artwork].self, forKey: .artwork)
        now_playing_status = try c.decode(DJConnectBackgroundSession.Status.self, forKey: .now_playing_status)
        artwork_status = try c.decode(DJConnectBackgroundSession.Status.self, forKey: .artwork_status)
        revision = try c.decode(String.self, forKey: .revision)
    }
    public var isValid: Bool {
        guard (schema_version == 1 && scope == "paired_watch_widget_v1") ||
                (schema_version == 2 && scope == "paired_watch_widget_v2"), surface == "watch_widget",
              [binding_id, generation, session_id, revision].allSatisfy(DJConnectPassiveSession.identifier),
              delivery_sequence >= 0, Int64(delivery_sequence) <= 9_007_199_254_740_991,
              ["active", "stale", "withdrawn"].contains(state),
              DJConnectPassiveSession.interval(observed_at, expires_at), let read = DJConnectHistoryEntry.date(as_of),
              let observed = DJConnectHistoryEntry.date(observed_at), read >= observed,
              cache_policy.scope == "current_watch_widget_only", cache_policy.maximum_seconds == 120,
              !cache_policy.renew_on_read, cache_policy.locked_display,
              cache_policy.os_pixel_erasure == "best_effort_when_learned",
              mood.revision >= 0, mood.value == nil || ["chill", "groove", "energy", "party"].contains(mood.value!),
              now_playing_status.isValid, artwork_status.isValid, artwork.count <= 1,
              (now_playing == nil) == (now_playing_status.state != "available"),
              artwork.isEmpty == (artwork_status.state != "available") else { return false }
        if state != "active" { return now_playing == nil && artwork.isEmpty && mood.value == nil && mood.revision == 0 }
        if let t = now_playing {
            guard DJConnectPassiveSession.identifier(t.item_id), DJConnectPassiveSession.spotify(t.subject_uri, type: "track"),
                  DJConnectPassiveSession.bounded(t.track, limit: 640), DJConnectPassiveSession.publicURL(t.source_url),
                  DJConnectPassiveSession.interval(t.observed_at, t.expires_at), t.usage_basis == "spotify_temporary_passive_metadata",
                  t.attribution["mark"] == "spotify", now_playing_status.reason == "qualified" else { return false }
        }
        for a in artwork {
            guard let t = now_playing, a.slot == "now_playing", a.role == "current_cover", a.subject.provider == "spotify",
                  ["track", "album"].contains(a.subject.type), DJConnectPassiveSession.spotify(a.subject.uri, type: a.subject.type),
                  a.subject.type != "track" || a.subject.uri == t.subject_uri,
                  DJConnectPassiveSession.identifier(a.asset_id), DJConnectPassiveSession.identifier(a.media_revision),
                  DJConnectPassiveSession.interval(a.captured_at, a.expires_at), DJConnectPassiveSession.publicURL(a.source_url),
                  !a.crop_allowed, a.usage_basis == "spotify_temporary_passive_cover", a.width > 0, a.height > 0,
                  a.width <= 4096, a.height <= 4096, a.width * a.height <= 16_000_000,
                  a.rights.passive_cache, a.rights.os_snapshot, !a.rights.external_relay, !a.rights.watch_replication,
                  a.rights.paired_watch_cache == true,
                  a.image_path == "/api/djconnect/v1/session/surface/image/\(session_id)/\(a.asset_id)" else { return false }
        }
        return true
    }
    public func isCurrent(at now: Date) -> Bool {
        isValid && state == "active" && DJConnectPassiveSession.current(from: as_of, until: expires_at, at: now)
    }
    public var deadlines: [Date] {
        [expires_at, now_playing?.expires_at, artwork.first?.expires_at]
            .compactMap { $0.flatMap(DJConnectHistoryEntry.date) }.sorted()
    }
    public func currentTrack(at now: Date) -> Track? {
        guard isCurrent(at: now), let t = now_playing, DJConnectPassiveSession.current(from: t.observed_at, until: t.expires_at, at: now) else { return nil }
        return t
    }
    public func currentArtwork(at now: Date) -> DJConnectPassiveSession.Artwork? {
        guard currentTrack(at: now) != nil else { return nil }
        return artwork.first { $0.isCurrent(at: now) }
    }
}
private struct WatchWidgetKey: CodingKey {
    let stringValue: String; var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}
private extension DJConnectWatchWidgetProjection.Track.CodingKeys {
    static var all: [String] { ["item_id", "subject_uri", "track", "observed_at", "expires_at", "source_url", "attribution", "usage_basis"] }
}
public struct DJConnectWatchWidgetResponse: Codable, Sendable {
    public let success: Bool
    public let contract_version: Int
    public let grant_id: String
    public let passive_session: DJConnectWatchWidgetProjection
    public func validates(sessionID: String) -> Bool {
        success && contract_version == 1 && DJConnectPassiveSession.identifier(grant_id) &&
            passive_session.session_id == sessionID && passive_session.isValid
    }
}
public struct DJConnectWatchWidgetAction: Codable, Sendable {
    public let sessionID: String
    public let binding: String
    public let grantID: String?
    public let enabled: Bool
    public let response: DJConnectWatchWidgetResponse?
    public init(sessionID: String, binding: String, grantID: String? = nil, enabled: Bool = true, response: DJConnectWatchWidgetResponse? = nil) {
        self.sessionID = sessionID; self.binding = binding; self.grantID = grantID; self.enabled = enabled; self.response = response
    }
}
public struct DJConnectWatchWidgetBootstrap: Codable, Sendable {
    public let sessionID: String
    public let binding: String
    public let grantID: String
    public let environment: DJConnectPushEnvironment

    public init(sessionID: String, binding: String, grantID: String, environment: DJConnectPushEnvironment) {
        self.sessionID = sessionID
        self.binding = binding
        self.grantID = grantID
        self.environment = environment
    }
}

public struct DJConnectWatchWidgetCache: Codable, Equatable, Sendable {
    public let projection: DJConnectWatchWidgetProjection
    public let receivedAt: Date
    public let receivedUptime: TimeInterval
    public var image: Data?
    public init(projection: DJConnectWatchWidgetProjection, image: Data? = nil, at now: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        guard projection.isCurrent(at: now), image == nil || projection.currentArtwork(at: now) != nil,
              image?.count ?? 0 <= 24_000 else { throw DJConnectError.invalidResponse }
        self.projection = projection; self.image = image; receivedAt = now; receivedUptime = uptime
    }
    public func isCurrent(at now: Date, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard now >= receivedAt, uptime >= receivedUptime, receivedUptime.isFinite, uptime.isFinite,
              image?.count ?? 0 <= 24_000, projection.isCurrent(at: now),
              let end = DJConnectHistoryEntry.date(projection.expires_at) else { return false }
        return uptime - receivedUptime < end.timeIntervalSince(receivedAt)
    }
}

/// The Watch app publishes the existing foreground projection here. The complication
/// only reads it; this store contains no read credential or enrollment authority.
public struct DJConnectWatchWidgetTimelineStore: Sendable {
    public struct Snapshot: Codable, Sendable {
        fileprivate let revision: UUID
        fileprivate let bootSession: UUID?
        public let playback: DJConnectWatchWidgetCache
        public var hasBootIdentity: Bool { bootSession != nil }
    }

    private static let maximumBytes = 40_000
    private let file: URL
    private let currentBootSession: @Sendable () -> UUID?

    public init?(fileManager: FileManager = .default) {
        guard let group = fileManager.containerURL(forSecurityApplicationGroupIdentifier:
            DJConnectLocalization.appGroupIdentifier) else { return nil }
        self.init(directory: group)
    }

    init(directory: URL, currentBootSession: @escaping @Sendable () -> UUID? =
        DJConnectNativeSurfaceClockCapture.currentBootSession) {
        file = directory.appendingPathComponent("WatchWidgetTimeline.v2.json")
        self.currentBootSession = currentBootSession
    }

    public func snapshot(at now: Date, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Snapshot? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: Self.maximumBytes + 1), bytes.count <= Self.maximumBytes,
              let value = try? JSONDecoder().decode(Snapshot.self, from: bytes),
              value.bootSession == currentBootSession(),
              value.playback.isCurrent(at: now, uptime: uptime),
              containsOpenSnapshot(handle) else { return nil }
        return value
    }

    // An open descriptor can still return the old contents after atomic unlink
    // or replacement. Verify that the name still refers to the same file.
    func containsOpenSnapshot(_ handle: FileHandle) -> Bool {
        var opened = stat()
        guard fstat(handle.fileDescriptor, &opened) == 0 else { return false }
        return file.withUnsafeFileSystemRepresentation { path in
            var current = stat()
            guard let path, lstat(path, &current) == 0 else { return false }
            return opened.st_dev == current.st_dev && opened.st_ino == current.st_ino
        }
    }

    /// Recheck immediately before submitting a timeline. This observes the
    /// current file; WidgetKit owns publication and already accepted timelines.
    public func isCurrent(_ original: Snapshot, at now: Date,
                          uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        snapshot(at: now, uptime: uptime)?.revision == original.revision
    }

    @MainActor
    public func publish(_ playback: DJConnectWatchWidgetCache, at now: Date,
                        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) throws -> Bool {
        guard playback.isCurrent(at: now, uptime: uptime) else { return false }
        guard snapshot(at: now, uptime: uptime)?.playback != playback else { return false }
        let bytes = try JSONEncoder().encode(Snapshot(revision: UUID(), bootSession: currentBootSession(),
            playback: playback))
        guard bytes.count <= Self.maximumBytes else { throw DJConnectError.invalidResponse }
        try bytes.write(to: file, options: .atomic)
        return true
    }

    @MainActor
    public func withdraw() throws -> Bool {
        do {
            try FileManager.default.removeItem(at: file)
            return true
        } catch CocoaError.fileNoSuchFile {
            return false
        }
    }
}
