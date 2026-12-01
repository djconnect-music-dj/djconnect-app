import Foundation

/// Integer-only deadline arithmetic for the negotiated direct Activity read.
/// The arguments model a bound already qualified by the owning platform;
/// they do not select a production clock or establish original read ownership.
enum DirectRichActivityDeadlineMath {
    static func deadline(from originalStart: ContinuousClock.Instant, serverOffsetMilliseconds: Int64,
                         lowerBoundNumerator: UInt64, denominator: UInt64) -> ContinuousClock.Instant? {
        guard let mapped = mappedMilliseconds(serverOffsetMilliseconds, lowerBoundNumerator: lowerBoundNumerator,
                                               denominator: denominator) else { return nil }
        let interval = Duration.milliseconds(mapped)
        let candidate = originalStart.advanced(by: interval)
        // A native representation that rounded this final addition up cannot
        // safely carry the bound. Fail closed rather than extending it.
        let represented = originalStart.duration(to: candidate)
        return represented > .zero && represented <= interval ? candidate : nil
    }

    static func mappedMilliseconds(_ serverOffsetMilliseconds: Int64, lowerBoundNumerator: UInt64,
                                   denominator: UInt64) -> Int64? {
        guard (1...28_800_000).contains(serverOffsetMilliseconds),
              lowerBoundNumerator > 0, lowerBoundNumerator <= denominator else { return nil }
        let product = UInt64(serverOffsetMilliseconds).multipliedFullWidth(by: lowerBoundNumerator)
        guard product.high < denominator else { return nil }
        let mappedMilliseconds = denominator.dividingFullWidth(product).quotient
        guard mappedMilliseconds > 0, let mapped = Int64(exactly: mappedMilliseconds) else { return nil }
        return mapped
    }
}
