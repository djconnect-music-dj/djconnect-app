import Foundation
import DJConnectCore

/// One ephemeral chronological projection. A Bulletin never becomes a history
/// entry or gains retention from a render, scroll or cache read.
enum SessionTimelineLiveRow: Identifiable {
    case history(SessionTimelineRenderEntry)
    indirect case bulletin(DJConnectMoment)
    var id: String {
        switch self {
        case .history(let value): value.id
        case .bulletin(let value): "live-moment-" + value.id
        }
    }
    private var date: Date {
        switch self {
        case .history(let value): value.occurredAt ?? .distantPast
        case .bulletin(let value): DJConnectHistoryEntry.date(value.createdAt) ?? .distantPast
        }
    }
    /// Existing retention and original live presentation deadlines feed the
    /// same local schedule; this never requests or renews source authority.
    static func refreshDeadlines(retained: [SessionTimelineRenderEntry], broadcast: DJConnectBroadcastState?) -> [Date] {
        var deadlines: [Date] = []
        deadlines.reserveCapacity(retained.count)
        for row in retained {
            if let date = row.deadline { deadlines.append(date) }
            if let date = row.artworkDeadline { deadlines.append(date) }
        }
        for admission in broadcast?.nativeDelivery?.admissions ?? [] {
            if let date = admission.sourceExpiresAt.flatMap(DJConnectHistoryEntry.date) { deadlines.append(date) }
            if let date = admission.displayExpiresAt.flatMap(DJConnectHistoryEntry.date) { deadlines.append(date) }
        }
        return deadlines
    }
    static func merge(retained: [SessionTimelineRenderEntry], bulletins: [DJConnectMoment], at now: Date, omittingMomentIDs: Set<String> = []) -> [Self] {
        var seen = Set<String>()
        let unique = bulletins.filter { $0.isBulletinV1 && seen.insert($0.id).inserted }
        var published = omittingMomentIDs
        for item in unique { published.insert(item.id) }

        func includes(_ row: SessionTimelineRenderEntry) -> Bool {
            row.isRetained(at: now) && !(row.entry.momentID.map(published.contains) ?? false)
        }
        // History rows already carry parsed dates. Only mixed live/history
        // projections need the auxiliary positions and parsed bulletin dates.
        if unique.isEmpty {
            var rows: [Self] = []
            rows.reserveCapacity(retained.count)
            var previous: Date?
            var ordered = true
            for row in retained.reversed() {
                guard includes(row) else { continue }
                let date = row.occurredAt ?? .distantPast
                if let previous, previous < date { ordered = false }
                previous = date
                rows.append(.history(row))
            }
            if !ordered { rows.sort { $0.date > $1.date } }
            return rows
        }

        enum Source {
            case history(Int)
            case bulletin(Int)
        }
        struct Position {
            let source: Source
            let date: Date
            let ordinal: Int
        }
        // Keep only small sort keys in scratch storage. Parse each live date
        // once and copy the wide row only when emitting the final projection.
        var positions: [Position] = []
        positions.reserveCapacity(retained.count + unique.count)
        var ordered = true
        func append(_ source: Source, date: Date) {
            if let last = positions.last, last.date < date { ordered = false }
            positions.append(Position(source: source, date: date, ordinal: positions.count))
        }
        for index in retained.indices.reversed() {
            let row = retained[index]
            guard includes(row) else { continue }
            append(.history(index), date: row.occurredAt ?? .distantPast)
        }
        for (index, item) in unique.enumerated() {
            append(.bulletin(index), date: DJConnectHistoryEntry.date(item.createdAt) ?? .distantPast)
        }
        if !ordered {
            positions.sort { $0.date == $1.date ? $0.ordinal < $1.ordinal : $0.date > $1.date }
        }
        return positions.map {
            switch $0.source {
            case let .history(index): .history(retained[index])
            case let .bulletin(index): .bulletin(unique[index])
            }
        }
    }
}
