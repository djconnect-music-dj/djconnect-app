import Foundation
import Testing
@testable import DJConnectCore

@Suite struct DirectActivityRenderDeadlineTests {
    @Test func aRenderProcessGetsOnlyItsOwnBootAndIndependentFieldLifetimes() throws {
        let boot = UUID()
        let record = """
        {"boot":"\(boot.uuidString)","purpose":900,"frame":800,"contribution":400,
         "nowPlaying":600,"artwork":{"asset":500}}
        """
        let value = try JSONDecoder().decode(DJConnectDirectActivityRenderDeadlines.self, from: Data(record.utf8))
        let persisted = try PropertyListEncoder().encode(value)
        let renderer = try PropertyListDecoder().decode(DJConnectDirectActivityRenderDeadlines.self, from: persisted)

        #expect(renderer.isCurrent(.frame, bootSession: boot, ticks: 700))
        #expect(!renderer.isCurrent(.frame, bootSession: boot, ticks: 800))
        #expect(!renderer.isCurrent(.frame, bootSession: UUID(), ticks: 1))
        #expect(!renderer.isCurrent(.frame, bootSession: nil, ticks: 1))
        #expect(!renderer.isCurrent(.frame, bootSession: boot, ticks: nil))
        #expect(!renderer.isCurrent(.contribution, bootSession: boot, ticks: 400))
        #expect(renderer.isCurrent(.nowPlaying, bootSession: boot, ticks: 400))
        #expect(renderer.isCurrent(.artwork("asset"), bootSession: boot, ticks: 499))
        #expect(!renderer.isCurrent(.artwork("asset"), bootSession: boot, ticks: 500))
        #expect(!renderer.isCurrent(.artwork("unowned"), bootSession: boot, ticks: 100))
    }
}
