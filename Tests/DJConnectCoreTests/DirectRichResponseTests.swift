import Foundation
import Testing
@testable import DJConnectCore

@Suite struct DirectRichResponseTests {
    private func fixture() throws -> [String: DirectRichWireJSON] {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: DirectRichResponseFixtureAnchor.self)
        #endif
        let url = try #require(bundle.url(forResource: "direct-rich-synthetic-responses", withExtension: "json", subdirectory: "Fixtures")
            ?? bundle.url(forResource: "direct-rich-synthetic-responses", withExtension: "json"))
        return try #require(DirectRichWireJSON.parse(Data(contentsOf: url), maximumBytes: 65536).object)
    }
    private func request(_ name: String, _ operation: DirectRichRequest.Operation) throws -> DirectRichRequest {
        try DirectRichRequest(operation: operation, originalBody: try #require(fixture()[name]).canonicalData())
    }
    private func authorization() throws -> DirectRichResponse.Active {
        try DirectRichResponse.active(try #require(fixture()["authorize_response"]).canonicalData(), request: request("authorize_request", .authorize))
    }
    private func mutate(_ name: String, _ change: (inout [String: DirectRichWireJSON]) throws -> Void) throws -> Data {
        var fields = try #require(fixture()[name]?.object); try change(&fields)
        return try DirectRichWireJSON.object(fields).canonicalData()
    }

    private func activity(_ name: String, _ operation: DirectRichRequest.Operation,
                          changes: (inout [String: DirectRichWireJSON]) -> Void = { _ in }) throws -> (DirectRichRequest, Data) {
        let packet = try fixture()
        let request = try DirectRichRequest(operation: operation, profile: .activity,
            fields: try #require(packet["\(name)_request"]?.object))
        let body = try mutate("\(name)_response") { fields in
            let frame = try #require(fields["frame"]?.object)
            let binding = try #require(frame["binding_id"])
            let generation = try #require(frame["generation"])
            let operationID = try #require(fields["operation_id"])
            let anchor = try DirectRichWireJSON.array([.string("DJC-DIRECT-RICH-ACTIVITY-CLOCK-V1"),
                binding, operationID, generation]).digest()
            var clock: [String: DirectRichWireJSON] = ["anchor_id": .string(anchor), "purpose_deadline_offset_ms": .integer(28_800_000),
                "frame_deadline_offset_ms": .integer(120_000), "contribution_deadline_offset_ms": .integer(115_000),
                "now_playing_deadline_offset_ms": .integer(118_000), "artwork_deadline_offsets": .array([])]
            changes(&clock)
            fields["activity_clock"] = .object(clock)
            fields["contract_version"] = .integer(2)
            fields["profile_id"] = .string(DirectRichRequest.Profile.activity.rawValue)
            fields["request_sha256"] = .string(request.sha256)
        }
        return (request, body)
    }

    @Test func activityClockIsTiedToTheSameOriginalAcrossReads() throws {
        let (authorize, firstBody) = try activity("authorize", .authorize)
        let first = try DirectRichResponse.active(firstBody, request: authorize)
        let (read, nextBody) = try activity("read", .read)
        let next = try DirectRichResponse.active(nextBody, request: read, original: first.original)
        #expect(next.activityClock?.anchorID == first.activityClock?.anchorID)
        #expect(next.activityClock?.purposeOffsetMS == 28_800_000)
        #expect(next.activityClock?.nowPlayingOffsetMS == 118_000)
        #expect(next.original.profile == .activity)
        #expect(throws: (any Error).self) {
            _ = try DirectRichResponse.active(nextBody, request: request("read_request", .read), original: first.original)
        }
    }

    @Test func activityRejectsUnknownClockBoundMissingFieldAndAlienArtwork() throws {
        let invalid: [[String: DirectRichWireJSON]] = [
            ["anchor_id": .string(String(repeating: "a", count: 64))],
            ["now_playing_deadline_offset_ms": .null],
            ["contribution_deadline_offset_ms": .integer(120_001)],
            ["rho_min": .integer(1)],
            ["artwork_deadline_offsets": .array([.object(["asset_id": .string("alien-asset"), "deadline_offset_ms": .integer(1000)])])]
        ]
        for changes in invalid {
            let (request, changed) = try activity("authorize", .authorize) { $0.merge(changes) { _, new in new } }
            #expect(throws: (any Error).self) { _ = try DirectRichResponse.active(changed, request: request) }
        }
        let (authorize, firstBody) = try activity("authorize", .authorize)
        let first = try DirectRichResponse.active(firstBody, request: authorize)
        let (read, shorterPurpose) = try activity("read", .read) { $0["purpose_deadline_offset_ms"] = .integer(28_799_999) }
        #expect(throws: (any Error).self) { _ = try DirectRichResponse.active(shorterPurpose, request: read, original: first.original) }
    }

    @Test func activityProfileCannotEnterWidgetOrManagement() throws {
        var widget = try #require(fixture()["authorize_request"]?.object)
        widget["surface"] = .string("widget")
        #expect(throws: (any Error).self) { _ = try DirectRichRequest(operation: .authorize, profile: .activity, fields: widget) }
        let status = try #require(fixture()["status_request"]?.object)
        #expect(throws: (any Error).self) { _ = try DirectRichRequest(operation: .status, profile: .activity, fields: status) }
    }

    @Test func repeatedObservationsKeepEachEarlierOriginalOffset() throws {
        let (authorize, firstBody) = try activity("authorize", .authorize) {
            $0["frame_deadline_offset_ms"] = .integer(100_000)
            $0["contribution_deadline_offset_ms"] = .integer(98_000)
            $0["now_playing_deadline_offset_ms"] = .integer(99_000)
        }
        let first = try DirectRichResponse.active(firstBody, request: authorize)
        let (read, laterBody) = try activity("read", .read)
        let later = try DirectRichResponse.active(laterBody, request: read, original: first.original)
        var pins: [DirectRichResponse.ActivityField: Int64] = [:]
        func pin(_ field: DirectRichResponse.ActivityField, _ offset: Int64) -> Int64 {
            let earlier = min(pins[field] ?? offset, offset)
            pins[field] = earlier
            return earlier
        }
        var initial = try #require(first.activityClock)
        var repeated = try #require(later.activityClock)
        initial.retainEarlierOffsets(for: first.frame, pin: pin)
        repeated.retainEarlierOffsets(for: later.frame, pin: pin)
        #expect(repeated.frameOffsetMS == 100_000)
        #expect(repeated.contributionOffsetMS == 98_000)
        #expect(repeated.nowPlayingOffsetMS == 99_000)
    }

    @Test func fullResearchGraphAndOriginalBoundsSurviveRead() throws {
        let first = try authorization()
        let next = try DirectRichResponse.active(try #require(fixture()["read_response"]).canonicalData(), request: request("read_request", .read), original: first.original)
        let story = try #require(next.frame.contribution)
        #expect(story.sources?.count == 1)
        #expect(story.sources?.first?.revision_url == "https://en.wikipedia.org/w/index.php?oldid=1")
        #expect(story.expression_license?.attribution_required == true)
        #expect(story.expression_license?.adapted == true)
        #expect(!story.rights.external_relay && !story.rights.watch_replication)
        #expect(next.original.issuedMS == first.original.issuedMS && next.original.expiresMS == first.original.expiresMS)
        #expect(next.frame.now_playing?.track.unicodeScalars.map(\.value) == "Track e\u{301} 🎵".unicodeScalars.map(\.value))
    }

    @Test(arguments: ["purpose_id", "operation_id", "request_sha256", "surface", "purpose_issued_at_ms", "purpose_expires_at_ms"])
    func readCannotReplaceOriginalScopeOrDeadline(_ key: String) throws {
        let original = try authorization().original
        let changed = try mutate("read_response") { fields in
            switch fields[key] {
            case .integer(let n): fields[key] = .integer(n + 1)
            default: fields[key] = .string(key == "surface" ? "widget" : "22222222-2222-4222-8222-222222222222")
            }
        }
        #expect(throws: (any Error).self) { _ = try DirectRichResponse.active(changed, request: request("read_request", .read), original: original) }
    }

    @Test func everyFrameObjectRejectsUnknownFieldsAndHashSubstitution() throws {
        let packet = try fixture()
        let response = try #require(packet["authorize_response"]?.object)
        let frame = try #require(response["frame"])
        func altered(_ value: DirectRichWireJSON) -> [DirectRichWireJSON] {
            switch value {
            case .object(let fields):
                var extra = fields; extra["unowned_extra"] = .bool(true)
                var results: [DirectRichWireJSON] = [.object(extra)]
                for (key, child) in fields {
                    for changed in altered(child) { var copy = fields; copy[key] = changed; results.append(.object(copy)) }
                }
                return results
            case .array(let values):
                return values.enumerated().flatMap { index, child in altered(child).map { changed in var copy = values; copy[index] = changed; return .array(copy) } }
            default: return []
            }
        }
        let mutations = altered(frame)
        #expect(mutations.count >= 10)
        for mutation in mutations {
            var fields = try #require(mutation.object)
            fields.removeValue(forKey: "frame_id")
            let hash = try DirectRichWireJSON.object(fields).digest()
            fields["frame_id"] = .string(hash)
            var body = response; body["frame"] = .object(fields)
            #expect(throws: (any Error).self) { _ = try DirectRichResponse.active(DirectRichWireJSON.object(body).canonicalData(), request: request("authorize_request", .authorize)) }
        }
        let alteredHash = try mutate("authorize_response") { root in
            var frame = try #require(root["frame"]?.object); frame["frame_id"] = .string(String(repeating: "a", count: 64)); root["frame"] = .object(frame)
        }
        #expect(throws: (any Error).self) { _ = try DirectRichResponse.active(alteredHash, request: request("authorize_request", .authorize)) }
    }

    @Test func managementIsNotAnActiveReceiptOrCredentialRecovery() throws {
        let data = try #require(fixture()["status_response"]).canonicalData()
        let state = try DirectRichResponse.management(data, request: request("status_request", .status))
        #expect(state.state == "active")
        #expect(throws: (any Error).self) { _ = try DirectRichResponse.active(data, request: request("authorize_request", .authorize)) }
        #expect(throws: (any Error).self) { _ = try DirectRichResponse.management(data, request: request("withdraw_request", .withdraw)) }
        let withdrawn = try mutate("status_response") { $0["state"] = .string("withdrawn") }
        #expect(try DirectRichResponse.management(withdrawn, request: request("withdraw_request", .withdraw)).state == "withdrawn")
    }

    @Test func negativeConsentCannotAcceptActiveAuthorizeReply() throws {
        var intent = try #require(fixture()["authorize_request"]?.object); intent["enabled"] = .bool(false)
        let request = try DirectRichRequest(operation: .authorize, originalBody: DirectRichWireJSON.object(intent).canonicalData())
        let body = try mutate("authorize_response") { $0["request_sha256"] = .string(request.sha256) }
        #expect(throws: (any Error).self) { _ = try DirectRichResponse.active(body, request: request) }
    }

    @Test func sourceExpiryCannotExceedFrameEvenByOneFractionalDigit() throws {
        let changed = try mutate("authorize_response") { root in
            var frame = try #require(root["frame"]?.object)
            var music = try #require(frame["now_playing"]?.object)
            music["observed_at"] = .string("2026-10-31T10:00:01+00:00")
            music["expires_at"] = .string("2026-10-31T10:02:00.000001+00:00")
            frame["now_playing"] = .object(music); frame.removeValue(forKey: "frame_id")
            frame["frame_id"] = .string(try DirectRichWireJSON.object(frame).digest()); root["frame"] = .object(frame)
        }
        #expect(throws: (any Error).self) { _ = try DirectRichResponse.active(changed, request: request("authorize_request", .authorize)) }
    }

    @Test func actualNonWikipediaEmptyRevisionIsPreservedWithoutFabrication() throws {
        let changed = try mutate("authorize_response") { root in
            var frame = try #require(root["frame"]?.object)
            var story = try #require(frame["contribution"]?.object)
            var attribution = try #require(story["source_attribution"]?.object)
            attribution["provider"] = .string("MusicBrainz"); attribution["revision_url"] = .string("")
            story["source_attribution"] = .object(attribution)
            var sources = try #require(story["sources"]?.array)
            var source = try #require(sources[0].object)
            source["provider"] = .string("MusicBrainz"); source["revision_url"] = .string("")
            sources[0] = .object(source); story["sources"] = .array(sources)
            frame["contribution"] = .object(story); frame.removeValue(forKey: "frame_id")
            frame["frame_id"] = .string(try DirectRichWireJSON.object(frame).digest()); root["frame"] = .object(frame)
        }
        let value = try DirectRichResponse.active(changed, request: request("authorize_request", .authorize))
        #expect(value.frame.contribution?.sources?.first?.revision_url == "")
        #expect(value.frame.contribution?.source_attribution["revision_url"] == "")
    }
}
private final class DirectRichResponseFixtureAnchor: NSObject {}
