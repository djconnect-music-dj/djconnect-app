import SwiftUI
import DJConnectCore

/// Ephemeral render preparation only. Core remains the history and retention authority.
final class SessionTimelineRenderEntry: Equatable, Identifiable {
    let entry: DJConnectHistoryEntry
    let occurredAt: Date?
    let deadline: Date?
    let artworkDeadline: Date?
    let message: DJConnectAskDJMessage
    init(entry: DJConnectHistoryEntry, occurredAt: Date?, deadline: Date?, artworkDeadline: Date?, message: DJConnectAskDJMessage) {
        self.entry = entry
        self.occurredAt = occurredAt
        self.deadline = deadline
        self.artworkDeadline = artworkDeadline
        self.message = message
    }

    static func == (left: SessionTimelineRenderEntry, right: SessionTimelineRenderEntry) -> Bool {
        left === right || (left.entry == right.entry && left.occurredAt == right.occurredAt &&
            left.deadline == right.deadline && left.artworkDeadline == right.artworkDeadline &&
            left.message == right.message)
    }

    var id: String { entry.id }
    func isRetained(at date: Date) -> Bool {
        !entry.entryID.isEmpty && !entry.sessionID.isEmpty && entry.order > 0 &&
        occurredAt != nil && deadline.map { $0 > date } == true
    }
}

@MainActor final class SessionTimelineRenderCache: ObservableObject {
    private var sessionID: String?
    private var epoch: UUID?
    private var positionsByID: [String: Int] = [:]
    private var sourceSnapshot: [DJConnectHistoryEntry]?
    private var preparedSnapshot: [SessionTimelineRenderEntry] = []
    private var validFrom: Date?
    private var validUntil: Date?

    private struct FlowInput: Equatable {
        let retained: [SessionTimelineRenderEntry]
        let session: DJConnectBroadcastState.Session?
        let playbackState: String?
        let playbackItem: String?
        let delivery: DJConnectNativeMomentDelivery?
        let items: [DJConnectSessionFlowItem]
        let moments: [DJConnectMoment]
        let admitsLive: Bool
        let withdrawals: Set<String>
    }
    private var flowProjection: (input: FlowInput, from: Date, until: Date?, rows: [SessionTimelineLiveRow])?

    func flowRows(retained: [SessionTimelineRenderEntry], broadcast: DJConnectBroadcastState?,
                  admitsLive: Bool, withdrawals: Set<String>, deadlines: [Date], at date: Date,
                  presentsRows: Bool = true,
                  prepare: () -> [SessionTimelineLiveRow]) -> [SessionTimelineLiveRow] {
        // Horizon still owns the same expiry clock and cached history snapshot.
        // Its visible tree never consumes the merged Flow row projection.
        guard presentsRows else {
            flowProjection = nil
            return []
        }
        // Playback progress and unrelated broadcast fields do not affect admission.
        let input = FlowInput(retained: retained, session: broadcast?.session,
            playbackState: broadcast?.playback?.state, playbackItem: broadcast?.playback?.itemID,
            delivery: broadcast?.nativeDelivery, items: broadcast?.sessionFlow.items ?? [],
            moments: broadcast?.djMoments ?? [], admitsLive: admitsLive, withdrawals: withdrawals)
        if let cached = flowProjection, cached.input == input, date >= cached.from,
           cached.until.map({ date < $0 }) ?? true {
            return cached.rows
        }
        let rows = prepare()
        flowProjection = (input, date, deadlines.filter { $0 > date }.min(), rows)
        return rows
    }

    func snapshot(_ source: [DJConnectHistoryEntry], sessionID: String, epoch: UUID,
                  at date: Date = Date()) -> [SessionTimelineRenderEntry] {
        if self.sessionID != sessionID || self.epoch != epoch { clear() }
        self.sessionID = sessionID; self.epoch = epoch
        if let sourceSnapshot, let validFrom, date >= validFrom,
           validUntil.map({ date < $0 }) ?? true,
           Self.matchesVisibleSnapshot(source, cached: sourceSnapshot) {
            return preparedSnapshot
        }
        let visible = source.contains { $0.kind == .djPublication }
            ? source.filter { $0.kind != .djPublication } : source
        var live: [String: Int] = [:]
        var result: [SessionTimelineRenderEntry] = []
        var nextExpiry: Date?
        func considerExpiry(_ expiry: Date?) {
            guard let expiry, expiry > date else { return }
            if nextExpiry.map({ expiry < $0 }) ?? true { nextExpiry = expiry }
        }
        for entry in visible {
            let previous = positionsByID[entry.id].map { preparedSnapshot[$0] }
            let prepared: SessionTimelineRenderEntry
            if let previous, previous.entry == entry {
                prepared = previous
            } else {
                let occurred = DJConnectHistoryEntry.date(entry.occurredAt)
                prepared = SessionTimelineRenderEntry(entry: entry, occurredAt: occurred,
                    deadline: DJConnectHistoryEntry.date(entry.retainedUntil),
                    artworkDeadline: entry.sessionMedia?.artwork.expiresAt.flatMap(DJConnectHistoryEntry.date),
                    message: DJConnectAskDJMessage(id: previous?.message.id ?? UUID(),
                        serverID: entry.originMessageID, clientMessageID: entry.clientMessageID,
                        role: entry.kind == .conversationUser ? .user : .dj,
                        text: entry.text ?? "", createdAt: occurred ?? .distantPast))
            }
            guard prepared.isRetained(at: date) else { continue }
            live[entry.id] = result.count
            result.append(prepared)
            considerExpiry(prepared.deadline)
            considerExpiry(prepared.artworkDeadline)
        }
        // Keep positions instead of a second full-width entry in a dictionary.
        // The last row for duplicate IDs remains the reusable row.
        sourceSnapshot = result.count == visible.count ? visible : nil
        if sourceSnapshot != nil || live.count == result.count {
            positionsByID = live
            preparedSnapshot = result
        } else {
            // With a partial source, retain only the last admitted row per ID
            // as before, not duplicate rows from the returned presentation.
            var unique: [SessionTimelineRenderEntry] = []
            unique.reserveCapacity(live.count)
            for position in result.indices where live[result[position].id] == position {
                live[result[position].id] = unique.count
                unique.append(result[position])
            }
            positionsByID = live
            preparedSnapshot = unique
        }
        validFrom = date
        validUntil = nextExpiry
        return result
    }
    /// Compare the visible projection without copying wide retained rows on
    /// warm scroll/status updates. The cold path still owns retention checks.
    private static func matchesVisibleSnapshot(_ source: [DJConnectHistoryEntry], cached: [DJConnectHistoryEntry]) -> Bool {
        if cached.isEmpty { return !source.contains { $0.kind != .djPublication } }
        // The normal changed case is a new or revised latest row.
        guard source.count >= cached.count,
              source.last(where: { $0.kind != .djPublication }) == cached.last else { return false }
        // A complete visible array may share immutable storage with the
        // live source. If receipts are present, compare its projection in place.
        if source.count == cached.count { return source == cached }
        var index = 0
        for position in source.indices where source[position].kind != .djPublication {
            guard index < cached.count, source[position] == cached[index] else { return false }
            index += 1
        }
        return index == cached.count
    }

    func clear() {
        sessionID = nil; epoch = nil; positionsByID.removeAll()
        sourceSnapshot = nil; preparedSnapshot = []; validFrom = nil; validUntil = nil
        flowProjection = nil
    }
}
