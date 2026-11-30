import Foundation

/// Encoded same-boot display caps for ActivityKit's separate render process.
/// These attenuate source rights. Decoding them never restores an app owner,
/// a rate qualification, a source operation, or a new expiry.
public struct DJConnectDirectActivityRenderDeadlines: Codable, Equatable, Hashable, Sendable {
    private let boot: UUID
    private let purpose: UInt64
    private let frame: UInt64
    private let contribution: UInt64?
    private let nowPlaying: UInt64?
    private let artwork: [String: UInt64]

    public enum Field {
        case frame, contribution, nowPlaying, artwork(String)
    }

    init?(clock: DirectRichResponse.ActivityClock, anchor: DJConnectNativeSurfaceClockCapture,
          qualifiedRateNumerator: UInt64, denominator: UInt64) {
        guard let boot = anchor.bootSession, let tick = anchor.continuousTicksBefore,
              let numerator = anchor.timebaseNumerator, let timebaseDenominator = anchor.timebaseDenominator,
              numerator > 0, timebaseDenominator > 0 else { return nil }

        func deadline(_ sourceOffset: Int64) -> UInt64? {
            guard let milliseconds = DirectRichActivityDeadlineMath.mappedMilliseconds(sourceOffset,
                lowerBoundNumerator: qualifiedRateNumerator, denominator: denominator) else { return nil }
            let product = (UInt64(milliseconds) * 1_000_000).multipliedFullWidth(by: UInt64(timebaseDenominator))
            let divisor = UInt64(numerator)
            guard product.high < divisor else { return nil }
            let ticks = divisor.dividingFullWidth(product).quotient
            let (result, overflow) = tick.addingReportingOverflow(ticks)
            return ticks > 0 && !overflow ? result : nil
        }

        guard let purpose = deadline(clock.purposeOffsetMS), let frame = deadline(clock.frameOffsetMS) else { return nil }
        self.boot = boot; self.purpose = purpose; self.frame = frame
        contribution = clock.contributionOffsetMS.flatMap(deadline)
        nowPlaying = clock.nowPlayingOffsetMS.flatMap(deadline)
        var imageDeadlines: [String: UInt64] = [:]
        for (asset, offset) in clock.artworkOffsetsMS {
            guard let end = deadline(offset) else { continue }
            imageDeadlines[asset] = end
        }
        artwork = imageDeadlines
    }

    public func isCurrent(_ field: Field) -> Bool {
        let capture = DJConnectNativeSurfaceClockCapture.capture()
        return isCurrent(field, bootSession: capture.bootSession, ticks: capture.continuousTicks)
    }

    func isCurrent(_ field: Field, bootSession: UUID?, ticks: UInt64?) -> Bool {
        guard bootSession == boot, let ticks, ticks < frame, frame <= purpose, artwork.count <= 2 else { return false }
        let stop: UInt64?
        switch field {
        case .frame: stop = frame
        case .contribution: stop = contribution
        case .nowPlaying: stop = nowPlaying
        case .artwork(let asset): stop = artwork[asset]
        }
        return stop.map { ticks < min(frame, $0) } ?? false
    }
}
