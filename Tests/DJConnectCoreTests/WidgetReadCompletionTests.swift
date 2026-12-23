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

    @Test func hostOrTestProcessCannotDispatchExtensionOnlyRead() async {
        let outcome = await DJConnectWidgetOnlineRead.read()
        guard case .unavailable = outcome else {
            Issue.record("Widget online read attempted outside its signed extension")
            return
        }
    }
}
