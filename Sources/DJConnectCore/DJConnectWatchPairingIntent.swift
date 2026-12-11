import Foundation

/// Installation-local companion correlation, never a backend owner or grant.
/// A reset rotates this intent even when the Watch device ID remains unchanged.
public struct DJConnectWatchPairingIntent: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let deviceID: String
    public let identifier: String
    public let pairCode: String
    public var description: String { "WatchPairingIntent(redacted)" }
    public var debugDescription: String { description }
    public init?(deviceID: String, identifier: String, pairCode: String) {
        guard deviceID.hasPrefix("djconnect-watchos-"), deviceID.utf8.count <= 256,
              UUID(uuidString: identifier)?.uuidString.lowercased() == identifier,
              pairCode.utf8.count == 6, pairCode.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        self.deviceID = deviceID; self.identifier = identifier; self.pairCode = pairCode
    }
    public static func load(defaults: UserDefaults, deviceID: String, pairCode: String,
                            reset: Bool = false) -> Self? {
        let key = "DJConnectWatchCompanionPairingIntent"
        let identifier: String
        if reset || defaults.object(forKey: key) == nil {
            identifier = UUID().uuidString.lowercased()
            defaults.set(identifier, forKey: key)
        } else { identifier = defaults.string(forKey: key) ?? "" }
        guard defaults.string(forKey: key) == identifier else { return nil }
        return Self(deviceID: deviceID, identifier: identifier, pairCode: pairCode)
    }
    /// Validate the exact receiver/intent before any credential-store write.
    /// Old companions without correlation cannot deliver a new credential.
    @discardableResult public func receive(deviceID: String?, identifier: String?, pairCode: String?,
                                            token: String?, existingToken: String? = nil,
                                            save: (String) throws -> Void) throws -> Bool {
        guard deviceID == self.deviceID, identifier == self.identifier, pairCode == self.pairCode,
              let token, !token.isEmpty, token.utf8.count <= 16_384,
              existingToken.map({ $0 == token }) ?? true else { return false }
        try save(token)
        return true
    }
}

/// The HA setup secret and the Watch's installation-local correlation are
/// independent. A QR code must never overwrite the receiver's original intent.
public struct DJConnectWatchPairingSetup: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let receiver: DJConnectWatchPairingIntent
    public let homeAssistantPairCode: String
    public var description: String { "WatchPairingSetup(redacted)" }
    public var debugDescription: String { description }
    public init?(receiver: DJConnectWatchPairingIntent, homeAssistantPairCode: String) {
        guard homeAssistantPairCode.utf8.count == 6,
              homeAssistantPairCode.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        self.receiver = receiver
        self.homeAssistantPairCode = homeAssistantPairCode
    }
    public static func recoverLegacyConfirmed(receiver: DJConnectWatchPairingIntent,
        stored: DJConnectWatchPairingIntent, separatedCode: String?, confirmed: Bool, hasStoredToken: Bool) -> Self? {
        guard confirmed, hasStoredToken, separatedCode == nil,
              receiver.deviceID == stored.deviceID, receiver.identifier == stored.identifier,
              receiver.pairCode != stored.pairCode else { return nil }
        return Self(receiver: receiver, homeAssistantPairCode: stored.pairCode)
    }
}

/// A stored WatchConnectivity context carries only this opaque notice. The
/// pairing result is pulled over an interactive request, never read from it.
public struct DJConnectWatchPairingResultNotice: Codable, Equatable, Sendable {
    public static let contextKey = "watch_proxy_pair_result_notice"
    public var noticeID: UUID
    public init(noticeID: UUID = UUID()) { self.noticeID = noticeID }
}

public struct DJConnectWatchPairingResultRequest: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private static let wireKind = "djconnect.watchPairingResultPull.v1"
    private var kind = wireKind
    public var noticeID: UUID
    public var deviceID: String
    public var intentID: String
    public var pairCode: String
    public var description: String { "WatchPairingResultRequest(redacted)" }
    public var debugDescription: String { description }
    public var receiver: DJConnectWatchPairingIntent? {
        guard kind == Self.wireKind else { return nil }
        return .init(deviceID: deviceID, identifier: intentID, pairCode: pairCode)
    }
    public init(notice: DJConnectWatchPairingResultNotice, receiver: DJConnectWatchPairingIntent) {
        noticeID = notice.noticeID
        deviceID = receiver.deviceID
        intentID = receiver.identifier
        pairCode = receiver.pairCode
    }
}

/// A process-local, monotonic lease. No credential can be exported from a
/// stale notice, another enrollment or a different foreground owner.
public struct DJConnectWatchPairingResultLease: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let notice = DJConnectWatchPairingResultNotice()
    private let receiver: DJConnectWatchPairingIntent
    private let generation: UUID
    private let token: String
    private let origin: String
    private let deadline: ContinuousClock.Instant
    private let encodedResult: Data
    public var description: String { "WatchPairingResultLease(redacted)" }
    public var debugDescription: String { description }
    public init(receiver: DJConnectWatchPairingIntent, generation: UUID, token: String, origin: String,
                encodedResult: Data, now: ContinuousClock.Instant) {
        self.receiver = receiver; self.generation = generation; self.token = token; self.origin = origin
        self.encodedResult = encodedResult; self.deadline = now.advanced(by: .seconds(90))
    }
    public func noticeIfCurrent(receiver: DJConnectWatchPairingIntent?, generation: UUID,
        token: String?, origin: String?, foreground: Bool, now: ContinuousClock.Instant) -> DJConnectWatchPairingResultNotice? {
        guard foreground, now < deadline, receiver == self.receiver, generation == self.generation,
              !self.token.isEmpty, token == self.token, !self.origin.isEmpty, origin == self.origin else { return nil }
        return notice
    }
    public func reply(to request: DJConnectWatchPairingResultRequest, receiver: DJConnectWatchPairingIntent?,
        generation: UUID, token: String?, origin: String?, foreground: Bool, now: ContinuousClock.Instant) -> Data? {
        guard request.receiver == self.receiver, request.noticeID == notice.noticeID,
              noticeIfCurrent(receiver: receiver, generation: generation, token: token, origin: origin,
                              foreground: foreground, now: now) != nil else { return nil }
        return encodedResult
    }
}

/// The commit is synchronous on the same actor as the final owner check. A late
/// success/error after cancellation or context ABA cannot mutate UI or emit a token.
@MainActor public enum DJConnectWatchPairingReadback {
    @discardableResult public static func perform(isCurrent: () -> Bool,
        read: () async throws -> Void, commit: () -> Void) async throws -> Bool {
        guard !Task.isCancelled, isCurrent() else { return false }
        do { try await read() }
        catch {
            guard !Task.isCancelled, isCurrent() else { return false }
            throw error
        }
        guard !Task.isCancelled, isCurrent() else { return false }
        commit()
        return true
    }
}
