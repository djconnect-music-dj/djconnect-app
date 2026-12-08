import Foundation
import Testing
@testable import DJConnectCore

@Suite("Signed Watch Moments preference")
@MainActor struct WatchMomentPreferenceTests {
    private typealias P = DJConnectWatchMomentPreference
    private let scope = String(repeating:"6",count:64)

    private func wire(_ revision: Int64 = 0, op: String? = nil, enabled: Bool = false,
                      sealed: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject:["version":1,"scope":"watch_moment_alert","state":"confirmed",
            "revision":revision,"operation_id":op as Any? ?? NSNull(),"enabled":enabled,"sealed":sealed],options:.sortedKeys)
    }

    private func intent(_ enabled:Bool) -> P.Intent { .init(pairScope:scope,operationID:"new_watch_operation",enabled:enabled) }

    @Test func exactClosedWireAndLifecycleOperationNames() throws {
        let baseline = try P.Receipt.parse(wire())
        #expect(baseline.revision == 0 && !baseline.isOn && baseline.operationID == nil)
        #expect(try P.Receipt.parse(wire(2,op:"older.~signed-actor_operation",enabled:true)).isOn)
        #expect(throws:P.Failure.invalid) { _ = try P.Receipt.parse(wire(0,op:nil,sealed:true)) }
        #expect(throws:P.Failure.invalid) { _ = try P.Receipt.parse(wire(0,op:"legacy")) }
        #expect(throws:P.Failure.invalid) { _ = try P.Receipt.parse(wire(1,op:"valid",enabled:true,sealed:true)) }
        #expect(throws:P.Failure.invalid) { _ = try P.Receipt.parse(wire(7,op:nil)) }
        #expect(throws:P.Failure.invalid) {
            _ = try P.Write(operationID:"actor.legacy",expectedRevision:0,enabled:true).encode()
        }
        let post = try P.Write(operationID:"fresh",expectedRevision:4,enabled:true).encode()
        let object = try #require(JSONSerialization.jsonObject(with:post) as? [String:Any])
        #expect(Set(object.keys) == ["version","scope","operation_id","expected_revision","enabled"])
        #expect(object["scope"] as? String == "watch_moment_alert")
        let double = Data("{\"scope\":\"watch_widget\",".utf8) + (try wire()).dropFirst()
        #expect(throws:(any Error).self) { _ = try P.Receipt.parse(double) }
    }

    @Test func offAlwaysFencesAndUncertainOnUsesOnlyExactReadback() async throws {
        let baseline = try P.Receipt.parse(wire())
        let afterOff = try P.Receipt.parse(wire(1,op:"new_watch_operation"))
        let off = intent(false)
        var posts = 0
        let disabled = try await P.change(off,isCurrent:{true},read:{baseline},post:{
            posts += 1
            #expect(!$0.enabled && $0.expectedRevision == 0) // Existing baseline OFF still gets a real CAS fence.
            return afterOff
        })
        #expect(!disabled.isOn && posts == 1)
        let on = intent(true)
        let afterOn = try P.Receipt.parse(wire(1,op:"new_watch_operation",enabled:true))
        var reads = 0
        posts = 0
        let recovered = try await P.change(on,isCurrent:{true},read:{
            reads += 1
            return reads == 1 ? baseline : afterOn
        },post:{ _ in posts += 1; throw P.Failure.outcomeUnknown })
        #expect(recovered.isOn && posts == 1 && reads == 2)
        #expect(!off.allowsConfirmedOn(recovered,currentPairScope:scope))
        #expect(!on.allowsConfirmedOn(recovered,currentPairScope:String(repeating:"7",count:64)))
    }

    @Test func onlyOffUsesPriorExactRevisionWhileReadUnavailable() async throws {
        let off = intent(false)
        let disabled = try P.Receipt.parse(wire(5,op:"new_watch_operation"))
        let action = try await P.change(off,offFenceRevision:4,isCurrent:{true},
            read:{throw P.Failure.unavailable},post:{
                #expect(!$0.enabled && $0.expectedRevision == 4)
                return disabled
            })
        #expect(!action.isOn)
        await #expect(throws:P.Failure.unavailable) {
            _ = try await P.change(intent(true),offFenceRevision:4,isCurrent:{true},
                read:{throw P.Failure.unavailable},post:{_ in Issue.record("ON used stale read"); return disabled})
        }
        await #expect(throws:P.Failure.notCurrent) {
            _ = try await P.change(off,offFenceRevision:4,isCurrent:{true},
                read:{throw P.Failure.notCurrent},post:{_ in Issue.record("OFF used retired pair"); return disabled})
        }
    }

    @Test func changedPairAndForeignAckNeverCommitOrReplay() async throws {
        let baseline = try P.Receipt.parse(wire())
        let foreign = try P.Receipt.parse(wire(1,op:"foreign_operation",enabled:true))
        var current = true
        await #expect(throws:P.Failure.notCurrent) {
            _ = try await P.change(intent(true),isCurrent:{current},
                read:{current = false;return baseline},post:{_ in Issue.record("sent after pair change");return foreign})
        }
        var posts=0, reads=0
        await #expect(throws:P.Failure.outcomeUnknown) {
            _ = try await P.change(intent(true),isCurrent:{true},read:{reads += 1; return reads == 1 ? baseline : foreign},
                post:{_ in posts += 1;return foreign})
        }
        #expect(posts == 1 && reads == 2)
    }
}
