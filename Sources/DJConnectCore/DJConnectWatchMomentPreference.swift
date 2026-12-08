import Foundation

/// Deliberate Watch Moments preference. The reply acknowledges signed intent
/// only; it is not the independent native recipient or notification proof.
public enum DJConnectWatchMomentPreference {
    static let path = "/api/djconnect/v1/push/native/watch-moments/preference"
    static let role = "watch_moment_alert"
    private static let maxInteger: Int64 = 9_007_199_254_740_991

    public enum Failure: Error, Equatable, Sendable {
        case notCurrent, unavailable, conflict, outcomeUnknown, invalid
    }

    /// Backup/UI metadata, never a credential, enrollment or replay authority.
    /// A remembered OFF can hide stale readback; it must not initiate a POST.
    public struct Intent: Equatable, Codable, Sendable {
        public let pairScope: String
        public let operationID: String
        public let enabled: Bool

        public init(pairScope: String, operationID: String, enabled: Bool) {
            self.pairScope = pairScope
            self.operationID = operationID
            self.enabled = enabled
        }

        public func matches(pairScope scope: String) -> Bool {
            pairScope == scope && Self.validateDigest(pairScope) && DJConnectWatchMomentPreference.id(operationID)
        }

        private static func validateDigest(_ value: String) -> Bool {
            value.range(of:#"\A[0-9a-f]{64}\z"#,options:.regularExpression) != nil
        }

        /// A local OFF remains a fence even when a previous server ON reply
        /// arrives late, or while the current pair's signed read is unavailable.
        public func allowsConfirmedOn(_ receipt: Receipt?, currentPairScope: String) -> Bool {
            matches(pairScope:currentPairScope) && enabled && receipt?.operationID == operationID && receipt?.isOn == true
        }
    }

    public struct Receipt: Equatable, Sendable, Decodable {
        private let version: Int
        private let scope: String
        private let state: String
        public let revision: Int64
        public let operationID: String?
        public let enabled: Bool
        public let sealed: Bool
        public var isOn: Bool { enabled && !sealed }

        enum CodingKeys: String, CodingKey {
            case version, scope, state, revision, enabled, sealed
            case operationID = "operation_id"
        }

        static func parse(_ raw: Data) throws -> Self {
            guard raw.count <= 1_024 else { throw Failure.invalid }
            try DJConnectSurfacePushJSON.validate(raw)
            guard let object = try JSONSerialization.jsonObject(with:raw) as? [String:Any],
                  Set(object.keys) == ["version","scope","state","revision","operation_id","enabled","sealed"]
            else { throw Failure.invalid }
            let record = try JSONDecoder().decode(Self.self,from:raw)
            guard record.version == 1, record.scope == role, record.state == "confirmed",
                  (0...maxInteger).contains(record.revision), !record.enabled || !record.sealed,
                  record.revision == 0 ? (record.operationID == nil && !record.enabled && !record.sealed) : record.operationID.map(actorID) == true
            else { throw Failure.invalid }
            return record
        }
    }

    struct Write: Equatable, Sendable {
        let operationID: String
        let expectedRevision: Int64
        let enabled: Bool

        func encode() throws -> Data {
            guard id(operationID), (0..<maxInteger).contains(expectedRevision) else { throw Failure.invalid }
            return try JSONSerialization.data(withJSONObject:["version":1,"scope":role,
                "operation_id":operationID,"expected_revision":expectedRevision,"enabled":enabled],options:.sortedKeys)
        }

        func accepts(_ response: Receipt) -> Bool {
            (0..<maxInteger).contains(expectedRevision) && response.revision == expectedRevision + 1 &&
                response.operationID == operationID && response.enabled == enabled && (!enabled || !response.sealed)
        }
    }

    @MainActor static func change(_ intent: Intent, offFenceRevision: Int64? = nil,
        isCurrent: @MainActor () -> Bool,
        read: @MainActor () async throws -> Receipt,
        post: @MainActor (Write) async throws -> Receipt
    ) async throws -> Receipt {
        func check() throws {
            try Task.checkCancellation()
            guard isCurrent() else { throw Failure.notCurrent }
        }
        try check()
        let baseline: Receipt?
        do { baseline = try await read() }
        catch {
            // An explicit OFF may still latch Core's fail-closed fence:
            // a previously authenticated revision is comparison only and
            // requires the same current pair. Never do this for ON.
            try check()
            if let failure = error as? Failure, failure == .notCurrent { throw failure }
            guard !intent.enabled, let revision = offFenceRevision, (0..<maxInteger).contains(revision)
            else { throw error }
            baseline = nil
        }
        try check()
        // A fresh user OFF is a CAS fence even if the last read still looks
        // disabled, because an older ON may already have crossed the network.
        guard !intent.enabled || baseline?.sealed == false, id(intent.operationID),
              let revision = baseline?.revision ?? offFenceRevision, (0..<maxInteger).contains(revision)
        else { throw Failure.unavailable }
        let write = Write(operationID:intent.operationID,expectedRevision:revision,enabled:intent.enabled)
        do {
            let committed = try await post(write)
            try check()
            guard write.accepts(committed) else { throw Failure.invalid }
            return committed
        } catch {
            try check()
            // Never replay the POST after an uncertain or invalid response.
            // A read restores only this exact confirmed operation.
            let observed = try await read()
            try check()
            guard write.accepts(observed) else { throw Failure.outcomeUnknown }
            return observed
        }
    }

    private static func actorID(_ value: String) -> Bool {
        value.range(of:#"\A[A-Za-z0-9._~-]{1,160}\z"#,options:.regularExpression) != nil
    }

    private static func id(_ value: String) -> Bool {
        value.range(of:#"\A[A-Za-z0-9_-]{1,128}\z"#,options:.regularExpression) != nil
    }
}
