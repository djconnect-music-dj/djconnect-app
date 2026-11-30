import Foundation
import CryptoKit

/// App Group pixels for one exact original Activity frame. The renderer can
/// read a displayed slot but cannot fetch, renew, or adopt any original owner.
public struct DJConnectDirectActivityArtworkCache: Codable {
    private static let storageKey = "DJConnectDirectActivityArtwork.v1"
    private let frameID: String
    private let binding: String
    private let generation: String
    private let sequence: Int
    private let entries: [String: Entry]

    private struct Entry: Codable {
        let assetID: String
        let expiresAt: String
        let altText: [String: String]
        let sha256: String
        let bytes: Data
    }

    init(frame: DirectRichFrame, verifiedPixels: [String: Data], content: DJConnectPassiveActivityContent) {
        frameID = frame.frame_id; binding = frame.binding_id; generation = frame.generation; sequence = content.sequence
        var current: [String: Entry] = [:]
        for asset in frame.artwork {
            guard let bytes = verifiedPixels[asset.slot], bytes.count == asset.byte_length,
                  asset.rights.passive_cache, asset.rights.os_snapshot,
                  !asset.rights.external_relay, !asset.rights.watch_replication,
                  content.directRenderDeadlines?.isCurrent(.artwork(asset.asset_id)) == true else { continue }
            current[asset.slot] = .init(assetID: asset.asset_id, expiresAt: asset.expires_at,
                altText: asset.alt_text, sha256: asset.bytes_sha256, bytes: bytes)
        }
        entries = current
    }

    func store(in defaults: UserDefaults) throws {
        let bytes = try PropertyListEncoder().encode(self)
        guard bytes.count <= 2 * DirectRichOriginalArtwork.maximumBytes + 32_768 else { throw DJConnectError.invalidResponse }
        defaults.set(bytes, forKey: Self.storageKey)
    }

    public static func withdraw(for content: DJConnectPassiveActivityContent, from defaults: UserDefaults) {
        guard let frameID = content.directFrameID, let bytes = defaults.data(forKey: storageKey),
              bytes.count <= 2 * DirectRichOriginalArtwork.maximumBytes + 32_768,
              let cache = try? PropertyListDecoder().decode(Self.self, from: bytes), cache.frameID == frameID,
              cache.binding == content.bindingID, cache.generation == content.generation,
              cache.sequence == content.sequence else { return }
        defaults.removeObject(forKey: storageKey)
    }

    public static func load(for content: DJConnectPassiveActivityContent, from defaults: UserDefaults) -> Self? {
        guard content.directLocalVersion == 2, let frameID = content.directFrameID,
              content.directRenderDeadlines?.isCurrent(.frame) == true,
              let bytes = defaults.data(forKey: storageKey), bytes.count <= 2 * DirectRichOriginalArtwork.maximumBytes + 32_768,
              let cache = try? PropertyListDecoder().decode(Self.self, from: bytes),
              cache.frameID == frameID, cache.binding == content.bindingID,
              cache.generation == content.generation, cache.sequence == content.sequence,
              cache.entries.count <= 2 else { return nil }
        return cache
    }

    public func cover(slot: String, for content: DJConnectPassiveActivityContent, language: String, at time: Date)
        -> (bytes: Data, label: String)? {
        guard (slot == "contribution" && content.currentContribution(at: time) != nil)
                || (slot == "now_playing" && content.currentPlayback(at: time) != nil),
              frameID == content.directFrameID, binding == content.bindingID, generation == content.generation,
              sequence == content.sequence, let entry = entries[slot],
              content.directRenderDeadlines?.isCurrent(.artwork(entry.assetID)) == true,
              let utcExpiry = DJConnectHistoryEntry.date(entry.expiresAt), time < utcExpiry,
              (1...DirectRichOriginalArtwork.maximumBytes).contains(entry.bytes.count),
              SHA256.hash(data: entry.bytes).map({ String(format: "%02x", $0) }).joined() == entry.sha256 else { return nil }
        return (entry.bytes, entry.altText[language] ?? entry.altText["en"] ?? "")
    }
}
