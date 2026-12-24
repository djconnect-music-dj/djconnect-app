import Foundation
import Testing
@testable import DJConnectCore

@MainActor
struct WidgetReadCompletionTests {
    private func receipt(generation: String = "generation-1", platform: String = "ipados",
                         role: String = "widget", expires: Int64 = 10_000) -> DJConnectSurfacePushReceipt {
        .init(registration_id: "widget-registration", generation: generation, revision: 1,
              state: "registered", expires_at_ms: expires, token_role: role,
              platform: platform, cache_policy: "private,no-store")
    }

    private func authorization(for receipt: DJConnectSurfacePushReceipt,
                               scope: String = "online_widget_read_only") -> DJConnectOnlineWidgetReadAuthorization {
        .init(contract_version: 1, success: true, registration: receipt,
              credential: "djcwread_" + String(repeating: "a", count: 43),
              scope: scope, cache_policy: "private,no-store")
    }

    @Test func onlineWidgetReadRetainsExactRegistrationAndReadOnlyScope() {
        let expected = receipt()
        let grant = authorization(for: expected)
        #expect(grant.isValid)
        #expect(grant.matches(expected))
        #expect(!grant.matches(receipt(generation: "generation-2")))
        #expect(!grant.matches(receipt(platform: "watchos")))
        #expect(!grant.matches(receipt(role: "alert")))
        #expect(!grant.matches(receipt(expires: 10_001)))
        #expect(!authorization(for: expected, scope: "session_write").isValid)
        #expect(!authorization(for: receipt(expires: 0)).isValid)
    }

    @Test func suspendedWidgetStatusRequiresCurrentExactStoredRead() throws {
        let origin = try #require(URL(string: "https://example.test"))
        let other = try #require(URL(string: "https://other.example.test"))
        let stored = DJConnectWidgetOnlineRead.Record(origin: origin, sessionID: "session-1",
            environment: .sandbox, authorization: authorization(for: receipt()))
        func matches(_ item: DJConnectWidgetOnlineRead.Record, at now: Int64 = 9_999,
                     using expected: DJConnectSurfacePushReceipt? = nil) -> Bool {
            let comparison = expected ?? receipt()
            return item.matches(origin: origin, sessionID: "session-1", environment: .sandbox,
                platform: "ipados", coordinate: comparison.coordinate, expiry: comparison.expires_at_ms, now: now)
        }
        #expect(matches(stored))
        #expect(!matches(stored, at: 10_000))
        #expect(!matches(stored, using: receipt(generation: "generation-2")))
        #expect(!matches(stored, using: receipt(expires: 9_999)))
        #expect(!matches(.init(origin: other, sessionID: "session-1", environment: .sandbox, authorization: stored.authorization)))
        #expect(!matches(.init(origin: origin, sessionID: "session-2", environment: .sandbox, authorization: stored.authorization)))
        #expect(!matches(.init(origin: origin, sessionID: "session-1", environment: .production, authorization: stored.authorization)))
        #expect(!matches(.init(origin: origin, sessionID: "session-1", environment: .sandbox,
                               authorization: authorization(for: receipt(platform: "watchos")))))
        #expect(!matches(.init(origin: origin, sessionID: "session-1", environment: .sandbox,
                               authorization: authorization(for: receipt(), scope: "session_write"))))
    }

    @Test func onlyCurrentOrTemporaryOnlineResultsRequestEarlyRefresh() throws {
        let now = Date()
        typealias Outcome = DJConnectWidgetOnlineRead.Result
        #expect(Outcome.unconfirmed.refreshDate(at: now) == nil)
        #expect(Outcome.unavailable.refreshDate(at: now) == nil)
        #expect(Outcome.temporarilyUnavailable.refreshDate(at: now) == now.addingTimeInterval(60))
        let projection = try passiveCurrentWidgetV4().passive_session
        let date = Date()
        let cache = try DJConnectPassiveSurfaceCache(projection: projection, at: date)
        let first = try #require(projection.deadlines.first)
        let refresh = try #require(Outcome.widget(cache).refreshDate(at: date))
        #expect(refresh > date && refresh < first)
        #expect(first.timeIntervalSince(refresh) <= 15)
        let last = try #require(projection.deadlines.last)
        #expect(Outcome.widget(cache).refreshDate(at: last) == nil)
    }

    @Test func onlineWidgetRequestsFreshReadAtValidatedTrackEndWithoutChangingExpiry() throws {
        func sample(state: String = "playing", position: Int = 142_000,
                    retainShortContribution: Bool = false) throws -> DJConnectPassiveSurfaceCache {
            let frame = try passiveCurrentWidgetV4 { projection in
                if !retainShortContribution {
                    projection["contribution"] = NSNull()
                    projection["contribution_status"] = ["state": "stale", "reason": "expired"]
                }
                projection["playback_state"] = state
                var track = projection["now_playing"] as? [String: Any] ?? [:]
                var progress = track["progress"] as? [String: Any] ?? [:]
                progress["playback_state"] = state
                progress["position_ms"] = position
                progress["duration_ms"] = 195_000
                track["progress"] = progress
                projection["now_playing"] = track
            }.passive_session
            return try DJConnectPassiveSurfaceCache(projection: frame, at: Date())
        }
        typealias Outcome = DJConnectWidgetOnlineRead.Result
        let playing = try sample()
        let track = try #require(playing.projection.now_playing)
        let observed = try #require(DJConnectHistoryEntry.date(track.observed_at))
        let expectedEnd = observed.addingTimeInterval(53)
        let expiry = try #require(playing.projection.deadlines.first)
        let result = Outcome.widget(playing)
        #expect(result.refreshDate(at: playing.receivedAt.addingTimeInterval(10)) == expectedEnd)
        #expect(result.refreshDate(at: expectedEnd) == expiry.addingTimeInterval(-15))
        #expect(playing.projection.currentPlayback(at: expiry) == nil)
        #expect(result.refreshDate(at: expiry.addingTimeInterval(2)) == nil)

        for sample in try [sample(state: "paused"), sample(position: -1), sample(position: 0),
                           sample(position: 195_000), sample(retainShortContribution: true)] {
            let first = try #require(sample.projection.deadlines.first)
            let lead = min(15, first.timeIntervalSince(sample.receivedAt) / 4)
            #expect(Outcome.widget(sample).refreshDate(at: sample.receivedAt) == first.addingTimeInterval(-lead))
        }
    }

    @Test func validSmartStackPlaybackRequestsRefreshBeforeExpiry() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/watch-widget-v2-core-wire.json")
        let bytes = try Data(contentsOf: url)
        let projection = try JSONDecoder().decode(DJConnectWatchWidgetProjection.self, from: bytes)
        let now = try #require(DJConnectHistoryEntry.date(projection.as_of))
        let expiry = try #require(DJConnectHistoryEntry.date(projection.expires_at))
        let cache = try DJConnectWatchWidgetCache(projection: projection, at: now)
        let online = DJConnectWidgetOnlineRead.Result.watch(cache)
        let refreshAt = try #require(online.refreshDate(at: now))
        #expect(refreshAt == expiry.addingTimeInterval(-15))
        #expect(online.refreshDate(at: expiry) == nil)
    }

    @Test func storedWidgetReadRequiresPairedHTTPSRoot() throws {
        let https = try #require(URL(string: "https://example.test"))
        let path = try #require(URL(string: "https://example.test/subpath"))
        let grant = authorization(for: receipt())
        #expect(DJConnectWidgetOnlineRead.Record(origin: https, sessionID: "session-1",
                                                 environment: .sandbox, authorization: grant).valid)
        #expect(!DJConnectWidgetOnlineRead.Record(origin: path, sessionID: "session-1",
                                                  environment: .sandbox, authorization: grant).valid)
        #expect(!DJConnectWidgetOnlineRead.Record(origin: https, sessionID: "",
                                                  environment: .sandbox, authorization: grant).valid)
    }

    @Test func simultaneousWidgetTimelinesShareOneReadAndLaterCallsRequireFreshAdmission() async {
        let flight = DJConnectWidgetOnlineRead.TimelineReadFlight()
        let scope = Data([1])
        var reads = 0
        let first = flight.start(scope: scope) {
            reads += 1
            return .temporarilyUnavailable
        }
        let sameScope = flight.start(scope: scope) {
            reads += 100
            return .unconfirmed
        }
        _ = await first.value
        _ = await sameScope.value
        #expect(reads == 1)

        let later = flight.start(scope: scope) {
            reads += 1
            return .unconfirmed
        }
        _ = await later.value
        #expect(reads == 2)
    }

    @Test func newWidgetAuthorityCancelsOnlyTheEarlierSharedRead() async {
        let flight = DJConnectWidgetOnlineRead.TimelineReadFlight()
        let old = flight.start(scope: Data([1])) {
            Task.isCancelled ? .unconfirmed : .temporarilyUnavailable
        }
        let new = flight.start(scope: Data([2])) {
            Task.isCancelled ? .unconfirmed : .temporarilyUnavailable
        }
        let oldResult = await old.value
        let newResult = await new.value
        guard case .unconfirmed = oldResult, case .temporarilyUnavailable = newResult else {
            Issue.record("A changed widget scope did not cancel its previous in-flight read")
            return
        }
    }

    @Test func visiblePushRegistrationRetriesOnlyTemporaryFailures() {
        #expect(DJConnectError.server(statusCode: 503, message: nil).isRetryableVisiblePushRegistrationFailure)
        #expect(DJConnectError.server(statusCode: 400, message: "push_registration_scope_changed").isRetryableVisiblePushRegistrationFailure)
        #expect(DJConnectError.network(message: "", code: .timedOut).isRetryableVisiblePushRegistrationFailure)
        #expect(!DJConnectError.server(statusCode: 403, message: "invalid_bootstrap_proof").isRetryableVisiblePushRegistrationFailure)
        #expect(!DJConnectError.authStale(statusCode: 401, message: nil).isRetryableVisiblePushRegistrationFailure)
        #expect(!DJConnectError.invalidResponse.isRetryableVisiblePushRegistrationFailure)
    }

    @Test func hostOrTestProcessCannotDispatchExtensionOnlyRead() async {
        let outcome = await DJConnectWidgetOnlineRead.read()
        guard case .unavailable = outcome else {
            Issue.record("Widget online read attempted outside its signed extension")
            return
        }
    }
}
