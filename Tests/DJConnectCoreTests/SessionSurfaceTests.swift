import Foundation
import Testing
@testable import DJConnectCore
import DJConnectUI

@Test(.isolatedClientResources) @MainActor func sessionActivitySkipRejectsInvalidAndDemoRequestsWithoutPlaybackChanges() async throws {
    let name = "session-action-model-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let model = DJConnectAppModel(defaults: defaults, tokenStore: DJConnectInMemoryTokenStore(), startBackgroundTasks: false)
    #expect(await !model.skipTrackFromLiveActivity(presentationID: "not-a-presentation"))
    model.isDemoMode = true
    let playback = model.playback
    #expect(await !model.skipTrackFromLiveActivity(presentationID: UUID().uuidString))
    #expect(model.playback == playback)
}

@Test(.isolatedClientResources) func liveActivityActionPresentationMatchIsReadOnlyAndCannotRetargetAnotherSession() throws {
    let suite = "session-action-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = DJConnectSessionSurfacePresentation.identity(for: "session-a", in: defaults)
    let before = defaults.dictionaryRepresentation() as NSDictionary
    #expect(DJConnectSessionSurfacePresentation.matches(first, sessionID: "session-a", in: defaults))
    #expect(!DJConnectSessionSurfacePresentation.matches(first, sessionID: "session-b", in: defaults))
    #expect(!DJConnectSessionSurfacePresentation.matches(UUID().uuidString, sessionID: "session-a", in: defaults))
    #expect(!DJConnectSessionSurfacePresentation.matches("", sessionID: "session-a", in: defaults))
    #expect(!DJConnectSessionSurfacePresentation.matches(first, sessionID: "", in: defaults))
    #expect(before == defaults.dictionaryRepresentation() as NSDictionary)
    let replacement = DJConnectSessionSurfacePresentation.identity(for: "session-b", in: defaults)
    #expect(!DJConnectSessionSurfacePresentation.matches(first, sessionID: "session-b", in: defaults))
    #expect(DJConnectSessionSurfacePresentation.matches(replacement, sessionID: "session-b", in: defaults))
    DJConnectSessionSurfacePresentation.end(in: defaults)
    #expect(!DJConnectSessionSurfacePresentation.matches(replacement, sessionID: "session-b", in: defaults))
}

@Test(.isolatedClientResources) func sessionSurfaceRequiresConfirmedAuthorizedActiveSession() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(DJConnectSessionSurfaceSnapshot.observe(runtimeState: "active", authorized: true, isDemo: false, at: now) != nil)
    for state: String? in [nil, "ended", "interrupted", "opening", "unknown"] {
        #expect(DJConnectSessionSurfaceSnapshot.observe(runtimeState: state, authorized: true, isDemo: false, at: now) == nil)
    }
    #expect(DJConnectSessionSurfaceSnapshot.observe(runtimeState: "active", authorized: false, isDemo: false, at: now) == nil)
    #expect(DJConnectSessionSurfaceSnapshot.observe(runtimeState: "active", authorized: true, isDemo: true, at: now) == nil)
}

@Test(.isolatedClientResources) func sessionSurfaceLeaseCannotSlideOnReadOrShowFutureOrExpiredStatus() throws {
    let suite = "session-surface-test-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let snapshot = DJConnectSessionSurfaceSnapshot(observedAt: now)
    try DJConnectSessionSurfaceSnapshot.replace(snapshot, in: defaults, now: { now }, uptime: { 0 })
    for seconds in [0.0, 60, 119.999] {
        #expect(DJConnectSessionSurfaceSnapshot.load(from: defaults, at: now.addingTimeInterval(seconds)) == snapshot)
    }
    for seconds in [-1.0, 120, 300] {
        #expect(DJConnectSessionSurfaceSnapshot.load(from: defaults, at: now.addingTimeInterval(seconds)) == nil)
    }
    let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
    #expect(Set(object.keys) == ["observedAt", "expiresAt"])
    var forged = object
    forged["expiresAt"] = snapshot.expiresAt.timeIntervalSinceReferenceDate + 600
    defaults.set(try JSONSerialization.data(withJSONObject: forged), forKey: DJConnectSessionSurfaceSnapshot.storageKey)
    #expect(DJConnectSessionSurfaceSnapshot.load(from: defaults, at: now) == nil)
}

@Test func backgroundNeutralActivityStatusDoesNotExpireWithOlderLocalSnapshot() throws {
    let local = Date(timeIntervalSince1970: 1_800_000_000)
    let observation = local.addingTimeInterval(30)
    let original = DJConnectSessionSurfaceSnapshot(observedAt: local, theme: .brand)
    let observed = observation.timeIntervalSinceReferenceDate
    let wire = Data(#"{"observedAt":\#(observed),"expiresAt":\#(observed + 120)}"#.utf8)
    let remote = try JSONDecoder().decode(DJConnectSessionSurfaceSnapshot.self, from: wire)
    let localExpiry = local.addingTimeInterval(120)
    #expect(!original.isCurrent(at: localExpiry))
    #expect(remote.neutralActivityFreshness(at: localExpiry, systemStale: false) == observation)
    #expect(remote.hasNewerNeutralActivityStatus(than: local, at: localExpiry, systemStale: false))
    #expect(!remote.hasNewerNeutralActivityStatus(than: local, at: localExpiry, systemStale: true))
    #expect(!remote.hasNewerNeutralActivityStatus(than: observation, at: localExpiry, systemStale: false))
    #expect(!remote.hasNewerNeutralActivityStatus(than: local, at: remote.expiresAt, systemStale: false))
    #expect(!remote.hasNewerNeutralActivityStatus(than: local, at: local, systemStale: false))
    let unrelated = DJConnectSessionSurfaceSnapshot(observedAt: observation, theme: .brand)
    #expect(!unrelated.hasNewerNeutralActivityStatus(than: local, at: localExpiry, systemStale: false))
}

@Test(.isolatedClientResources) func sessionSurfaceMigrationRemovesOnlyRetiredTransientCachesAndDeduplicatesWrites() throws {
    let suite = "session-surface-test-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let retired = [DJConnectNowPlayingWidgetSnapshot.storageKey, DJConnectQueueWidgetSnapshot.storageKey,
                   DJConnectTrackInsightWidgetSnapshot.storageKey, DJConnectAskDJWidgetSnapshot.storageKey,
                   DJConnectPlaylistsWidgetSnapshot.storageKey]
    for key in retired { defaults.set(Data("PRIVATE OLD PAYLOAD".utf8), forKey: key) }
    defaults.set("keep history", forKey: "AskDJMessages")
    defaults.set(75, forKey: "DJConnectAskDJMood")
    let snapshot = DJConnectSessionSurfaceSnapshot(observedAt: Date())
    #expect(try DJConnectSessionSurfaceSnapshot.replace(snapshot, in: defaults))
    #expect(try !DJConnectSessionSurfaceSnapshot.replace(snapshot, in: defaults))
    for key in retired { #expect(defaults.object(forKey: key) == nil) }
    #expect(defaults.string(forKey: "AskDJMessages") == "keep history")
    #expect(defaults.integer(forKey: "DJConnectAskDJMood") == 75)
    #expect(try DJConnectSessionSurfaceSnapshot.replace(nil, in: defaults))
    #expect(defaults.object(forKey: DJConnectSessionSurfaceSnapshot.storageKey) == nil)
    #expect(defaults.string(forKey: "AskDJMessages") == "keep history")
}

@Test(.isolatedClientResources) func sessionSurfaceNavigationIsExplicitAndDoesNotRetargetLegacyDestinations() throws {
    #expect(DJConnectHomeScreenAction(deepLinkURL: try #require(URL(string: "djconnect://dj-session"))) == .djSession)
    #expect(DJConnectHomeScreenAction(deepLinkURL: try #require(URL(string: "djconnect://ask-dj"))) == .askDJ)
    #expect(DJConnectHomeScreenAction(deepLinkURL: try #require(URL(string: "djconnect://now-playing"))) == .nowPlaying)
    #expect(DJConnectHomeScreenAction(deepLinkURL: try #require(URL(string: "djconnect://unknown-session-action"))) == nil)
}


@Test(.isolatedClientResources) func sessionSurfaceDismissalIdentitySurvivesResumeButNotSessionReplacementOrEnd() {
    let suite = "session-surface-test-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = DJConnectSessionSurfacePresentation.identity(for: "session-a", in: defaults)
    let restartedDefaults = UserDefaults(suiteName: suite)!
    #expect(DJConnectSessionSurfacePresentation.identity(for: "session-a", in: restartedDefaults) == first)
    let successor = DJConnectSessionSurfacePresentation.identity(for: "session-b", in: defaults)
    #expect(first != successor)
    DJConnectSessionSurfacePresentation.end(in: defaults)
    #expect(DJConnectSessionSurfacePresentation.identity(for: "session-b", in: defaults) != successor)
}


@Test(.isolatedClientResources) func sessionSurfaceCopyExistsInAllFiveLanguages() {
    for language in DJConnectLocalization.supportedLanguageCodes {
        for key in ["surface.session.active", "surface.session.open", "surface.session.open.app", "surface.session.description"] {
            #expect(DJConnectLocalization.localized(key: key, language: language) != key)
        }
    }
}

@Test(.isolatedClientResources) func sessionSurfacePaletteFollowsConfirmedMoodAndExpiresWithoutChangingContentRights() throws {
    let suite = "session-surface-theme-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    for mood in ["chill", "groove", "energy", "party"] {
        let snapshot = try #require(DJConnectSessionSurfaceSnapshot.observe(runtimeState: "active", authorized: true,
            isDemo: false, confirmedMood: mood, at: now))
        try DJConnectSessionSurfaceSnapshot.replace(snapshot, in: defaults, now: { now }, uptime: { 0 })
        let restored = try #require(DJConnectSessionSurfaceSnapshot.load(from: defaults, at: now))
        #expect(restored.renderingTheme(at: now).rawValue == mood)
        #expect(restored.renderingTheme(at: snapshot.expiresAt) == .brand)
        #expect(restored.expiresAt == now.addingTimeInterval(120))
        let object = try #require(JSONSerialization.jsonObject(with: defaults.data(forKey: DJConnectSessionSurfaceSnapshot.storageKey)!) as? [String: Any])
        #expect(Set(object.keys) == ["observedAt", "expiresAt", "theme"], "Only a closed renderer palette token is added; no content or raw Profile data")
    }
    #expect(DJConnectSessionMoodTheme(sessionMood: "private arbitrary text") == .brand)
    #expect(DJConnectSessionSurfaceSnapshot(observedAt: now).renderingTheme(at: now) == .brand)
    #expect(DJConnectSessionSurfaceSnapshot.observe(runtimeState: "ended", authorized: true, isDemo: false, confirmedMood: "party", at: now) == nil)
}

@Test(.isolatedClientResources) func sessionSurfaceMoodChangeRequestsImmediateReloadWithoutHeartbeatSpam() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let previous = DJConnectSessionSurfaceSnapshot(observedAt: now, theme: .chill)
    let heartbeat = DJConnectSessionSurfaceSnapshot(observedAt: now.addingTimeInterval(10), theme: .chill)
    let changed = DJConnectSessionSurfaceSnapshot(observedAt: now.addingTimeInterval(10), theme: .party)
    #expect(!DJConnectSessionSurfaceSnapshot.needsWidgetReload(current: heartbeat, previous: previous, lastReloadAt: now, at: now.addingTimeInterval(10)))
    #expect(DJConnectSessionSurfaceSnapshot.needsWidgetReload(current: changed, previous: previous, lastReloadAt: now, at: now.addingTimeInterval(10)))
    let repeatedlyRenewed = DJConnectSessionSurfaceSnapshot(observedAt: now.addingTimeInterval(60), theme: .chill)
    #expect(DJConnectSessionSurfaceSnapshot.needsWidgetReload(current: repeatedlyRenewed, previous: heartbeat, lastReloadAt: now, at: now.addingTimeInterval(60)), "New cache observations must not postpone timeline renewal forever")
    #expect(DJConnectSessionSurfaceSnapshot.needsWidgetReload(current: nil, previous: changed, lastReloadAt: now, at: now.addingTimeInterval(11)))
    #expect(!DJConnectSessionSurfaceSnapshot.needsWidgetReload(current: nil, previous: nil, lastReloadAt: now, at: now.addingTimeInterval(61)))
}

@Test(.isolatedClientResources) func widgetPaletteUsesSessionThenTrackInsightThenProfileWithoutExportingContent() throws {
    #expect(DJConnectWidgetPaletteSnapshot.resolve(session: "party", trackInsight: .groove, profile: "chill") == .party)
    #expect(DJConnectWidgetPaletteSnapshot.resolve(session: nil, trackInsight: .groove, profile: "chill") == .groove)
    #expect(DJConnectWidgetPaletteSnapshot.resolve(session: nil, trackInsight: nil, profile: "energy") == .energy)
    #expect(DJConnectWidgetPaletteSnapshot.resolve(session: "unknown", trackInsight: nil, profile: "unknown") == .brand)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let palette = DJConnectWidgetPaletteSnapshot(theme: .groove, at: now)
    #expect(palette.renderingTheme(at: now.addingTimeInterval(119)) == .groove)
    #expect(palette.renderingTheme(at: now.addingTimeInterval(120)) == .brand)
    #expect(palette.renderingTheme(at: now.addingTimeInterval(-1)) == .brand)
    let encoded = try JSONEncoder().encode(palette)
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(Set(object.keys) == ["observedAt", "theme"])
    let name = "widget-palette-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(encoded, forKey: DJConnectWidgetPaletteSnapshot.storageKey)
    #expect(DJConnectWidgetPaletteSnapshot.load(from: defaults, at: now)?.theme == .groove)
    #expect(DJConnectWidgetPaletteSnapshot.load(from: defaults, at: now.addingTimeInterval(120)) == nil)
    #expect(DJConnectSessionSurfaceSnapshot.load(from: defaults, at: now) == nil, "A palette never asserts an active Session")
}

@Test(.isolatedClientResources) func sessionSurfaceApplicationEndAllowsRestartButUserDismissalSurvives() throws {
    let suite = "surface-request-marker-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = DJConnectSessionSurfacePresentation.identity(for: "session-a", in: defaults)
    defaults.set(first, forKey: DJConnectSessionSurfacePresentation.requestedKey)
    DJConnectSessionSurfacePresentation.applicationEnded(first, wasDismissed: true, in: defaults)
    #expect(defaults.string(forKey: DJConnectSessionSurfacePresentation.requestedKey) == first)
    #expect(DJConnectSessionSurfacePresentation.identity(for: "session-a", in: defaults) == first)
    DJConnectSessionSurfacePresentation.applicationEnded("other", wasDismissed: false, in: defaults)
    #expect(defaults.string(forKey: DJConnectSessionSurfacePresentation.requestedKey) == first)
    DJConnectSessionSurfacePresentation.applicationEnded(first, wasDismissed: false, in: defaults)
    #expect(defaults.string(forKey: DJConnectSessionSurfacePresentation.requestedKey) == nil)
    #expect(DJConnectSessionSurfacePresentation.identity(for: "session-a", in: defaults) == first)
}

@Test(.isolatedClientResources) func sessionSurfaceUpgradeRestoresOSRetirementButNeverKnownUserDismissal() throws {
    let suite = "surface-upgrade-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let identity = DJConnectSessionSurfacePresentation.identity(for: "a", in: defaults)
    #expect(DJConnectSessionSurfacePresentation.canRequest(identity, build: "1", in: defaults))
    DJConnectSessionSurfacePresentation.requested(identity, build: "1", in: defaults)
    #expect(!DJConnectSessionSurfacePresentation.canRequest(identity, build: "1", in: defaults))
    #expect(DJConnectSessionSurfacePresentation.canRequest(identity, build: "2", in: defaults))
    DJConnectSessionSurfacePresentation.requested(identity, build: "2", in: defaults)
    DJConnectSessionSurfacePresentation.userDismissed(identity, in: defaults)
    #expect(!DJConnectSessionSurfacePresentation.canRequest(identity, build: "2", in: defaults))
    #expect(!DJConnectSessionSurfacePresentation.canRequest(identity, build: "3", in: defaults))
    let next = DJConnectSessionSurfacePresentation.identity(for: "b", in: defaults)
    #expect(DJConnectSessionSurfacePresentation.canRequest(next, build: "3", in: defaults))
}

@Test(.isolatedClientResources) func sessionSurfaceLateDismissalFromAppRetirementCannotDismissReplacement() throws {
    let suite = "surface-instance-fence-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let identity = DJConnectSessionSurfacePresentation.identity(for: "a", in: defaults)
    DJConnectSessionSurfacePresentation.requested(identity, build: "1", activityID: "old", in: defaults)
    DJConnectSessionSurfacePresentation.applicationEnded(identity, wasDismissed: false, activityID: "old", in: defaults)
    DJConnectSessionSurfacePresentation.userDismissed(identity, activityID: "old", in: defaults)
    #expect(DJConnectSessionSurfacePresentation.canRequest(identity, build: "1", in: defaults))
    DJConnectSessionSurfacePresentation.requested(identity, build: "1", activityID: "new", in: defaults)
    DJConnectSessionSurfacePresentation.userDismissed(identity, activityID: "old", in: defaults)
    DJConnectSessionSurfacePresentation.applicationEnded(identity, wasDismissed: false, activityID: "old", in: defaults)
    #expect(!DJConnectSessionSurfacePresentation.canRequest(identity, build: "1", in: defaults))
    #expect(DJConnectSessionSurfacePresentation.canRequest(identity, build: "2", in: defaults))
    DJConnectSessionSurfacePresentation.userDismissed(identity, activityID: "new", in: defaults)
    #expect(!DJConnectSessionSurfacePresentation.canRequest(identity, build: "2", in: defaults))
}

@Test(.isolatedClientResources) func systemEndedActivityReleasesOnlyItsCurrentRequest() throws {
    let suite = "surface-system-ended-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let presentation = DJConnectSessionSurfacePresentation.identity(for: "session", in: defaults)
    DJConnectSessionSurfacePresentation.requested(presentation, build: "40561", activityID: "current", in: defaults)
    DJConnectSessionSurfacePresentation.observedSystemEnd(presentation, activityID: "stale", in: defaults)
    DJConnectSessionSurfacePresentation.observedSystemEnd(UUID().uuidString, activityID: "current", in: defaults)
    #expect(!DJConnectSessionSurfacePresentation.canRequest(presentation, build: "40561", in: defaults))

    DJConnectSessionSurfacePresentation.observedSystemEnd(presentation, activityID: "current", in: defaults)
    #expect(DJConnectSessionSurfacePresentation.canRequest(presentation, build: "40561", in: defaults))
    #expect(DJConnectSessionSurfacePresentation.matches(presentation, sessionID: "session", in: defaults))
}

@Test(.isolatedClientResources) func systemEndedActivityCannotReopenDismissedOrPreviousSession() throws {
    let suite = "surface-system-ended-withdrawn-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = DJConnectSessionSurfacePresentation.identity(for: "session-a", in: defaults)
    DJConnectSessionSurfacePresentation.requested(first, build: "40561", activityID: "a", in: defaults)
    _ = DJConnectSessionSurfacePresentation.identity(for: "session-b", in: defaults)
    DJConnectSessionSurfacePresentation.observedSystemEnd(first, activityID: "a", in: defaults)
    #expect(defaults.string(forKey: DJConnectSessionSurfacePresentation.requestedKey) == first)

    let second = DJConnectSessionSurfacePresentation.identity(for: "session-b", in: defaults)
    DJConnectSessionSurfacePresentation.requested(second, build: "40561", activityID: "b", in: defaults)
    DJConnectSessionSurfacePresentation.userDismissed(second, activityID: "b", in: defaults)
    DJConnectSessionSurfacePresentation.observedSystemEnd(second, activityID: "b", in: defaults)
    #expect(!DJConnectSessionSurfacePresentation.canRequest(second, build: "40562", in: defaults))
    #expect(defaults.string(forKey: DJConnectSessionSurfacePresentation.requestedKey) == second)
}

@Test(.isolatedClientResources) func confirmedSessionMoodImmediatelyOutranksOlderRichWidgetPalette() throws {
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let before = DJConnectSessionSurfaceSnapshot(observedAt: now, theme: .chill)
    let changed = DJConnectSessionSurfaceSnapshot(observedAt: now.addingTimeInterval(1), theme: .party)
    let readback = now.addingTimeInterval(1)
    #expect(DJConnectSessionSurfaceSnapshot.widgetTheme(confirmedSession: changed, passiveMood: "chill", fallback: .groove, at: readback) == .party)
    #expect(DJConnectSessionSurfaceSnapshot.needsWidgetReload(current: changed, previous: before,
        lastReloadAt: now, at: readback))
    #expect(!DJConnectSessionSurfaceSnapshot.needsWidgetReload(current: before, previous: before,
        lastReloadAt: now, at: readback))
    #expect(DJConnectSessionSurfaceSnapshot.widgetTheme(confirmedSession: changed, passiveMood: "groove", fallback: .brand,
        at: now.addingTimeInterval(122)) == .groove)
    #expect(DJConnectSessionSurfaceSnapshot.widgetTheme(confirmedSession: nil, passiveMood: nil, fallback: .energy, at: now) == .energy)
    #expect(changed.expiresAt == changed.observedAt.addingTimeInterval(120))
}

@Test(.isolatedClientResources) func widgetPushTokenIsSeparateBoundedRotatableAndCannotGrantContent() throws {
    let suite = "widget-push-token-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let kind = DJConnectSessionSurfaceSnapshot.widgetKind
    let token = try #require(DJConnectWidgetPushToken(token: Data([1, 2, 3]),
        extensionBundleID: "dev.djconnect.mac.track-insight-widget", widgetKinds: [kind]))
    try DJConnectWidgetPushToken.replace(token, in: defaults)
    #expect(DJConnectWidgetPushToken.load(from: defaults) == token)
    #expect(DJConnectWidgetPushToken.load(from: defaults)?
        .environment(matching: token.token, extensionBundleID: token.extensionBundleID) == nil)
    #expect(DJConnectSessionSurfaceSnapshot.load(from: defaults) == nil)
    #expect(DJConnectPassiveSurfaceCache.load(surface: .widget, from: defaults) == nil)
    #expect(DJConnectWidgetPushToken(token: Data(), extensionBundleID: token.extensionBundleID, widgetKinds: [kind]) == nil)
    #expect(DJConnectWidgetPushToken(token: Data(repeating: 1, count: 4097), extensionBundleID: token.extensionBundleID, widgetKinds: [kind]) == nil)
    #expect(DJConnectWidgetPushToken(token: token.token, extensionBundleID: "dev.djconnect.mac", widgetKinds: [kind]) == nil)
    #expect(DJConnectWidgetPushToken(token: token.token, extensionBundleID: token.extensionBundleID, widgetKinds: []) == nil)
    let rotated = try #require(DJConnectWidgetPushToken(token: Data([4, 5]), extensionBundleID: token.extensionBundleID,
        widgetKinds: [kind], signedEnvironment: .sandbox))
    try DJConnectWidgetPushToken.replace(rotated, in: defaults)
    let stored = try #require(DJConnectWidgetPushToken.load(from: defaults))
    #expect(stored == rotated)
    #expect(stored.environment(matching: rotated.token, extensionBundleID: rotated.extensionBundleID) == .sandbox)
    #expect(stored.environment(matching: token.token, extensionBundleID: rotated.extensionBundleID) == nil)
    #expect(stored.environment(matching: rotated.token, extensionBundleID: "dev.djconnect.ios.track-insight-widget") == nil)
    try DJConnectWidgetPushToken.replace(nil, in: defaults)
    #expect(DJConnectWidgetPushToken.load(from: defaults) == nil)
}

@Test(.isolatedClientResources) func iOSWidgetAndActivityTokensRemainSeparateAndOldActivityCannotClearReplacement() throws {
    let name = "surface-push-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let widget = try #require(DJConnectWidgetPushToken(token: Data([1]),
        extensionBundleID: "dev.djconnect.ios.track-insight-widget",
        widgetKinds: [DJConnectSessionSurfaceSnapshot.widgetKind]))
    try DJConnectWidgetPushToken.replace(widget, in: defaults)
    let first = try #require(DJConnectActivityPushToken(token: Data([2]), activityID: "activity-a", presentationID: "presentation-a"))
    try DJConnectActivityPushToken.replace(first, in: defaults)
    #expect(DJConnectActivityPushToken.load(from: defaults) == first)
    let rotated = try #require(DJConnectActivityPushToken(token: Data([3]), activityID: "activity-b", presentationID: "presentation-b"))
    try DJConnectActivityPushToken.replace(rotated, in: defaults)
    DJConnectActivityPushToken.withdraw(activityID: first.activityID, in: defaults)
    #expect(DJConnectActivityPushToken.load(from: defaults) == rotated)
    #expect(DJConnectWidgetPushToken.load(from: defaults) == widget)
    #expect(DJConnectSessionSurfaceSnapshot.load(from: defaults) == nil)
    #expect(DJConnectActivityPushToken(token: Data(), activityID: "a", presentationID: "p") == nil)
    #expect(DJConnectActivityPushToken(token: Data(repeating: 1, count: 4097), activityID: "a", presentationID: "p") == nil)
    #expect(DJConnectActivityPushToken(token: Data([1]), activityID: "", presentationID: "p") == nil)
    DJConnectActivityPushToken.withdraw(activityID: rotated.activityID, in: defaults)
    #expect(DJConnectActivityPushToken.load(from: defaults) == nil)
    #expect(DJConnectWidgetPushToken.load(from: defaults) == widget)
}

@Test func freshActivityObservationsMatchOnlyTheSameDeliveryTarget() throws {
    let first = try #require(DJConnectActivityPushToken(token: Data([1]), activityID: "activity-a",
        presentationID: "presentation-a", at: Date(timeIntervalSince1970: 1)))
    let observedAgain = try #require(DJConnectActivityPushToken(token: Data([1]), activityID: "activity-a",
        presentationID: "presentation-a", at: Date(timeIntervalSince1970: 2)))
    #expect(first != observedAgain)
    #expect(first.matchesDeliveryTarget(observedAgain))

    for (bytes, activity, presentation) in [(Data([2]), "activity-a", "presentation-a"),
        (Data([1]), "activity-b", "presentation-a"), (Data([1]), "activity-a", "presentation-b")] {
        let changed = try #require(DJConnectActivityPushToken(token: bytes, activityID: activity, presentationID: presentation))
        #expect(!first.matchesDeliveryTarget(changed))
    }
}

@Test(.isolatedClientResources) func activityTokenCallbacksCannotOverwriteSuccessorOrRestoreWithdrawnPresentation() throws {
    let name = "activity-push-owner-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let firstID = DJConnectSessionSurfacePresentation.identity(for: "session-a", in: defaults)
    DJConnectSessionSurfacePresentation.requested(firstID, build: "test", activityID: "activity-a", in: defaults)
    let first = try #require(DJConnectActivityPushToken(token: Data([1]), activityID: "activity-a", presentationID: firstID))
    #expect(try DJConnectActivityPushToken.recordIfCurrent(first, in: defaults))
    let secondID = DJConnectSessionSurfacePresentation.identity(for: "session-b", in: defaults)
    DJConnectSessionSurfacePresentation.requested(secondID, build: "test", activityID: "activity-b", in: defaults)
    let second = try #require(DJConnectActivityPushToken(token: Data([2]), activityID: "activity-b", presentationID: secondID))
    #expect(try DJConnectActivityPushToken.recordIfCurrent(second, in: defaults))
    #expect(try !DJConnectActivityPushToken.recordIfCurrent(first, in: defaults))
    #expect(DJConnectActivityPushToken.load(from: defaults) == second)
    let rotated = try #require(DJConnectActivityPushToken(token: Data([3]), activityID: "activity-b", presentationID: secondID))
    #expect(try DJConnectActivityPushToken.recordIfCurrent(rotated, in: defaults))
    #expect(DJConnectActivityPushToken.load(from: defaults) == rotated)
    DJConnectSessionSurfacePresentation.userDismissed(secondID, activityID: "activity-b", in: defaults)
    DJConnectActivityPushToken.withdraw(activityID: "activity-b", in: defaults)
    #expect(try !DJConnectActivityPushToken.recordIfCurrent(second, in: defaults))
    #expect(DJConnectActivityPushToken.load(from: defaults) == nil)
    let thirdID = DJConnectSessionSurfacePresentation.identity(for: "session-c", in: defaults)
    DJConnectSessionSurfacePresentation.requested(thirdID, build: "test", activityID: "activity-c", in: defaults)
    let third = try #require(DJConnectActivityPushToken(token: Data([4]), activityID: "activity-c", presentationID: thirdID))
    #expect(try DJConnectActivityPushToken.recordIfCurrent(third, in: defaults))
    DJConnectSessionSurfacePresentation.requested(thirdID, build: "test", activityID: "activity-c2", in: defaults)
    #expect(try !DJConnectActivityPushToken.recordIfCurrent(third, in: defaults))
    let replacement = try #require(DJConnectActivityPushToken(token: Data([5]), activityID: "activity-c2", presentationID: thirdID))
    #expect(try DJConnectActivityPushToken.recordIfCurrent(replacement, in: defaults))
    DJConnectActivityPushToken.withdraw(activityID: third.activityID, in: defaults)
    #expect(DJConnectActivityPushToken.load(from: defaults) == replacement)
    DJConnectSessionSurfacePresentation.end(in: defaults)
    DJConnectActivityPushToken.withdraw(activityID: replacement.activityID, in: defaults)
    #expect(try !DJConnectActivityPushToken.recordIfCurrent(replacement, in: defaults))
    #expect(DJConnectActivityPushToken.load(from: defaults) == nil)
}


@Test func watchSmartStackPlacementDoesNotCountOnlyMigrationAliases() {
    let canonical = DJConnectWatchWidgetPushToken.widgetKind
    let alias = "DJConnectNowPlayingComplication"
    let absent = DJConnectWatchWidgetPlacement(rectangularKinds: ["OtherWidget"])
    #expect(!absent.canonical && !absent.passive)
    let migrated = DJConnectWatchWidgetPlacement(rectangularKinds: [alias])
    #expect(!migrated.canonical && migrated.passive)
    #expect(DJConnectWatchWidgetPlacement.sessionTimelineKinds.first == canonical)
    #expect(DJConnectWatchWidgetPlacement.sessionTimelineKinds.contains(alias))
    #expect(!DJConnectWatchWidgetPlacement.sessionTimelineKinds.contains("OtherWidget"))
    for kinds in [[canonical], [canonical, alias], [alias, canonical, alias]] {
        let mixed = DJConnectWatchWidgetPlacement(rectangularKinds: kinds)
        #expect(mixed.canonical && mixed.passive)
    }
}

@Test func watchSmartStackStaleCallbackCannotBlockOrOverrideCurrentRealm() throws {
    let suite = "watch-widget-realm-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    typealias Token = DJConnectWatchWidgetPushToken
    func token(_ byte: UInt8, _ environment: DJConnectPushEnvironment?) throws -> Token {
        try #require(Token(token: Data(repeating: byte, count: 32), extensionBundleID: Token.extensionBundleID,
                           widgetKinds: [Token.widgetKind], signedEnvironment: environment))
    }
    let old = try token(1, .sandbox)
    let fresh = try token(2, .production)
    let callback = try token(3, .production)
    let relabelled = try token(1, .production)
    let unsigned = try token(4, nil)
    try Token.replace(old, in: defaults)
    #expect(Token.load(from: defaults, matching: .production) == nil)
    #expect(Token.load(from: defaults, matching: .sandbox) == old)
    #expect(Token.registrationCandidate(from: defaults, matching: .production, framework: old) == nil)
    #expect(Token.registrationCandidate(from: defaults, matching: .production, framework: relabelled) == nil)
    #expect(!relabelled.matchesCurrentCallback(in: defaults, fromCallback: false))
    let selected = Token.registrationCandidate(from: defaults, matching: .production, framework: fresh)
    #expect(selected?.token == fresh && selected?.fromCallback == false)
    #expect(fresh.matchesCurrentCallback(in: defaults, fromCallback: false))
    #expect(!fresh.matchesCurrentCallback(in: defaults, fromCallback: true))
    #expect(!unsigned.matchesCurrentCallback(in: defaults, fromCallback: false))

    try Token.replace(callback, in: defaults) // during the asynchronous WidgetCenter poll
    #expect(Token.load(from: defaults, matching: .production) == callback)
    let preferred = Token.registrationCandidate(from: defaults, matching: .production, framework: fresh)
    #expect(preferred?.token == callback && preferred?.fromCallback == true)
    #expect(!fresh.matchesCurrentCallback(in: defaults, fromCallback: false))
    #expect(callback.matchesCurrentCallback(in: defaults, fromCallback: true))
    try Token.replace(unsigned, in: defaults)
    #expect(Token.load(from: defaults, matching: .production) == nil)
    #expect(!callback.matchesCurrentCallback(in: defaults, fromCallback: true))
    #expect(Token.load(from: defaults) == unsigned) // Wrong candidates were never silently rewritten.
}

@Test @MainActor func watchWidgetPushCandidateCannotBorrowPhoneTargetOrMomentConsent() throws {
    let suite = "watch-push-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let token = try #require(DJConnectWatchWidgetPushToken(token: Data(repeating: 9, count: 32),
        extensionBundleID: "dev.djconnect.ios.watch.complications", widgetKinds: ["DJConnectComplication"]))
    try DJConnectWatchWidgetPushToken.replace(token, in: defaults)
    #expect(DJConnectWatchWidgetPushToken.load(from: defaults) == token)
    #expect(DJConnectWidgetPushToken.load(from: defaults) == nil)
    #expect(DJConnectWatchWidgetPushToken(token: token.token, extensionBundleID: "dev.djconnect.ios.track-insight-widget", widgetKinds: ["DJConnectComplication"]) == nil)
    #expect(DJConnectWatchWidgetPushToken(token: token.token, extensionBundleID: DJConnectWatchWidgetPushToken.extensionBundleID, widgetKinds: ["DJConnectNowPlayingComplication"]) == nil)
    let owner = DJConnectWatchWidgetPushOwner()
    let scope = try #require(DJConnectSurfacePushTaskOwner.Scope(installation: "watch-install", binding: "watch-binding", sessionID: "session-one", origin: URL(string: "https://ha.example")!, deviceID: "djconnect-watchos-test", clientType: "watchos"))
    owner.bind(scope) // A generic scope without this channel's consent cannot become ready.
    #expect(owner.phase == .withdrawn)
    try DJConnectWatchWidgetPushToken.replace(nil, in: defaults)
    #expect(DJConnectWatchWidgetPushToken.load(from: defaults) == nil)
}

@Test(.isolatedClientResources) func watchWidgetChoiceKeepsOriginalEpochAcrossRestart() throws {
    typealias Choice = DJConnectWatchWidgetConsent.PushChoice
    let old = String(repeating: "a", count: 64), successor = String(repeating: "b", count: 64)
    var legacy = Choice(pairing: "watch-pairing", enabled: false, expectedRevision: 1)
    let legacyAcceptedSuccessor = legacy.pinActiveConsentEpoch(successor, revision: 1)
    #expect(!legacyAcceptedSuccessor)
    var off = Choice(pairing: "watch-pairing", enabled: false, canBindConsentEpoch: true)
    let withdrawalAcceptedOriginal = off.pinActiveConsentEpoch(old, revision: 1)
    #expect(withdrawalAcceptedOriginal)
    var restored = try JSONDecoder().decode(Choice.self, from: JSONEncoder().encode(off))
    let restoredAcceptedSuccessor = restored.pinActiveConsentEpoch(successor, revision: 1)
    #expect(!restoredAcceptedSuccessor)
    let restoredAcceptedOriginal = restored.pinActiveConsentEpoch(old, revision: 2)
    #expect(restoredAcceptedOriginal)
    #expect(restored.operationID == off.operationID && restored.expectedRevision == 1)
    let explicit = Choice(pairing: off.pairing, enabled: true, followsWithdrawal: off.operationID, canBindConsentEpoch: true)
    let renewal = try #require(explicit.renewal(afterRevokedWithdrawal: off, displayEnabled: true, retiredEpoch: old))
    #expect(renewal.expectedConsentEpoch == old && renewal.firstKeyRenewalOperationID == explicit.operationID)
    restored.consentEpochSuperseded = true
    let supersededAcceptedOriginal = restored.pinActiveConsentEpoch(old, revision: 1)
    #expect(!supersededAcceptedOriginal)
}

@Test func watchWidgetOnlyRenewsTheExactExplicitChoiceAfterWithdrawalIsRevoked() throws {
    typealias Choice = DJConnectWatchWidgetConsent.PushChoice
    let withdrawal = Choice(pairing: "watch-pairing", enabled: false)
    let explicitEnable = Choice(pairing: withdrawal.pairing, enabled: true, followsWithdrawal: withdrawal.operationID)
    let restored = try JSONDecoder().decode(Choice.self, from: JSONEncoder().encode(explicitEnable))
    let replacement = try #require(restored.renewal(afterRevokedWithdrawal: withdrawal, displayEnabled: true))
    #expect(replacement.operationID == explicitEnable.operationID)
    #expect(replacement.expectedRevision == 0)
    #expect(replacement.firstKeyRenewalOperationID == explicitEnable.operationID)
    var confirmed = replacement
    confirmed.confirmed = true
    #expect(confirmed.firstKeyRenewalOperationID == explicitEnable.operationID)
    #expect(confirmed.renewal(afterRevokedWithdrawal: withdrawal, displayEnabled: true) == nil)
    #expect(restored.renewal(afterRevokedWithdrawal: withdrawal, displayEnabled: false) == nil)
    #expect(restored.renewal(afterRevokedWithdrawal: .init(pairing: withdrawal.pairing, enabled: false),
                            displayEnabled: true) == nil)
    #expect(restored.renewal(afterRevokedWithdrawal: .init(pairing: "previous-pairing", enabled: false,
                            operationID: withdrawal.operationID), displayEnabled: true) == nil)
    let passive = Choice(pairing: withdrawal.pairing, enabled: true, expectedRevision: 0)
    #expect(passive.firstKeyRenewalOperationID == nil)
    #expect(passive.renewal(afterRevokedWithdrawal: withdrawal, displayEnabled: true) == nil)
    let legacy = Choice(pairing: withdrawal.pairing, enabled: true)
    let restoredLegacy = try JSONDecoder().decode(Choice.self, from: JSONEncoder().encode(legacy))
    #expect(restoredLegacy.renewal(afterRevokedWithdrawal: withdrawal, displayEnabled: true) == nil)
}

private let directActivityPresentation = "123E4567-E89B-42D3-A456-426614174000"
private let directActivityGeneration = "a5d29883-2ad0-492a-9e49-a888c5147b54"
private let directActivitySample: Int64 = 1_798_000_000_000

private func directActivityWire() -> [String:Any] {
    ["schema":"djc_activity_playback/1","presentation_id":directActivityPresentation,
     "presentation_generation":directActivityGeneration,"revision":17,
     "source_observed_at_ms":directActivitySample,"source_expires_at_ms":directActivitySample+60_000,
     "playback":["item_id":"aabbccddeeffaabbccddeeff","title":"Fixture track","artist":"Fixture artist",
                 "position_ms":42_000,"duration_ms":180_000,"is_playing":true]]
}

private func decodeDirectActivityWire(_ wire: [String:Any]) throws -> DJConnectSessionSurfaceSnapshot {
    try JSONDecoder().decode(DJConnectSessionSurfaceSnapshot.self, from:JSONSerialization.data(withJSONObject:wire))
}

@Test func directActivityPlaybackMoodIsOptionalAndBoundToTheSameFrame() throws {
    var wire = directActivityWire()
    var fields = try #require(wire["playback"] as? [String:Any])
    let original = try #require(decodeDirectActivityWire(wire).directActivityPlayback)
    #expect(original.playback.mood == nil)
    for mood in [DJConnectSessionMoodTheme.chill, .groove, .energy, .party] {
        fields["mood"] = mood.rawValue
        wire["playback"] = fields
        let snapshot = try decodeDirectActivityWire(wire)
        let frame = try #require(snapshot.directActivityPlayback)
        #expect(frame.playback.mood == mood)
        #expect(frame.trackTimer == original.trackTimer)
        #expect(frame.expiresAt == original.expiresAt)
        #expect(snapshot.theme == nil)
        #expect(try JSONDecoder().decode(DJConnectSessionSurfaceSnapshot.self, from: JSONEncoder().encode(snapshot)) == snapshot)
    }
    for invalid: Any in ["brand", "unknown", NSNull(), 1] {
        fields["mood"] = invalid
        wire["playback"] = fields
        #expect(throws: (any Error).self) { try decodeDirectActivityWire(wire) }
    }
}

@Test func directActivityArtworkRedrawUsesTheMatchingPushTimestamp() throws {
    var wire = directActivityWire()
    let legacy = try #require(decodeDirectActivityWire(wire).directActivityPlayback)
    #expect(legacy.artworkRedrawTimestamp == legacy.observedAt)
    let pushTime = directActivitySample / 1000 + 2
    wire["activity_update_timestamp"] = pushTime
    let snapshot = try decodeDirectActivityWire(wire)
    let frame = try #require(snapshot.directActivityPlayback)
    #expect(frame.artworkRedrawTimestamp == Date(timeIntervalSince1970: Double(pushTime)))
    #expect(frame.trackTimer == legacy.trackTimer)
    #expect(frame.expiresAt == legacy.expiresAt)
    #expect(try JSONDecoder().decode(DJConnectSessionSurfaceSnapshot.self, from: JSONEncoder().encode(snapshot)) == snapshot)
    for invalid: Any in [NSNull(), true, pushTime - 3, pushTime + 60] {
        wire["activity_update_timestamp"] = invalid
        #expect(throws: (any Error).self) { try decodeDirectActivityWire(wire) }
    }
}

@Test func directActivityPlaybackOnlyRendersExactStatusPermissionAndOriginalWindow() throws {
    let snapshot = try decodeDirectActivityWire(directActivityWire())
    let frame = try #require(snapshot.directActivityPlayback)
    let time = Date(timeIntervalSince1970:Double(directActivitySample+1_000)/1000)
    let receipt = DJConnectOrdinaryLiveActivityRegistration(operationID:"fixture",
        expiresAtMilliseconds:directActivitySample+90_000, updateScope:.privateExistingActivityPlayback)
    let permission = try #require(DJConnectDirectActivityPlaybackPermission(presentationID:directActivityPresentation,
        generation:directActivityGeneration,receipt:receipt,at:time))
    #expect(frame.render(for:directActivityPresentation,permission:permission,at:time,systemStale:false)?.title == "Fixture track")
    #expect(frame.render(for:directActivityPresentation,permission:nil,at:time,systemStale:false) == nil)
    #expect(frame.render(for:directActivityPresentation,permission:permission,at:time,systemStale:true) == nil)
    #expect(frame.render(for:directActivityPresentation.lowercased(),permission:permission,at:time,systemStale:false) == nil)
    #expect(frame.render(for:directActivityPresentation,permission:permission,at:frame.expiresAt,systemStale:false) == nil)
    #expect(frame.render(for:directActivityPresentation,permission:permission,at:frame.observedAt.addingTimeInterval(-0.1),systemStale:false) == nil)
    let wrong = DJConnectDirectActivityPlaybackPermission(presentationID:directActivityPresentation,
        generation:UUID().uuidString,receipt:receipt,at:time)
    #expect(frame.render(for:directActivityPresentation,permission:wrong,at:time,systemStale:false) == nil)
    let shorter = DJConnectOrdinaryLiveActivityRegistration(operationID:"shorter",
        expiresAtMilliseconds:directActivitySample+55_000,updateScope:.privateExistingActivityPlayback)
    let shortPermission = DJConnectDirectActivityPlaybackPermission(presentationID:directActivityPresentation,
        generation:directActivityGeneration,receipt:shorter,at:time)
    #expect(frame.render(for:directActivityPresentation,permission:shortPermission,at:time,systemStale:false) == nil)
    let neutral = DJConnectOrdinaryLiveActivityRegistration(operationID:"neutral",
        expiresAtMilliseconds:directActivitySample+90_000,updateScope:.neutralExistingActivity)
    #expect(DJConnectDirectActivityPlaybackPermission(presentationID:directActivityPresentation,
        generation:directActivityGeneration,receipt:neutral,at:time) == nil)
    #expect(snapshot.neutralActivityFreshness(at:time,systemStale:false) == nil)
    #expect(snapshot.neutral(at:time) == nil)
    #expect(frame.trackTimer?.lowerBound == frame.observedAt.addingTimeInterval(-42))
    #expect(frame.trackTimer?.upperBound == frame.observedAt.addingTimeInterval(138))
    #expect(try JSONDecoder().decode(DJConnectSessionSurfaceSnapshot.self, from:JSONEncoder().encode(snapshot)) == snapshot)
}

@Test func directActivityPlaybackRejectsOtherSchemasExtraFieldsAndImpossibleProgress() throws {
    let valid = directActivityWire()
    for (field, value) in [("schema","djc_activity_playback/2" as Any),("owner", "hidden"),("artwork_url","https://invalid.invalid"),
                           ("source_expires_at_ms",directActivitySample+120_001),("revision",false),
                           ("presentation_generation","other")] {
        var mutated = valid; mutated[field] = value
        #expect(throws: (any Error).self) { try decodeDirectActivityWire(mutated) }
    }
    let base = try #require(valid["playback"] as? [String:Any])
    for (field, value) in [("artwork","some pixels" as Any),("position_ms",-1),("duration_ms",0),("position_ms",180_001),
                           ("is_playing",1),("title","hidden\u{202E}"),("title",String(repeating:"é",count:129)),
                           ("item_id","legacy-id")] {
        var mutated = valid, track = base; track[field] = value; mutated["playback"] = track
        #expect(throws: (any Error).self) { try decodeDirectActivityWire(mutated) }
    }
    var paused = valid, track = base; track["is_playing"] = false; paused["playback"] = track
    #expect(try decodeDirectActivityWire(paused).directActivityPlayback?.trackTimer == nil)
    var maximum = valid; track["title"] = String(repeating:"\"",count:256)
    track["artist"] = String(repeating:"é",count:128); maximum["playback"] = track
    let snapshot = try decodeDirectActivityWire(maximum)
    #expect(try JSONEncoder().encode(snapshot).count < 2_048)
}

@Test func directActivityPlaybackCannotBecomeWidgetOrCachedStatusAndClearClosesRendering() throws {
    let snapshot = try decodeDirectActivityWire(directActivityWire())
    let frame = try #require(snapshot.directActivityPlayback)
    let now = frame.observedAt
    let suite = "test.activity-playback." + UUID().uuidString
    let shared = try #require(UserDefaults(suiteName:suite))
    defer { shared.removePersistentDomain(forName:suite) }
    #expect(throws: (any Error).self) { try DJConnectSessionSurfaceSnapshot.replace(snapshot,in:shared) }
    shared.set(try JSONEncoder().encode(snapshot),forKey:DJConnectSessionSurfaceSnapshot.storageKey)
    #expect(DJConnectSessionSurfaceSnapshot.load(from:shared,at:now) == nil)
    let receipt = DJConnectOrdinaryLiveActivityRegistration(operationID:"fixture",
        expiresAtMilliseconds:directActivitySample+90_000,updateScope:.privateExistingActivityPlayback)
    let permit = try #require(DJConnectDirectActivityPlaybackPermission(presentationID:directActivityPresentation,
        generation:directActivityGeneration,receipt:receipt,at:now))
    DJConnectDirectActivityPlaybackPermission.replace(permit,in:shared)
    #expect(DJConnectDirectActivityPlaybackPermission.load(from:shared,at:now) == permit)
    DJConnectDirectActivityPlaybackPermission.replace(nil,in:shared)
    #expect(DJConnectDirectActivityPlaybackPermission.load(from:shared,at:now) == nil)
    let baseline = DJConnectSessionSurfaceSnapshot(observedAt:now)
    #expect(baseline.neutralActivityFreshness(at:now,systemStale:false) == now)
}

@Test func watchSmartStackLiveInventoryOutranksPreReadCallbackButFencesNewRotation() throws {
    let name = "watch-widget-live-inventory-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    typealias Token = DJConnectWatchWidgetPushToken
    func make(_ byte: UInt8, _ realm: DJConnectPushEnvironment) throws -> Token {
        try #require(Token(token: Data(repeating: byte, count: 32), extensionBundleID: Token.extensionBundleID,
                           widgetKinds: [Token.widgetKind], signedEnvironment: realm))
    }
    let old = try make(1, .production), inventory = try make(2, .production)
    let rotated = try make(3, .production), wrongRealm = try make(2, .sandbox)
    func select(_ framework: Token?, _ before: Token?, _ after: Token?) -> (token: Token, requiredCallback: Token?)? {
        Token.currentInventoryCandidate(matching: .production, framework: framework,
                                        callbackBeforeRead: before, callbackAfterRead: after)
    }
    try Token.replace(old, in: defaults)
    let selected = try #require(select(inventory, old, old))
    #expect(selected.token == inventory)
    #expect(inventory.matchesInventorySelection(in: defaults, requiredCallback: selected.requiredCallback))
    try Token.replace(inventory, in: defaults)
    #expect(inventory.matchesInventorySelection(in: defaults, requiredCallback: selected.requiredCallback))
    try Token.replace(rotated, in: defaults)
    #expect(!inventory.matchesInventorySelection(in: defaults, requiredCallback: selected.requiredCallback))
    #expect(select(inventory, old, rotated)?.token == rotated)
    #expect(select(nil, old, old) == nil)
    #expect(select(wrongRealm, old, old) == nil)
    #expect(select(inventory, wrongRealm, wrongRealm) == nil)
    #expect(select(inventory, old, wrongRealm) == nil)
    #expect(select(inventory, old, nil) == nil)
}
