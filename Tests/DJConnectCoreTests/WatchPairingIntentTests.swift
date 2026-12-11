import Foundation
import Testing
@testable import DJConnectCore
@testable import DJConnectUI

@Test func watchQRSetupKeepsReceiverCorrelationSeparateFromHomeAssistantCode() throws {
    let receiver = try #require(DJConnectWatchPairingIntent(deviceID: "djconnect-watchos-qr-regression",
        identifier: "11111111-1111-4111-8111-111111111111", pairCode: "123456"))
    let setup = try #require(DJConnectWatchPairingSetup(receiver: receiver, homeAssistantPairCode: "654321"))
    #expect(setup.homeAssistantPairCode == "654321" && setup.receiver == receiver)
    var token: String?
    // This is the old phone bug: echoing the HA QR code is rejected by the Watch.
    #expect(try !receiver.receive(deviceID: receiver.deviceID, identifier: receiver.identifier,
        pairCode: setup.homeAssistantPairCode, token: "synthetic-token", save: { token = $0 }))
    #expect(token == nil)
    for _ in 0..<2 {
        #expect(try receiver.receive(deviceID: setup.receiver.deviceID, identifier: setup.receiver.identifier,
            pairCode: setup.receiver.pairCode, token: "synthetic-token", existingToken: token, save: { token = $0 }))
    }
    let reset = try #require(DJConnectWatchPairingIntent(deviceID: receiver.deviceID,
        identifier: "22222222-2222-4222-8222-222222222222", pairCode: "123456"))
    #expect(try !reset.receive(deviceID: setup.receiver.deviceID, identifier: setup.receiver.identifier,
        pairCode: setup.receiver.pairCode, token: "synthetic-token", save: { _ in Issue.record("Stale completion stored") }))
    #expect(DJConnectWatchPairingSetup(receiver: receiver, homeAssistantPairCode: "bad") == nil)
    #expect(!String(reflecting: setup).contains("654321"))
    let legacy = try #require(DJConnectWatchPairingIntent(deviceID: receiver.deviceID,
        identifier: receiver.identifier, pairCode: setup.homeAssistantPairCode))
    let recovered = try #require(DJConnectWatchPairingSetup.recoverLegacyConfirmed(receiver: receiver,
        stored: legacy, separatedCode: nil, confirmed: true, hasStoredToken: true))
    #expect(recovered.receiver == receiver && recovered.homeAssistantPairCode == "654321")
    for (target, confirmed, tokenPresent, separated) in [
        (reset, true, true, nil as String?), (receiver, false, true, nil),
        (receiver, true, false, nil), (receiver, true, true, "654321")
    ] {
        #expect(DJConnectWatchPairingSetup.recoverLegacyConfirmed(receiver: target, stored: legacy,
            separatedCode: separated, confirmed: confirmed, hasStoredToken: tokenPresent) == nil)
    }
}

private let watchPairIntentA = "11111111-1111-4111-8111-111111111111"
private let watchPairIntentB = "22222222-2222-4222-8222-222222222222"

@Test @MainActor func watchPairingReadbackRejectsLateSuccessBeforeAnyMutationOrTokenMessage() async throws {
    for change in ["clear", "device", "intent", "code", "token", "origin", "aba", "cancel", "background"] {
        let originalGeneration = UUID()
        var generation = originalGeneration
        let original = ["watch-a", watchPairIntentA, "123456", "synthetic-token-a", "https://ha-a.invalid"]
        var current: [String]? = original
        var foreground = true
        var continuation: CheckedContinuation<Void, Never>?
        var mutations = 0, messages = 0
        let task = Task { try await DJConnectWatchPairingReadback.perform(
            isCurrent: { foreground && generation == originalGeneration && current == original },
            read: { await withCheckedContinuation { continuation = $0 } },
            commit: { mutations += 1; messages += 1 }) }
        while continuation == nil { await Task.yield() }
        switch change {
        case "clear": current = nil; generation = UUID()
        case "device": current?[0] = "watch-b"
        case "intent": current?[1] = watchPairIntentB
        case "code": current?[2] = "654321"
        case "token": current?[3] = "synthetic-token-b"
        case "origin": current?[4] = "https://ha-b.invalid"
        case "aba": current = nil; generation = UUID(); current = original
        case "cancel": task.cancel()
        default: foreground = false
        }
        // Deliberately return success despite cancellation/context loss.
        continuation?.resume()
        #expect(try await task.value == false)
        #expect(mutations == 0 && messages == 0)
    }
}

@Test @MainActor func watchPairingReadbackSuppressesLateErrorAndCommitsCurrentSuccessOnce() async throws {
    var current = true
    var continuation: CheckedContinuation<Void, any Error>?
    var commits = 0
    let task = Task { try await DJConnectWatchPairingReadback.perform(isCurrent: { current },
        read: { try await withCheckedThrowingContinuation { continuation = $0 } },
        commit: { commits += 1 }) }
    while continuation == nil { await Task.yield() }
    current = false
    continuation?.resume(throwing: DJConnectError.missingToken)
    #expect(try await task.value == false && commits == 0)
    current = true
    #expect(try await DJConnectWatchPairingReadback.perform(isCurrent: { current }, read: {}, commit: { commits += 1 }))
    #expect(commits == 1)
}

@Test func watchPairingReceiverRejectsWrongResetMissingAndLegacyTargetsBeforeTokenStorage() throws {
    let device = "djconnect-watchos-synthetic-a"
    let original = try #require(DJConnectWatchPairingIntent(deviceID: device, identifier: watchPairIntentA, pairCode: "123456"))
    var writes = 0
    for fields: [String?] in [
        [nil, nil, nil], ["djconnect-watchos-synthetic-b", watchPairIntentA, "123456"],
        [device, watchPairIntentB, "123456"], [device, watchPairIntentA, "654321"]
    ] {
        #expect(try !original.receive(deviceID: fields[0], identifier: fields[1], pairCode: fields[2],
            token: "synthetic-token", save: { _ in writes += 1 }))
    }
    let reset = try #require(DJConnectWatchPairingIntent(deviceID: device, identifier: watchPairIntentB, pairCode: "123456"))
    #expect(try !reset.receive(deviceID: device, identifier: watchPairIntentA, pairCode: "123456", token: "synthetic-token", save: { _ in writes += 1 }))
    #expect(writes == 0)
    #expect(try original.receive(deviceID: device, identifier: watchPairIntentA, pairCode: "123456", token: "synthetic-token", save: { _ in writes += 1 }))
    #expect(writes == 1)
    #expect(try !original.receive(deviceID: device, identifier: watchPairIntentA, pairCode: "123456",
        token: "synthetic-old-token", existingToken: "synthetic-current-token", save: { _ in writes += 1 }))
    #expect(writes == 1)
    #expect(!String(describing: original).contains(device) && !String(reflecting: original).contains("123456"))
}

@Test func watchPairingIntentPersistsAcrossModelsAndRotatesBeforeResetRegistration() throws {
    let suite = "watch-pair-intent-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let device = "djconnect-watchos-synthetic"
    let a = try #require(DJConnectWatchPairingIntent.load(defaults: defaults, deviceID: device, pairCode: "123456"))
    #expect(DJConnectWatchPairingIntent.load(defaults: defaults, deviceID: device, pairCode: "123456") == a)
    let b = try #require(DJConnectWatchPairingIntent.load(defaults: defaults, deviceID: device, pairCode: "654321", reset: true))
    #expect(b.identifier != a.identifier)
    #expect(DJConnectWatchPairingIntent.load(defaults: defaults, deviceID: device, pairCode: "654321") == b)
    defaults.set("malformed", forKey: "DJConnectWatchCompanionPairingIntent")
    #expect(DJConnectWatchPairingIntent.load(defaults: defaults, deviceID: device, pairCode: "654321") == nil)
    #expect(defaults.string(forKey: "DJConnectWatchCompanionPairingIntent") == "malformed")
}

@Test func watchPairingCompletionCanReplayAfterForegroundDeliveryWithoutReplacingCredentials() throws {
    let intent = try #require(DJConnectWatchPairingIntent(deviceID: "djconnect-watchos-replay",
        identifier: watchPairIntentA, pairCode: "123456"))
    var stored: String?
    var accepted = 0
    for _ in 0..<2 {
        if try intent.receive(deviceID: intent.deviceID, identifier: intent.identifier, pairCode: intent.pairCode,
                              token: "synthetic-current-token", existingToken: stored, save: { stored = $0 }) {
            accepted += 1
        }
    }
    #expect(accepted == 2 && stored == "synthetic-current-token")
    #expect(try !intent.receive(deviceID: intent.deviceID, identifier: watchPairIntentB, pairCode: intent.pairCode,
        token: "synthetic-stale-token", existingToken: stored, save: { stored = $0 }))
    #expect(stored == "synthetic-current-token")
}


@Test(.isolatedClientResources) @MainActor
func restoredWatchPairingCompletionKeepsThePhoneScreenUnchanged() throws {
    let suite = "watch-pairing-presentation-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "DJConnectWelcomeSeen")
    let tokenStore = DJConnectInMemoryTokenStore(token: "synthetic-iphone-pairing")
    let model = DJConnectAppModel(defaults: defaults, tokenStore: tokenStore, startBackgroundTasks: false)
    defer { model.markInactiveSession() }
    #expect(model.pairingStatus == .paired)
    #expect(!model.shouldShowPairingScreen)
    let initialMessage = model.pairingMessage

    model.applyWatchPairingCompletionPresentation(showConfirmation: false)

    #expect(model.pairingStatus == .paired)
    #expect(model.pairingMessage == initialMessage)
    #expect(model.pairingFlowTarget == .iPhone)
    #expect(!model.isShowingPairingSuccess)
    #expect(!model.shouldShowPairingScreen)

    model.applyWatchPairingCompletionPresentation(showConfirmation: true)

    #expect(model.pairingStatus == .paired)
    #expect(model.pairingFlowTarget == .appleWatch)
    #expect(model.isShowingPairingSuccess)
    #expect(model.shouldShowPairingScreen)

    model.completePairingScreen()
    model.applyWatchPairingCompletionPresentation(showConfirmation: false)

    #expect(!model.shouldShowPairingScreen)
}

@Test func latestOnlyWatchReadyStoresOnlyNoticeAndInteractiveReplyRequiresCurrentMonotonicLease() throws {
    let receiver = try #require(DJConnectWatchPairingIntent(deviceID: "djconnect-watchos-synthetic",
        identifier: watchPairIntentA, pairCode: "123456"))
    let replacement = try #require(DJConnectWatchPairingIntent(deviceID: receiver.deviceID,
        identifier: watchPairIntentB, pairCode: "123456"))
    let start = ContinuousClock.now, generation = UUID()
    let secret = Data("synthetic serialized completion with token".utf8)
    let lease = DJConnectWatchPairingResultLease(receiver: receiver, generation: generation,
        token: "synthetic-token", origin: "https://ha.invalid", encodedResult: secret, now: start)
    let request = DJConnectWatchPairingResultRequest(notice: lease.notice, receiver: receiver)
    func persistedReady(at time: ContinuousClock.Instant) throws -> Data? {
        try lease.noticeIfCurrent(receiver: receiver, generation: generation, token: "synthetic-token",
            origin: "https://ha.invalid", foreground: true, now: time).map { try JSONEncoder().encode($0) }
    }
    let initialCandidate = try persistedReady(at: start)
    let initial = try #require(initialCandidate)
    for elapsed in [1, 15, 45, 70] {
        let nextCandidate = try persistedReady(at: start.advanced(by: .seconds(elapsed)))
        let next = try #require(nextCandidate)
        // A latest-only ready overwrite contains the same opaque notice and
        // does not contain credential, receiver data, or response bytes.
        #expect(try JSONDecoder().decode(DJConnectWatchPairingResultNotice.self, from: next)
                == JSONDecoder().decode(DJConnectWatchPairingResultNotice.self, from: initial))
        let fields = try #require(try JSONSerialization.jsonObject(with: next) as? [String: String])
        #expect(Set(fields.keys) == ["noticeID"])
    }
    func reply(receiver: DJConnectWatchPairingIntent? = receiver, generation: UUID = generation,
        token: String? = "synthetic-token", origin: String? = "https://ha.invalid", foreground: Bool = true,
        after seconds: Int = 0, request: DJConnectWatchPairingResultRequest = request) -> Data? {
        lease.reply(to: request, receiver: receiver, generation: generation, token: token, origin: origin,
            foreground: foreground, now: start.advanced(by: .seconds(seconds)))
    }
    #expect(reply() == secret)
    #expect(reply(receiver: replacement) == nil)
    #expect(reply(generation: UUID()) == nil)
    #expect(reply(token: nil) == nil)
    #expect(reply(token: "replaced-token") == nil)
    #expect(reply(origin: "https://other.invalid") == nil)
    #expect(reply(foreground: false) == nil)
    #expect(reply(after: 90) == nil)
    #expect(try persistedReady(at: start.advanced(by: .seconds(90))) == nil)
    #expect(reply(request: .init(notice: .init(), receiver: receiver)) == nil)
    #expect(reply(request: .init(notice: lease.notice, receiver: replacement)) == nil)
    #expect(!String(reflecting: lease).contains("synthetic-token"))
}
