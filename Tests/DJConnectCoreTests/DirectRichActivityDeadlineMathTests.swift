import Foundation
import Testing
@testable import DJConnectCore

@Suite struct DirectRichActivityDeadlineMathTests {
    @Test func floorsTheQualifiedDurationFromTheOriginalRoot() {
        let original = ContinuousClock.now.advanced(by: .seconds(-2))
        let deadline = DirectRichActivityDeadlineMath.deadline(from: original, serverOffsetMilliseconds: 937,
            lowerBoundNumerator: 999, denominator: 1000)
        #expect(deadline == original.advanced(by: .milliseconds(936)))
        #expect(deadline.map { $0 < ContinuousClock.now } == true)
    }

    @Test func zeroDurationUnknownRateAndUnboundedOffsetsAreClosed() {
        let original = ContinuousClock.now
        for (offset, numerator, denominator) in [(1, 1, 2), (0, 1, 1), (20, 0, 1), (20, 1, 0), (20, 2, 1),
                                                 (28_800_001, 1, 1)] as [(Int64, UInt64, UInt64)] {
            #expect(DirectRichActivityDeadlineMath.deadline(from: original, serverOffsetMilliseconds: offset,
                lowerBoundNumerator: numerator, denominator: denominator) == nil)
        }
    }

    @Test func largeRationalsAreEvaluatedWithoutIntermediateOverflow() {
        let original = ContinuousClock.now
        let deadline = DirectRichActivityDeadlineMath.deadline(from: original, serverOffsetMilliseconds: 28_800_000,
            lowerBoundNumerator: UInt64.max - 1, denominator: UInt64.max)
        #expect(deadline == original.advanced(by: .milliseconds(28_799_999)))
    }
}
