import Foundation

/// A paired Core projection. Provider usage and pricing stay in Core.
public struct DJConnectAICostSummary: Decodable, Sendable {
    public struct Channel: Decodable, Identifiable, Sendable {
        public let id: String
        public let estimatedCostEUR: Decimal?
        public let partial: Bool?

        private enum CodingKeys: String, CodingKey {
            case id, estimatedCostEUR = "estimated_cost_eur", partial
        }
    }

    let profileID: String
    public let currency: String
    public let windowDays: Int
    public let channels: [Channel]

    var isContractValid: Bool {
        currency == "EUR" && windowDays == 30 && channels.count <= 32 &&
        Set(channels.map(\.id)).count == channels.count &&
        channels.allSatisfy { channel in
            !channel.id.isEmpty && channel.id.utf8.count <= 64 &&
            (channel.estimatedCostEUR.map { !$0.isNaN && $0 >= 0 } ?? true)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case profileID = "profile_id", currency, windowDays = "window_days", channels
    }
}
