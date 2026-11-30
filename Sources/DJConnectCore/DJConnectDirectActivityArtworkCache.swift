import Foundation
import CryptoKit

/// App Group pixels for one exact original Activity frame. The renderer can
/// read a displayed slot but cannot fetch, renew, or adopt any original owner.
public struct DJConnectDirectActivityArtworkCache: Codable {
    private static let filename = "DJConnectDirectActivityArtwork-v1.plist"
    private static let maximumBytes = 2 * DirectRichOriginalArtwork.maximumBytes + 32_768
    private let frameID: String
    private let binding: String
    private let generation: String
    private let sequence: Int
    private var entries: [String: Entry]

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

    func store(for content: DJConnectPassiveActivityContent) throws {
        guard let container = Self.container else { throw CancellationError() }
        try store(for: content, in: container)
    }

    func store(for content: DJConnectPassiveActivityContent, in container: URL) throws {
        guard matches(content), content.directRenderDeadlines?.isCurrent(.frame) == true else { throw CancellationError() }
        let now = Date()
        var current = self
        current.entries = entries.filter { slot, entry in
            Self.isCurrent(entry, slot: slot, content: content, at: now)
        }
        let bytes = try PropertyListEncoder().encode(current)
        guard bytes.count <= Self.maximumBytes else { throw DJConnectError.invalidResponse }
        let file = container.appendingPathComponent(Self.filename)
        #if os(iOS)
        try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try bytes.write(to: file, options: .atomic)
        #endif
    }

    public static func withdraw(for content: DJConnectPassiveActivityContent) {
        guard let container else { return }
        withdraw(for: content, from: container)
    }

    static func withdraw(for content: DJConnectPassiveActivityContent, from container: URL) {
        let file = container.appendingPathComponent(filename)
        guard let cache = read(file), cache.matches(content) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    public static func load(for content: DJConnectPassiveActivityContent) -> Self? {
        guard let container else { return nil }
        return load(for: content, from: container)
    }

    static func load(for content: DJConnectPassiveActivityContent, from container: URL) -> Self? {
        guard content.directLocalVersion == 2,
              content.directRenderDeadlines?.isCurrent(.frame) == true,
              let cache = read(container.appendingPathComponent(filename)), cache.matches(content) else { return nil }
        return cache
    }

    private static var container: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: DJConnectLocalization.appGroupIdentifier)
    }

    private static func read(_ file: URL) -> Self? {
        guard let properties = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              properties.isRegularFile == true, properties.isSymbolicLink == false,
              let size = properties.fileSize, (1...maximumBytes).contains(size),
              let bytes = try? Data(contentsOf: file), bytes.count <= maximumBytes,
              let cache = try? PropertyListDecoder().decode(Self.self, from: bytes), cache.entries.count <= 2 else { return nil }
        return cache
    }

    private func matches(_ content: DJConnectPassiveActivityContent) -> Bool {
        frameID == content.directFrameID && binding == content.bindingID && generation == content.generation && sequence == content.sequence
    }

    public func cover(slot: String, for content: DJConnectPassiveActivityContent, language: String, at time: Date)
        -> (bytes: Data, label: String)? {
        guard matches(content), let entry = entries[slot], Self.isCurrent(entry, slot: slot, content: content, at: time),
              (1...DirectRichOriginalArtwork.maximumBytes).contains(entry.bytes.count),
              SHA256.hash(data: entry.bytes).map({ String(format: "%02x", $0) }).joined() == entry.sha256 else { return nil }
        return (entry.bytes, entry.altText[language] ?? entry.altText["en"] ?? "")
    }

    private static func isCurrent(_ entry: Entry, slot: String, content: DJConnectPassiveActivityContent, at time: Date) -> Bool {
        guard (slot == "contribution" && content.currentContribution(at: time) != nil)
                || (slot == "now_playing" && content.currentPlayback(at: time) != nil),
              content.directRenderDeadlines?.isCurrent(.artwork(entry.assetID)) == true,
              let utcExpiry = DJConnectHistoryEntry.date(entry.expiresAt) else { return false }
        return time < utcExpiry
    }
}
