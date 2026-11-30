import Foundation

/// Structural receipt only. This type is not Codable/persistable and cannot
/// grant publication. The actual authenticated channel, original owner/clock
/// capture and native SDK handle are mandatory independent inputs.
enum DirectRichResponse {
    struct Original: Sendable {
        let operationID: String; let purposeID: String; let surface: String; let sessionID: String
        let issuedMS: Int64; let expiresMS: Int64; let generation: String
        let readCredential: String; let assetCredential: String
        let profile: DirectRichRequest.Profile
        let activityAnchorID: String?
        let activityPurposeOffsetMS: Int64?
        fileprivate init(operationID: String, purposeID: String, surface: String, sessionID: String,
                         issuedMS: Int64, expiresMS: Int64, generation: String,
                         readCredential: String, assetCredential: String, profile: DirectRichRequest.Profile,
                         activityClock: ActivityClock?) {
            self.operationID = operationID; self.purposeID = purposeID; self.surface = surface; self.sessionID = sessionID
            self.issuedMS = issuedMS; self.expiresMS = expiresMS; self.generation = generation
            self.readCredential = readCredential; self.assetCredential = assetCredential
            self.profile = profile
            activityAnchorID = activityClock?.anchorID; activityPurposeOffsetMS = activityClock?.purposeOffsetMS
        }
    }
    struct Active: Sendable { let original: Original; let frame: DirectRichFrame; let activityClock: ActivityClock? }
    struct ActivityClock: Sendable {
        let anchorID: String
        let purposeOffsetMS: Int64
        private(set) var frameOffsetMS: Int64
        private(set) var contributionOffsetMS: Int64?
        private(set) var nowPlayingOffsetMS: Int64?
        private(set) var artworkOffsetsMS: [String: Int64]

        fileprivate init(wire: DirectRichWireJSON?, frame: DirectRichFrame, operationID: String) throws {
            let values = try DirectRichFrameShape.object(wire,
                ["anchor_id", "purpose_deadline_offset_ms", "frame_deadline_offset_ms", "contribution_deadline_offset_ms",
                 "now_playing_deadline_offset_ms", "artwork_deadline_offsets"])
            let expectedAnchor = try DirectRichWireJSON.array(["DJC-DIRECT-RICH-ACTIVITY-CLOCK-V1",
                frame.binding_id, operationID, frame.generation].map(DirectRichWireJSON.string)).digest()
            guard let anchor = values["anchor_id"]?.string, anchor == expectedAnchor,
                  let artwork = values["artwork_deadline_offsets"]?.array, artwork.count == frame.artwork.count
            else { throw invalid() }
            let purpose = try DirectRichFrameShape.integer(values["purpose_deadline_offset_ms"], minimum: 1, maximum: 28_800_000)
            let frameOffset = try DirectRichFrameShape.integer(values["frame_deadline_offset_ms"], minimum: 1, maximum: purpose)
            func offset(_ name: String, forPresentField present: Bool) throws -> Int64? {
                if !present {
                    guard values[name] == .null else { throw invalid() }
                    return nil
                }
                return try DirectRichFrameShape.integer(values[name], minimum: 1, maximum: frameOffset)
            }
            let contributionOffset = try offset("contribution_deadline_offset_ms", forPresentField: frame.contribution != nil)
            let nowPlayingOffset = try offset("now_playing_deadline_offset_ms", forPresentField: frame.now_playing != nil)
            var byAsset: [String: Int64] = [:]
            for (item, descriptor) in zip(artwork, frame.artwork) {
                let row = try DirectRichFrameShape.object(item, ["asset_id", "deadline_offset_ms"])
                guard let asset = row["asset_id"]?.string, asset == descriptor.asset_id, byAsset[asset] == nil,
                      let slotBound = descriptor.slot == "contribution" ? contributionOffset : nowPlayingOffset
                else { throw invalid() }
                byAsset[asset] = try DirectRichFrameShape.integer(row["deadline_offset_ms"], minimum: 1, maximum: slotBound)
            }
            anchorID = anchor; purposeOffsetMS = purpose; frameOffsetMS = frameOffset; artworkOffsetsMS = byAsset
            contributionOffsetMS = contributionOffset; nowPlayingOffsetMS = nowPlayingOffset
        }

        mutating func retainEarlierOffsets(for frame: DirectRichFrame,
            pin: (ActivityField, Int64) throws -> Int64) rethrows {
            frameOffsetMS = try pin(.frame(frame.frame_id), frameOffsetMS)
            if let story = frame.contribution, let offset = contributionOffsetMS {
                contributionOffsetMS = try pin(.contribution(story.moment_id, story.published_at), min(frameOffsetMS, offset))
            }
            if let track = frame.now_playing, let offset = nowPlayingOffsetMS {
                nowPlayingOffsetMS = try pin(.nowPlaying(track.item_id, track.observed_at), min(frameOffsetMS, offset))
            }
            for asset in frame.artwork {
                guard let offset = artworkOffsetsMS[asset.asset_id],
                      let slotBound = asset.slot == "contribution" ? contributionOffsetMS : nowPlayingOffsetMS else { continue }
                artworkOffsetsMS[asset.asset_id] = try pin(.artwork(asset.asset_id, asset.captured_at), min(slotBound, offset))
            }
        }
    }
    enum ActivityField: Hashable {
        case frame(String), contribution(String, String), nowPlaying(String, String), artwork(String, String)
    }
    struct Management: Sendable {
        let operationID: String; let purposeID: String; let surface: String
        let state: String; let issuedMS: Int64; let expiresMS: Int64
    }

    static func active(_ body: Data, request: DirectRichRequest, original: Original? = nil) throws -> Active {
        let authorize = request.operation == .authorize
        guard authorize || request.operation == .read, authorize == (original == nil) else { throw invalid() }
        var base: Set<String> = ["success", "contract_version", "profile_id", "operation_id", "request_sha256", "purpose_id", "surface", "state", "purpose_issued_at_ms", "purpose_expires_at_ms", "frame"]
        if request.profile == .activity { base.insert("activity_clock") }
        let fields = try DirectRichFrameShape.object(DirectRichWireJSON.parse(body, maximumBytes: 16384),
            authorize ? base.union(["read_credential", "asset_credential"]) : base)
        try common(fields, profile: request.profile)
        guard fields["state"] == .string("active"), fields["request_sha256"] == .string(request.sha256),
              let purpose = fields["purpose_id"]?.string, DirectRichRequest.isUUID(purpose),
              let operation = fields["operation_id"]?.string, DirectRichRequest.isUUID(operation),
              let surface = fields["surface"]?.string, ["widget", "live_activity"].contains(surface) else { throw invalid() }
        let (issued, expires) = try bounds(fields)
        let session: String
        if authorize {
            guard fields["operation_id"] == request.fields["operation_id"], fields["surface"] == request.fields["surface"],
                  request.fields["enabled"] == .bool(true), request.fields["os_snapshot_cache"] == .bool(true),
                  surface != "live_activity" || request.fields["locked_display"] == .bool(true),
                  let selected = request.fields["session_id"]?.string else { throw invalid() }
            session = selected
        } else {
            guard let original, purpose == original.purposeID, operation == original.operationID,
                  surface == original.surface, issued == original.issuedMS, expires == original.expiresMS,
                  request.profile == original.profile,
                  request.fields["purpose_id"] == .string(purpose) else { throw invalid() }
            session = original.sessionID
        }
        let frame = try DirectRichFrameShape.validate(try required(fields["frame"]), purpose: purpose, session: session, purposeExpiry: expires)
        let activityClock: ActivityClock?
        if request.profile == .activity {
            guard surface == "live_activity" else { throw invalid() }
            activityClock = try .init(wire: fields["activity_clock"], frame: frame, operationID: operation)
        } else { activityClock = nil }
        let receipt: Original
        if let original {
            guard frame.generation == original.generation, activityClock?.anchorID == original.activityAnchorID,
                  activityClock?.purposeOffsetMS == original.activityPurposeOffsetMS else { throw invalid() }
            receipt = original
        } else {
            guard let read = fields["read_credential"]?.string, let asset = fields["asset_credential"]?.string,
                  credential(read, family: "read"), credential(asset, family: "asset") else { throw invalid() }
            receipt = Original(operationID: operation, purposeID: purpose, surface: surface, sessionID: session,
                issuedMS: issued, expiresMS: expires, generation: frame.generation, readCredential: read,
                assetCredential: asset, profile: request.profile, activityClock: activityClock)
        }
        return Active(original: receipt, frame: frame, activityClock: activityClock)
    }

    static func management(_ body: Data, request: DirectRichRequest) throws -> Management {
        guard [.status, .withdraw].contains(request.operation) else { throw invalid() }
        let fields = try DirectRichFrameShape.object(DirectRichWireJSON.parse(body, maximumBytes: 16384),
            ["success", "contract_version", "profile_id", "operation_id", "purpose_id", "surface", "state", "purpose_issued_at_ms", "purpose_expires_at_ms"])
        try common(fields, profile: .original)
        guard fields["operation_id"] == request.fields["operation_id"], fields["surface"] == request.fields["surface"],
              let operation = fields["operation_id"]?.string, let purpose = fields["purpose_id"]?.string,
              DirectRichRequest.isUUID(purpose), let surface = fields["surface"]?.string,
              let state = fields["state"]?.string, ["active", "withdrawn", "expired", "unknown"].contains(state),
              request.operation != .withdraw || state == "withdrawn" else { throw invalid() }
        let (issued, expires) = try bounds(fields)
        return Management(operationID: operation, purposeID: purpose, surface: surface, state: state, issuedMS: issued, expiresMS: expires)
    }

    private static func common(_ fields: [String: DirectRichWireJSON], profile: DirectRichRequest.Profile) throws {
        guard fields["success"] == .bool(true), fields["contract_version"] == .integer(profile.version),
              fields["profile_id"] == .string(profile.rawValue) else { throw invalid() }
    }
    private static func bounds(_ fields: [String: DirectRichWireJSON]) throws -> (Int64, Int64) {
        let issued = try DirectRichFrameShape.integer(fields["purpose_issued_at_ms"], minimum: 1)
        let expires = try DirectRichFrameShape.integer(fields["purpose_expires_at_ms"], minimum: 1)
        guard expires > issued, expires - issued <= 28800000 else { throw invalid() }
        return (issued, expires)
    }
    private static func credential(_ value: String, family: String) -> Bool {
        let prefix = "djcrich\(family)_"
        return value.hasPrefix(prefix) && DirectRichRequest.matches(String(value.dropFirst(prefix.count)), "[A-Za-z0-9_-]{43}") &&
            value.last.map { "AEIMQUYcgkosw048".contains($0) } == true
    }
    private static func required<T>(_ value: T?) throws -> T { guard let value else { throw invalid() }; return value }
    private static func invalid() -> DJConnectError { .invalidResponse }
}
