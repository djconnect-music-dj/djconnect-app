import Foundation
import Testing
@testable import DJConnectCore

@Suite("Native Watch DJ Moments first-key")
@MainActor struct WatchMomentEnrollmentTests {
    private typealias E = DJConnectWatchMomentEnrollment
    private let wall: Int64 = 1_798_000_000_000
    private let token = Data((0..<32).map(UInt8.init))
    private let key = Data(repeating:7,count:32).base64EncodedString()
    private func h(_ n: Int) -> String { String(repeating:String(n),count:64) }
    private func scope(generation: Int = 6) throws -> E.Scope {
        let digest = try #require(E.nativeTokenDigest(token))
        return .init(installation:"ha_test",receiver:"watch.install~v1",incarnation:"pair-12",epoch:8,
                     keyFingerprint:h(1),profileHash:h(2),deviceID:"djconnect-watchos-AbCdEf123456",
                     registrationID:"registered_watch",tokenSHA256:digest,
                     release:.init(build:"40588",apns:.sandbox,appAttest:"development"),
                     protectedReleaseSHA256:h(5),consentGeneration:h(generation),localPairingSHA256:h(7))
    }

    private func fields(_ scope: E.Scope) -> [String:Any] {
        ["version":1,"audience":E.audience,"operation_id":"watch_operation","installation":scope.installation,
         "receiver":scope.receiver,"incarnation":scope.incarnation,"epoch":scope.epoch,
         "key_fingerprint":scope.keyFingerprint,"ha_user_hash":scope.profileHash,"device_id":scope.deviceID,
         "registration_id":scope.registrationID,"apns_token_sha256":scope.tokenSHA256,
         "apns_environment":scope.release.apns.rawValue,"protected_release_receipt_sha256":scope.protectedReleaseSHA256,
         "challenge_nonce":"CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQk","expires_at_ms":wall+120_000,
         "consent_generation":scope.consentGeneration,"watch_build":scope.release.build,
         "app_attest_environment":scope.release.appAttest]
    }

    private let probeNonce = "CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQk"

    private func local(_ scope: E.Scope) -> E.PreKeyScope.NativeBinding {
        .init(deviceID:scope.deviceID,tokenSHA256:scope.tokenSHA256,
              release:scope.release,localPairingSHA256:scope.localPairingSHA256)
    }

    private func preKeyFields(_ scope: E.Scope) -> [String:Any] {
        var result = fields(scope)
        for key in ["audience","operation_id","challenge_nonce"] { result.removeValue(forKey:key) }
        result["scope"] = E.role
        result["state"] = "pre_key_scope"
        result["nonce"] = probeNonce
        result["expires_at_ms"] = wall + 30_000
        return result
    }

    private func confirmedConsent(_ revision: Int64 = 9, _ operation: String = "current.ON_~") throws -> E.ConfirmedConsent {
        try .init(revision:revision,operation:operation)
    }

    @Test func protectedPresenterConsentCoordinateAcceptsOnlyAnUnsealedConfirmedOn() throws {
        func wire(_ revision: Int64, operation: String?, enabled: Bool, sealed: Bool = false) throws -> Data {
            try E.canonical(["version":1,"scope":E.role,"state":"confirmed","revision":revision,
                "operation_id":operation.map { $0 as Any } ?? NSNull(),"enabled":enabled,"sealed":sealed])
        }
        let receipt = try DJConnectWatchMomentPreference.Receipt.parse(wire(9,operation:"current.ON_~",enabled:true))
        #expect(try E.ConfirmedConsent(receipt) == confirmedConsent())
        for bytes in [try wire(0,operation:nil,enabled:false),try wire(9,operation:"off",enabled:false),
                      try wire(9,operation:"sealed",enabled:false,sealed:true)] {
            let refused = try DJConnectWatchMomentPreference.Receipt.parse(bytes)
            #expect(throws:E.Failure.closed) { try E.ConfirmedConsent(refused) }
        }
        for revision: Int64 in [0,-1,9_007_199_254_740_992] {
            #expect(throws:E.Failure.invalid) { try confirmedConsent(revision) }
        }
        for op in ["","with space","wrong/body",String(repeating:"A",count:161)] {
            #expect(throws:E.Failure.invalid) { try confirmedConsent(9,op) }
        }
    }

    @Test func preKeyProjectionIsStrictlyScopedAndCannotUseConsentOrOtherChannels() throws {
        let binding = try scope()
        let shape = preKeyFields(binding)
        let raw = try E.canonical(shape)
        #expect(shape.count == 19)
        let q = try E.PreKeyScope.request(nonce:probeNonce,consent:confirmedConsent())
        #expect(String(decoding:q,as:UTF8.self) == "{\"expected_consent_operation\":\"current.ON_~\",\"expected_consent_revision\":9,\"nonce\":\"\(probeNonce)\",\"scope\":\"watch_moment_alert\",\"version\":1}")
        let start = E.PreKeyScope.Clock(wall:wall,uptime:100)
        let seen = E.PreKeyScope.Clock(wall:wall+1_000,uptime:101)
        func parse(_ raw: Data, local: E.PreKeyScope.NativeBinding? = nil) throws -> E.PreKeyScope.Fresh {
            try E.PreKeyScope.parse(raw,nonce:probeNonce,local:local ?? self.local(binding),started:start,observed:seen)
        }
        let fresh = try parse(raw)
        #expect(fresh.binding == binding)
        #expect(fresh.isCurrent(at:.init(wall:wall+29_000,uptime:129)))
        #expect(!fresh.isCurrent(at:.init(wall:wall+30_000,uptime:129)))
        #expect(!fresh.isCurrent(at:.init(wall:wall+29_000,uptime:130)))
        #expect(!fresh.isCurrent(at:.init(wall:wall+500,uptime:102)))
        for (key,value): (String,Any) in [
            ("scope","widget"),("state","confirmed"),("state","retained"),("nonce",String(repeating:"A",count:43)),
            ("device_id","djconnect-watchos-ZbCdEf123456"),("apns_token_sha256",h(9)),
            ("apns_environment","production"),("watch_build","40587"),("app_attest_environment","production"),
            ("consent_generation","generic-on"),("protected_release_receipt_sha256","unsigned"),
            ("registration_id","other/local"),("version",2),("epoch",0),("unknown_authority",true)
        ] {
            var changed = shape
            changed[key] = value
            #expect(throws:E.Failure.invalid) { _ = try parse(E.canonical(changed)) }
        }
        for key in shape.keys {
            var partial = shape
            partial.removeValue(forKey:key)
            #expect(throws:E.Failure.invalid) { _ = try parse(E.canonical(partial)) }
        }
        let duplicate = Data("{\"scop\\u0065\":\"widget\",".utf8) + raw.dropFirst()
        #expect(throws:(any Error).self) { _ = try parse(duplicate) }
        #expect(throws:E.Failure.invalid) { _ = try parse(raw,local:.init(deviceID:binding.deviceID,
            tokenSHA256:binding.tokenSHA256,release:binding.release,localPairingSHA256:"cross-pair")) }
        #expect(throws:E.Failure.invalid) { _ = try E.PreKeyScope.request(nonce:String(repeating:"B",count:43),consent:confirmedConsent()) }
    }

    @Test func preKeyDiscoveryChecksRealClockAndFencesWhileAwaitingTheOwner() async throws {
        let binding = try scope()
        let raw = try E.canonical(preKeyFields(binding))
        let start = E.PreKeyScope.Clock(wall:wall,uptime:100)
        var reads = 0
        var live = false
        await #expect(throws:E.Failure.closed) {
            _ = try await E.PreKeyScope.read(nonce:probeNonce,local:local(binding),clock:{start},isCurrent:{live}) { _ in
                reads += 1
                return raw
            }
        }
        #expect(reads == 0)
        live = true
        await #expect(throws:E.Failure.closed) {
            _ = try await E.PreKeyScope.read(nonce:probeNonce,local:local(binding),clock:{start},isCurrent:{live}) { nonce in
                #expect(nonce == probeNonce)
                reads += 1
                live = false // Represents OFF, pair or native token changed while waiting.
                return raw
            }
        }
        #expect(reads == 1)
        for delayed in [E.PreKeyScope.Clock(wall:wall+1_000,uptime:130),
                        .init(wall:wall+30_000,uptime:103),.init(wall:wall-1,uptime:105),.init(wall:wall,uptime:99)] {
            #expect(throws:E.Failure.expired) {
                _ = try E.PreKeyScope.parse(raw,nonce:probeNonce,local:local(binding),started:start,observed:delayed)
            }
        }
        var over = preKeyFields(binding)
        over["expires_at_ms"] = wall + 31_000
        #expect(throws:E.Failure.expired) {
            _ = try E.PreKeyScope.parse(E.canonical(over),nonce:probeNonce,local:local(binding),started:start,observed:start)
        }
    }

    @Test func preKeyDiscoveryRequestUsesOnlyTheDirectAuthenticatedWatchPair() throws {
        let token = "synthetic-watch-secret"
        func client(_ url: String, _ type: DJConnectClientType) throws -> DJConnectClient {
            .init(baseURL:try #require(URL(string:url)),
                  identity:.init(deviceID:"djconnect-\(type.rawValue)-AbCdEf123456",deviceName:"not on the wire",
                    clientType:type,firmware:"fixture",platform:type == .watchos ? .watchos : .ios),
                  tokenStore:DJConnectInMemoryTokenStore(token:token))
        }
        let watch = try client("https://watch-synthetic.invalid",.watchos)
        let request = try watch.watchMomentPreKeyScopeRequest(nonce:probeNonce,token:token,consent:confirmedConsent())
        #expect(request.url?.absoluteString == "https://watch-synthetic.invalid/api/djconnect/v1/push/native/watch-moments/scope")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField:"X-DJConnect-Client-Type") == "watchos")
        #expect(request.value(forHTTPHeaderField:"X-DJConnect-Device-ID") == "djconnect-watchos-AbCdEf123456")
        #expect(request.value(forHTTPHeaderField:"Authorization") == "Bearer " + token)
        #expect(request.value(forHTTPHeaderField:"X-DJConnect-Client-ID") == nil)
        #expect(request.value(forHTTPHeaderField:"X-DJConnect-Device-Name") == nil)
        #expect(request.value(forHTTPHeaderField:"Cache-Control") == "no-store")
        #expect(!request.httpShouldHandleCookies)
        #expect(request.httpBody == (try E.PreKeyScope.request(nonce:probeNonce,consent:confirmedConsent())))
        for refused in [try client("http://watch-synthetic.invalid",.watchos),
                        try client("https://phone-synthetic.invalid",.ios)] {
            #expect(throws:E.Failure.closed) {
                _ = try refused.watchMomentPreKeyScopeRequest(nonce:probeNonce,token:token,consent:confirmedConsent())
            }
        }
        #expect(throws:E.Failure.closed) {
            _ = try watch.watchMomentPreKeyScopeRequest(nonce:probeNonce,token:"other-pair",consent:confirmedConsent())
        }
    }

    @Test func originalIsExactAndDuplicateSafe() throws {
        let scope = try scope()
        let original = try E.canonical(fields(scope))
        let ready = try E.Original.parse(original,expected:scope,wall:wall,requestUptime:100,uptime:102)
        #expect(ready.transcriptSHA256 == "7707ea2d176d0c35c67ec9a1af4557a918f5156bb3b1d4b77964c0f630b0e19e")
        #expect(ready.clientDataHash.count == 32)
        #expect(E.nativeTokenDigest(token) == "6c86c6aac5fb24bcf5d9939cb7d7d5645ce39418f449e03b262dd4fa14b4b92b")
        #expect(ready.current(wall:wall+1,uptime:219.9))
        #expect(!ready.current(wall:wall+1,uptime:220))
        #expect(!ready.current(wall:wall-1,uptime:105))
        #expect(!ready.current(wall:wall+1,uptime:101))
        #expect(throws:E.Failure.expired) {
            _ = try E.Original.parse(original,expected:scope,wall:wall,requestUptime:100,uptime:220)
        }

        for (field, invalid): (String, Any) in [
            ("audience","widget-first-key"), ("operation_id","x/y"), ("receiver","paired_phone"),
            ("installation","ha_other"), ("incarnation","replacement"), ("epoch",9),
            ("key_fingerprint",h(9)), ("ha_user_hash",h(9)), ("registration_id","other_ordinary"),
            ("device_id","djconnect-ios-AbCdEf123456"), ("apns_token_sha256",h(9)),
            ("apns_environment","development"), ("app_attest_environment","production"),
            ("protected_release_receipt_sha256",h(9)), ("watch_build","40587"),
            ("consent_generation",h(9)),("challenge_nonce","CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQm")
        ] {
            var changed = fields(scope)
            changed[field] = invalid
            #expect(throws:E.Failure.invalid) {
                _ = try E.Original.parse(E.canonical(changed),expected:scope,wall:wall,requestUptime:100,uptime:100)
            }
        }
        var changed = fields(scope)
        changed["extra_authority"] = true
        #expect(throws:E.Failure.invalid) {
            _ = try E.Original.parse(E.canonical(changed),expected:scope,wall:wall,requestUptime:100,uptime:100)
        }
        let duplicate = Data("{\"audienc\\u0065\":\"old\",".utf8) + original.dropFirst()
        #expect(throws:(any Error).self) {
            _ = try E.Original.parse(duplicate,expected:scope,wall:wall,requestUptime:100,uptime:100)
        }
        #expect(E.nativeTokenDigest(Data()) == nil)
        #expect(E.Release(build:"40588",apns:.production,appAttest:"production").valid)
        #expect(!E.Release(build:"40588",apns:.sandbox,appAttest:"production").valid)
        #expect(!E.Release(build:"40588",apns:.sandbox,appAttest:"missing").valid)
    }

    @Test func pairedCoreWireKeepsProofAndStatusStrictlySeparated() throws {
        let scope = try scope()
        let raw = try E.canonical(fields(scope))
        let original = try E.Original.parse(raw,expected:scope,wall:wall,requestUptime:100,uptime:100)
        let proof = try E.canonical(["version":1,"operation_id":original.original.operation_id,
                                    "key_id_b64":key,"attestation_b64":"oQE="])
        let first = try E.challengeRequest(scope:scope)
        let submitted = try E.registerRequest(proof:proof,original:original.original,scope:scope)
        let item = E.StatusRequest(scope:scope,operationID:original.original.operation_id,
                                  transcriptSHA256:original.transcriptSHA256,appleKeySHA256:E.sha256(Data(key.utf8)))
        let status = try E.statusRequest(item)
        #expect(E.CoreAction.challenge.route == "push/native/watch-moments/challenge")
        #expect(E.CoreAction.register.route == "push/native/watch-moments/register")
        #expect(E.CoreAction.status.route == "push/native/watch-moments/status")
        for record in [first,status] {
            let field = try #require(JSONSerialization.jsonObject(with:record) as? [String:Any])
            #expect(field["scope"] as? String == "watch_moment_alert")
            #expect(field["apple_proof"] == nil && field["authorization"] == nil)
        }
        let register = try #require(JSONSerialization.jsonObject(with:submitted) as? [String:Any])
        let exact = try #require(register["apple_proof"] as? [String:Any])
        #expect(try E.canonical(exact) == proof)
        #expect(throws:E.Failure.invalid) { _ = try E.registerRequest(proof:proof,
              original:original.original,scope:self.scope(generation:9)) }
        let ack: [String:Any] = ["version":1,"scope":"watch_moment_alert","state":"retained",
            "operation_id":item.operationID,"consent_generation":scope.consentGeneration,
            "first_key_transcript_sha256":item.transcriptSHA256,"apple_key_sha256":item.appleKeySHA256,
            "expires_at_ms":wall+120_000]
        let accepted = try E.ProtectedReceipt.parse(E.canonical(ack))
        #expect(accepted.transcriptSHA256 == item.transcriptSHA256 && accepted.appleKeySHA256 == item.appleKeySHA256)
        for (domain, invalid): (String, Any) in [("scope","watch_widget"),("state","connected"),("version",true),
                                               ("consent_generation","legacy"),("expires_at_ms",0)] {
            var diff = ack; diff[domain] = invalid
            #expect(throws:(any Error).self) { _ = try E.ProtectedReceipt.parse(E.canonical(diff)) }
        }
        #expect(throws:E.Failure.invalid) {
            _ = try E.ProtectedReceipt.parse(E.canonical(["success":true,"registered":true]))
        }
    }

    private final class Owner: E.ProtectedCoreOwner {
        var originalCalls=0, submissions=0, statusCalls=0, generations=0, attestations=0
        var record: E.Record?
        var permission=true, current=true, lostSubmit=false, foreignRead=false
        var revokeWhileAttesting=false
        var originalWire=Data()
        var lastProof:Data?
        let wall:Int64
        let key:String
        var uptime = 120.0
        init(wall:Int64,key:String){self.wall=wall;self.key=key}
        func original(for scope:E.Scope) async throws -> Data {
            originalCalls += 1
            #expect(record?.phase == .claiming)
            return originalWire
        }
        func submit(proof:Data,original:E.Original,scope:E.Scope) async throws -> E.Retained {
            submissions += 1; lastProof=proof
            #expect(record?.phase == .submitting)
            #expect(record?.operationID == original.operation_id)
            if lostSubmit { throw E.Failure.pending }
            return try issue(scope)
        }
        func retained(_ status:E.StatusRequest) async throws -> E.Retained {
            statusCalls += 1
            #expect(record?.phase == .checkingStatus)
            #expect(record?.operationID == status.operationID)
            #expect(record?.transcriptSHA256 == status.transcriptSHA256)
            #expect(record?.appleKeySHA256 == status.appleKeySHA256)
            return try issue(status.scope)
        }
        func issue(_ scope:E.Scope) throws -> E.Retained {
            let item = try #require(record)
            return .init(operationID:try #require(item.operationID),consentGeneration:foreignRead ? String(repeating:"9",count:64) : scope.consentGeneration,
                         transcriptSHA256:try #require(item.transcriptSHA256),appleKeySHA256:try #require(item.appleKeySHA256),expiresAtMS:wall+900_000)
        }
        func ports() -> E.Ports {
            .init(load:{self.record},save:{self.record=$0},current:{self.current},
                  canUseApple:{self.permission},wall:{self.wall},uptime:{self.uptime},owner:self,
                  generate:{
                      self.generations += 1
                      #expect(self.record?.phase == .generating)
                      return self.key
                  },
                  attest:{ key,transcript in
                      self.attestations += 1
                      #expect(self.record?.phase == .attesting)
                      #expect(key == self.key)
                      #expect(transcript.count == 32)
                      if self.revokeWhileAttesting { self.current=false }
                      return Data([0xA1,0x01])
                  })
        }
    }

    @Test func lostSubmitIsStatusOnlyWithoutPersistingRawProof() async throws {
        let scope = try scope()
        let owner = Owner(wall:wall,key:key)
        owner.originalWire = try E.canonical(fields(scope))
        owner.lostSubmit=true
        await #expect(throws:E.Failure.pending) { _ = try await E.run(scope:scope,ports:owner.ports()) }
        #expect(owner.originalCalls == 1 && owner.generations == 1 && owner.attestations == 1 && owner.submissions == 1)
        let raw=try #require(owner.lastProof)
        let wire=try #require(JSONSerialization.jsonObject(with:raw) as? [String:Any])
        #expect(Set(wire.keys) == ["version","operation_id","key_id_b64","attestation_b64"])
        #expect(wire["operation_id"] as? String == "watch_operation")
        let journal = try JSONEncoder().encode(#require(owner.record))
        #expect(!String(decoding:journal,as:UTF8.self).contains(key))
        #expect(!String(decoding:journal,as:UTF8.self).contains("oQE="))
        let result=try await E.run(scope:scope,ports:owner.ports())
        #expect(result.role == "watch_moment_alert")
        #expect(owner.statusCalls == 1 && owner.submissions == 1 && owner.generations == 1)
        #expect(try await E.run(scope:scope,ports:owner.ports()) == result)
        #expect(owner.statusCalls == 1)
        owner.permission=false
        await #expect(throws:E.Failure.closed) { _ = try await E.run(scope:scope,ports:owner.ports()) }
        owner.permission=true
        let changed=try self.scope(generation:8)
        await #expect(throws:E.Failure.closed) { _ = try await E.run(scope:changed,ports:owner.ports()) }
    }

    @Test func deniedOrWithdrawnOrForeignNeverRegisters() async throws {
        let scope=try scope()
        let owner=Owner(wall:wall,key:key)
        owner.originalWire=try E.canonical(fields(scope))
        owner.permission=false
        await #expect(throws:E.Failure.closed) { _ = try await E.run(scope:scope,ports:owner.ports()) }
        #expect(owner.record == nil && owner.originalCalls == 0 && owner.generations == 0)
        owner.permission=true; owner.revokeWhileAttesting=true
        await #expect(throws:E.Failure.closed) { _ = try await E.run(scope:scope,ports:owner.ports()) }
        #expect(owner.submissions == 0 && owner.statusCalls == 0 && owner.attestations == 1)
        owner.current=true
        await #expect(throws:E.Failure.pending) { _ = try await E.run(scope:scope,ports:owner.ports()) }
        #expect(owner.generations == 1 && owner.submissions == 0)

        let otherOwner=Owner(wall:wall,key:key)
        otherOwner.originalWire=owner.originalWire
        otherOwner.lostSubmit=true; otherOwner.foreignRead=true
        await #expect(throws:E.Failure.pending) { _ = try await E.run(scope:scope,ports:otherOwner.ports()) }
        await #expect(throws:E.Failure.invalid) { _ = try await E.run(scope:scope,ports:otherOwner.ports()) }
        await #expect(throws:E.Failure.pending) { _ = try await E.run(scope:scope,ports:otherOwner.ports()) }
        #expect(otherOwner.submissions == 1 && otherOwner.statusCalls == 1 && otherOwner.generations == 1)
    }
}

@Test @MainActor func protectedWatchPresenterIsDormantInStockTargetsAndOnlyEnteredFromNativeCallback() throws {
    #expect(DJConnectWatchMomentEnrollment.currentAvailability != .needsProtectedCoreOwner)
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    func source(_ name: String) throws -> String {
        try String(contentsOf:root.appendingPathComponent(name),encoding:.utf8)
    }
    let watch = try source("Apps/DJConnectWatch/DJConnectWatchModel.swift")
    let core = try source("Sources/DJConnectCore/DJConnectWatchMomentProtectedCore.swift")
    let plist = try source("Apps/DJConnectWatch/Info.plist")
    let entitlements = try source("Apps/DJConnectWatch/DJConnectWatch.entitlements")
    #expect(!plist.contains("DJConnectProtectedWatchMomentsFirstKey"))
    #expect(!plist.contains("DJConnectProtectedWatchMomentsAppAttestEnvironment"))
    #expect(!entitlements.contains("appattest-environment"))
    let presenter = "presentProtectedWatchMomentIfCurrent(binding:"
    let callbackStart = try #require(watch.range(of: "func handleRemoteNotificationDeviceToken("))
    let callbackEnd = try #require(watch.range(of: "func handleRemoteNotificationRegistrationError("))
    let callback = watch[callbackStart.lowerBound..<callbackEnd.lowerBound]
    let gateStart = try #require(watch.range(of: "private func presentProtectedWatchMomentIfCurrent("))
    let gateEnd = try #require(watch.range(of: "private func storeSignedWatchMomentIntent("))
    let gate = watch[gateStart.lowerBound..<gateEnd.lowerBound]
    // Only the fresh native callback and the same presenter's deferred
    // successor from that callback may enter (plus the declaration itself).
    #expect(watch.components(separatedBy:presenter).count == 4)
    let saved = try #require(callback.range(of:"signedWatchMomentNativeAPNs = (binding, deviceToken)"))
    let entry = try #require(callback.range(of:presenter + "binding,nativeToken:deviceToken)"))
    #expect(saved.lowerBound < entry.lowerBound)
    #expect(gate.contains("let latest = self.signedWatchMomentNativeAPNs"))
    #expect(gate.contains("latest.token != nativeToken"))
    #expect(gate.contains(presenter + "latest.binding,nativeToken:latest.token)"))
    #expect(watch.components(separatedBy:"signedWatchMomentNativeAPNs = (").count == 2)
    #expect(watch.contains("currentConfirmedConsent:binding.receipt"))
    #expect(watch.contains("self.currentSignedWatchMomentReceipt == binding.receipt"))
    #expect(watch.contains("protectedWatchMomentAttempted.insert(attempt).inserted"))
    #expect(watch.contains("self.foregroundSessionAuthorizationEpoch == binding.epoch"))
    #expect(core.contains("private static func enrollViaPairedCore"))
    #expect(core.contains("readback == observedReceipt"))
    let localCheck = try #require(core.range(of:"readback == observedReceipt"))
    let privateScopeRead = try #require(core.range(of:"PreKeyScope.read"))
    let firstKey = try #require(core.range(of:"return try await enroll(scope:"))
    #expect(localCheck.lowerBound < privateScopeRead.lowerBound && privateScopeRead.lowerBound < firstKey.lowerBound)
}

@Test @MainActor func watchMomentFirstKeyWaitsForDirectRegistrationAndSameScope() async throws {
    typealias Enrollment = DJConnectWatchMomentEnrollment
    var steps: [String] = []
    let admitted: Int = try await Enrollment.withCurrentNativeRegistration(expectedEnvironment: .sandbox, isCurrent: { true }) {
        steps.append("native-register")
        await Task.yield()
        return DJConnectCommandResponse(success: true, pushRegistered: true, pushRegistrationID: "fresh-id", pushEnvironment: .sandbox)
    } scope: { exact in
        steps.append("scope")
        #expect(exact == "fresh-id")
        return (exact, 7)
    }
    #expect(admitted == 7)
    #expect(steps == ["native-register", "scope"])
}

@Test @MainActor func watchMomentRegistrationNeverGrantsScopeAfterOffOrRoleWithdrawal() async throws {
    typealias Enrollment = DJConnectWatchMomentEnrollment
    for duringScope in [false, true] {
        var current = true
        var attemptedScope = false
        do {
            let _: Int = try await Enrollment.withCurrentNativeRegistration(expectedEnvironment: .sandbox, isCurrent: { current }) {
                await Task.yield()
                if !duringScope { current = false }
                return DJConnectCommandResponse(success: true, pushRegistered: true, pushRegistrationID: "fresh-id", pushEnvironment: .sandbox)
            } scope: { exact in
                attemptedScope = true
                await Task.yield()
                current = false
                return (exact, 7)
            }
            Issue.record("Revoked bound Watch scope was accepted")
        } catch { #expect(error as? Enrollment.Failure == .closed) }
        #expect(attemptedScope == duringScope)
    }
}

@Test @MainActor func watchMomentNativeAckCannotBorrowOtherRealmOrUnrelatedScope() async throws {
    typealias Enrollment = DJConnectWatchMomentEnrollment
    let invalid = [
        DJConnectCommandResponse(success: true, pushRegistered: true, pushRegistrationID: "ask-only"),
        DJConnectCommandResponse(success: true, pushRegistered: true, pushRegistrationID: "phone-id", pushEnvironment: .production),
        DJConnectCommandResponse(success: true, pushRegistered: false, pushRegistrationID: "inactive", pushEnvironment: .sandbox),
        DJConnectCommandResponse(success: true, pushRegistered: true, pushEnvironment: .sandbox),
        try JSONDecoder().decode(DJConnectCommandResponse.self, from: Data(#"{"push_registered":true,"push_registration_id":"implicit","push_environment":"sandbox"}"#.utf8))
    ]
    var attemptedScope = false
    for response in invalid {
        do {
            let _: Int = try await Enrollment.withCurrentNativeRegistration(expectedEnvironment: .sandbox, isCurrent: { true }) {
                response
            } scope: { exact in
                attemptedScope = true
                return (exact, 7)
            }
            Issue.record("Inadequate ordinary evidence was accepted")
        } catch { #expect(error as? Enrollment.Failure == .closed) }
    }
    #expect(!attemptedScope)
    do {
        let _: Int = try await Enrollment.withCurrentNativeRegistration(expectedEnvironment: .sandbox, isCurrent: { true }) {
            DJConnectCommandResponse(success: true, pushRegistered: true, pushRegistrationID: "fresh-native", pushEnvironment: .sandbox)
        } scope: { _ in ("other-retained", 7) }
        Issue.record("A different scope registration was accepted")
    } catch { #expect(error as? Enrollment.Failure == .closed) }
}

@Test @MainActor func watchMomentPreflightCanRecoverButUncertainDispatchCannotReplay() async throws {
    typealias Enrollment = DJConnectWatchMomentEnrollment
    var claims = Set<String>()
    var sends = 0
    for current in [false, true, true] {
        do {
            let _: Int = try await Enrollment.withCurrentNativeRegistration(
                expectedEnvironment: .sandbox, isCurrent: { current },
                claimDispatch: { claims.insert("operation").inserted }
            ) {
                sends += 1
                throw URLError(.timedOut)
            } scope: { _ in
                Issue.record("Missing registration acknowledgement")
                return ("unavailable", 0)
            }
            Issue.record("Unexpected success")
        } catch {
            if !current { #expect(claims.isEmpty) }
        }
    }
    #expect(sends == 1)
}
