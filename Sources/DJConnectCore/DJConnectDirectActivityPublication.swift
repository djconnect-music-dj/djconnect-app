import Foundation

/// One checked publication from a retained registered read. No public factory
/// or encoded receipt can recreate this process-owned operating right.
@MainActor public final class DJConnectDirectActivityPublication {
    public let snapshot: DJConnectSessionSurfaceSnapshot
    private let images: DJConnectDirectActivityArtworkCache
    private let ownerIsCurrent: @MainActor () -> Bool

    init(snapshot: DJConnectSessionSurfaceSnapshot, images: DJConnectDirectActivityArtworkCache,
         ownerIsCurrent: @escaping @MainActor () -> Bool) {
        self.snapshot = snapshot; self.images = images; self.ownerIsCurrent = ownerIsCurrent
    }

    public var isCurrent: Bool {
        let now = Date()
        guard !Task.isCancelled, ownerIsCurrent(), snapshot.isCurrent(at: now), let content = snapshot.rich,
              content.directRenderDeadlines?.isCurrent(.frame) == true else { return false }
        return (content.contribution == nil || content.currentContribution(at: now) != nil) &&
            (content.nowPlaying == nil || content.currentPlayback(at: now) != nil)
    }

    public func stageArtwork() throws {
        guard isCurrent, let content = snapshot.rich else { throw CancellationError() }
        try images.store(for: content)
    }
}

/// Only reviewed platform clock custody may select this input. The transport's
/// same-original offsets and a local timer are insufficient to qualify a rate.
struct DirectRichActivityClockQualification {
    let numerator: UInt64
    let denominator: UInt64
    private init(numerator: UInt64, denominator: UInt64) {
        self.numerator = numerator; self.denominator = denominator
    }
    static func production(for _: DirectRichReadCustody.Candidate.NativeInputs) -> Self? {
        nil // No independently qualified device/host clock-rate supplier is selected yet.
    }
}
