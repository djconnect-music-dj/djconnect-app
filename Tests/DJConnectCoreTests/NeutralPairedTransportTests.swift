import CryptoKit
import Foundation
import Testing
@testable import DJConnectCore
@testable import DJConnectUI

@Suite @MainActor struct NeutralPairedTransportTests {
    private let expectedInstallation = "fixture-ha"
    private let operation = "fixture-operation"
    private let environment = "sandbox"

    @Test func alertDiscoveryAcceptsOnlyTheExactOrdinaryOrRecoveredReply() throws {
        let epoch = String(repeating: "a", count: 64)
        func read(_ version: Int, extra: String = "") throws -> String? {
            try OrdinaryAlertConsent.discovery(Data(
                "{\"version\":\(version),\"not_dispatched_readback\":true\(extra)}".utf8))
        }
        let transport = ",\"alert_transport_epoch\":\"\(epoch)\""
        #expect(try read(1) == nil)
        #expect(try read(2) == nil)
        #expect(try read(2, extra: transport) == epoch)
        #expect(throws: DJConnectError.self) { _ = try read(1, extra: transport) }
        #expect(throws: DJConnectError.self) { _ = try read(3) }
        for extra in [",\"alert_transport_epoch\":null", ",\"enabled\":true",
                      ",\"alert_transport_epoch\":\"\(epoch.uppercased())\"",
                      ",\"activity_transport_epoch\":\"\(epoch)\"",
                      ",\"alert_transport_epoch\":\"\(epoch.dropLast())\""] {
            #expect(throws: DJConnectError.self) { _ = try read(2, extra: extra) }
        }
    }

    @Test func alertConsentScopeNeverSelectsActivityOrAnotherRoute() throws {
        typealias Alerts = OrdinaryAlertConsent
        let host = try #require(URL(string: "https://paired.invalid"))
        let epoch = String(repeating: "d", count: 64)
        let path = host.appendingPathComponent(Alerts.path)
        var discovery = URLRequest(url: path)
        discovery.httpMethod = "GET"
        try Alerts.bind(&discovery, epoch: nil)
        #expect(discovery.value(forHTTPHeaderField: Alerts.contractHeader) == "2")
        #expect(discovery.value(forHTTPHeaderField: Alerts.epochHeader) == nil)
        #expect(throws: DJConnectError.self) { try Alerts.bind(&discovery, epoch: epoch) }
        for url in [path, path.appendingPathComponent("status")] {
            var post = URLRequest(url: url)
            post.httpMethod = "POST"
            try Alerts.bind(&post, epoch: nil)
            #expect(post.value(forHTTPHeaderField: Alerts.epochHeader) == nil)
            try Alerts.bind(&post, epoch: epoch)
            #expect(post.value(forHTTPHeaderField: Alerts.epochHeader) == epoch)
            #expect(post.value(forHTTPHeaderField: Alerts.contractHeader) == nil)
            #expect(throws: DJConnectError.self) { try Alerts.bind(&post, epoch: epoch) }
        }
        var wrong = URLRequest(url: host.appendingPathComponent("status"))
        wrong.httpMethod = "POST"
        #expect(throws: DJConnectError.self) { try Alerts.bind(&wrong, epoch: epoch) }
        wrong.url = path
        wrong.setValue(epoch, forHTTPHeaderField: "X-DJConnect-Activity-Transport-Epoch")
        #expect(throws: DJConnectError.self) { try Alerts.bind(&wrong, epoch: epoch) }
    }

    @Test func alertAndActivityShareOnlyTheNeutralJournalWithinOneGeneration() throws {
        let host = try #require(URL(string: "https://paired.invalid"))
        let epoch = String(repeating: "c", count: 64)
        func client(_ kind: DJConnectClientType, activity: String? = nil) -> DJConnectClient {
            DJConnectClient(baseURL: host,
                identity: .init(deviceID: "device", deviceName: "Fixture", clientType: kind, firmware: "4.1.0",
                                platform: kind == .macos ? .macos : .ios),
                tokenStore: DJConnectInMemoryTokenStore(token: "synthetic"), activityTransportEpoch: activity)
        }
        func scope(_ client: DJConnectClient, _ value: String?, mac: Bool = false) throws -> String {
            try client.neutralPairedKeyScope(installation: expectedInstallation, environment: environment,
                token: "synthetic", profile: mac ? .macProjectRelease : nil, alertTransportEpoch: value)
        }
        let ordinary = client(.ios), activity = client(.ios, activity: epoch)
        let recovered = try scope(ordinary, epoch)
        #expect(try scope(activity, nil) == recovered)
        #expect(try scope(ordinary, nil) != recovered)
        #expect(try scope(ordinary, String(repeating: "b", count: 64)) != recovered)
        #expect(throws: DJConnectError.self) { _ = try scope(activity, epoch) }
        #expect(throws: DJConnectError.self) { _ = try scope(client(.watchos), epoch) }
        #expect(throws: DJConnectError.self) { _ = try scope(client(.macos), epoch) }
        let mac = client(.macos)
        #expect(try scope(mac, epoch, mac: true) != scope(mac, nil, mac: true))
        for action in ["bootstrap", "challenge", "status", "register", "retire", "restore-evidence", "renew"] {
            var request = URLRequest(url: host.appendingPathComponent(NeutralPairedTransportChallenge.path + action))
            try ordinary.bindActivityTransportEpoch(to: &request, action: action, alertTransportEpoch: epoch)
            #expect(request.value(forHTTPHeaderField: OrdinaryAlertConsent.epochHeader) == epoch)
            #expect(request.value(forHTTPHeaderField: "X-DJConnect-Activity-Transport-Epoch") == nil)
            #expect(throws: DJConnectError.self) { try activity.bindActivityTransportEpoch(to: &request, action: action) }
        }
    }

    @Test func alertRenewalDoesNotRequireActivityAndKeepsActivityOnlySelection() {
        for epoch in [nil, "active-generation"] {
            #expect(DJConnectAppModel.usesAlertDiscovery(activityEpoch: epoch, askDJ: true, moments: false))
            #expect(DJConnectAppModel.usesAlertDiscovery(activityEpoch: epoch, askDJ: false, moments: true))
            #expect(DJConnectAppModel.usesAlertDiscovery(activityEpoch: epoch, askDJ: true, moments: true))
        }
        #expect(DJConnectAppModel.usesAlertDiscovery(activityEpoch: nil, askDJ: false, moments: false))
        #expect(!DJConnectAppModel.usesAlertDiscovery(activityEpoch: "active", askDJ: false, moments: false))
    }

    @Test func recoveredAlertChoiceCannotBindASecondPairProfileOrGeneration() throws {
        typealias Choice = DJConnectAppModel.RecoveredAlertChoice
        let fresh = Choice(pairing: "pair", owner: "owner", generation: nil)
        #expect(fresh.permits(pairing: "pair", owner: "owner", generation: "one", fresh: true))
        #expect(!fresh.permits(pairing: "pair", owner: "owner", generation: "one", fresh: false))
        let bound = Choice(pairing: "pair", owner: "owner", generation: "one")
        let restored = try JSONDecoder().decode(Choice.self, from: JSONEncoder().encode(bound))
        #expect(restored.permits(pairing: "pair", owner: "owner", generation: "one", fresh: false))
        #expect(!restored.permits(pairing: "pair", owner: "new", generation: "one", fresh: false))
        #expect(!restored.permits(pairing: "other", owner: "owner", generation: "one", fresh: false))
        #expect(!restored.permits(pairing: "pair", owner: "owner", generation: "two", fresh: true))
    }

    @Test(.isolatedClientResources, arguments: [DJConnectPushChannel.askDJ, .moments])
    func alertWithdrawalClearsOnlyItsOwnChoiceBeforeAnyRegistration(_ off: DJConnectPushChannel) throws {
        typealias Choice = DJConnectAppModel.RecoveredAlertChoice
        let name = "alert-switch-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storageKey = "DJConnectRecoveredAlertChoices.v1"
        let choice = Choice(pairing: "pair", owner: "owner", generation: "one")
        defaults.set(try JSONEncoder().encode(["ask_dj": choice, "moments": choice]), forKey: storageKey)
        defaults.set("synthetic-install", forKey: "DJConnectHAInstallID")
        defaults.set(true, forKey: "DJConnectFirstSessionPushSetupCompleted")
        defaults.set(true, forKey: "DJConnectAskDJNotificationsEnabled")
        defaults.set(true, forKey: "DJConnectMomentNotificationsEnabled")
        func makeModel() -> DJConnectAppModel {
            let model = DJConnectAppModel(defaults: defaults,
                tokenStore: DJConnectInMemoryTokenStore(token: "synthetic"), startBackgroundTasks: false)
            model.pairingStatus = .paired
            return model
        }
        let model = makeModel()
        defer { model.pairingStatus = .unpaired }
        let remaining: DJConnectPushChannel = off == .askDJ ? .moments : .askDJ
        #expect(model.askDJNotificationsEnabled && model.momentNotificationsEnabled)
        #expect(model.pushChannelReadiness(off).state != .readyToVerify)
        if off == .askDJ { model.setAskDJNotificationsEnabled(false) }
        else { model.setMomentNotificationsEnabled(false) }
        let data = try #require(defaults.data(forKey: storageKey))
        #expect(try JSONDecoder().decode([String: Choice].self, from: data) == [remaining.rawValue: choice])
        for app in [model, makeModel()] {
            #expect(app.askDJNotificationsEnabled == (off != .askDJ))
            #expect(app.momentNotificationsEnabled == (off != .moments))
            #expect(app.pushChannelReadiness(off).state == .consentOff)
            #expect(app.pushChannelReadiness(remaining).state != .consentOff)
            #expect(app.pushChannelReadiness(remaining).state != .readyToVerify)
        }
    }

    @Test(.isolatedClientResources)
    func recoveredDiscoveryRejectsBareSwitchesAndForeignOwnersBeforeAKeyExists() throws {
        let name = "alert-discovery-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let storageKey = "DJConnectRecoveredAlertChoices.v1"
        let choice = DJConnectAppModel.RecoveredAlertChoice(pairing: "pair", owner: "owner", generation: "one")
        defaults.set(try JSONEncoder().encode(["moments": choice]), forKey: storageKey)
        defaults.set("synthetic-install", forKey: "DJConnectHAInstallID")
        defaults.set(true, forKey: "DJConnectFirstSessionPushSetupCompleted")
        defaults.set(true, forKey: "DJConnectAskDJNotificationsEnabled")
        defaults.set(true, forKey: "DJConnectMomentNotificationsEnabled")
        let model = DJConnectAppModel(defaults: defaults,
            tokenStore: DJConnectInMemoryTokenStore(token: "synthetic"), startBackgroundTasks: false)
        model.pairingStatus = .paired
        defer { model.pairingStatus = .unpaired }
        func resolve(_ owner: String?, _ requested: Set<DJConnectPushChannel>) throws -> Set<DJConnectPushChannel> {
            try model.recoveredAlertChoices(epoch: "one", pairing: "pair", owner: owner, requested: requested)
        }
        #expect(throws: CancellationError.self) { _ = try resolve(nil, [.askDJ, .moments]) }
        #expect(model.askDJNotificationsEnabled && model.momentNotificationsEnabled)
        #expect(throws: CancellationError.self) { _ = try resolve("owner", [.askDJ, .moments]) }
        #expect(!model.askDJNotificationsEnabled && model.momentNotificationsEnabled)
        #expect(try resolve("owner", [.moments]) == [.moments])
        #expect(throws: CancellationError.self) { _ = try resolve("other", [.moments]) }
        #expect(!model.askDJNotificationsEnabled && !model.momentNotificationsEnabled)
        #expect(defaults.data(forKey: storageKey) == nil)
    }

    @Test(.isolatedClientResources, arguments: [DJConnectPushChannel.askDJ, .moments])
    func pendingAlertPermissionCannotFollowAnOwnerChange(_ channel: DJConnectPushChannel) throws {
        let name = "alert-permission-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "DJConnectFirstSessionPushSetupCompleted")
        let model = DJConnectAppModel(defaults: defaults,
            tokenStore: DJConnectInMemoryTokenStore(token: "synthetic"), startBackgroundTasks: false)
        model.pairingStatus = .paired
        model.setVisiblePushChoices(askDJ: channel == .askDJ, moments: channel == .moments)
        try #require(model.isShowingPermissionExplanation)
        model.activeVoiceOwnerDidChange()
        #expect(!model.isShowingPermissionExplanation)
        model.continueAfterPermissionExplanation()
        #expect(!model.isRequestingPermissions)
        #expect(!model.askDJNotificationsEnabled && !model.momentNotificationsEnabled)
    }

    @Test func activityTransportSeparatesRecoveredMobileKeyAndLeavesOrdinaryCustodyUnchanged() async throws {
        let host = try #require(URL(string: "https://paired.invalid"))
        let device = "djconnect-ios-ABCDEF123456"
        let epoch = String(repeating: "a", count: 64)
        func client(_ value: String?, type: DJConnectClientType = .ios) -> DJConnectClient {
            DJConnectClient(baseURL: host,
                identity: .init(deviceID: device, deviceName: "Fixture", clientType: type, firmware: "4.1.0",
                                platform: type == .macos ? .macos : .ios),
                tokenStore: DJConnectInMemoryTokenStore(token: "synthetic"), activityTransportEpoch: value)
        }
        func scope(_ client: DJConnectClient) throws -> String {
            try client.neutralPairedKeyScope(installation: expectedInstallation, environment: environment, token: "synthetic")
        }
        let ordinary = client(nil), activity = client(epoch)
        let previous = [expectedInstallation, device, "ios", environment, "synthetic"]
            .map { "\($0.utf8.count):\($0)" }.joined()
        let oldScope = SHA256.hash(data: Data(previous.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(try scope(ordinary) == oldScope)
        let dedicated = try scope(activity)
        #expect(dedicated != oldScope)
        #expect(try scope(client(epoch)) == dedicated)
        #expect(try scope(client(String(repeating: "b", count: 64))) != dedicated)
        let header = "X-DJConnect-Activity-Transport-Epoch"
        for action in ["bootstrap", "challenge", "status", "register", "retire", "restore-evidence", "renew"] {
            var request = URLRequest(url: host.appendingPathComponent(NeutralPairedTransportChallenge.path + action))
            try ordinary.bindActivityTransportEpoch(to: &request, action: action)
            #expect(request.value(forHTTPHeaderField: header) == nil)
            try activity.bindActivityTransportEpoch(to: &request, action: action)
            #expect(request.value(forHTTPHeaderField: header) == epoch)
        }
        for rejected in [client(""), client(epoch.uppercased()), client(String(epoch.dropLast())),
                         client(epoch + "0"), client(epoch, type: .macos), client(epoch, type: .watchos)] {
            #expect(throws: DJConnectError.self) { _ = try scope(rejected) }
        }
        #expect(throws: DJConnectError.self) {
            var request = URLRequest(url: host.appendingPathComponent("alerts/status"))
            try activity.bindActivityTransportEpoch(to: &request, action: "status")
        }
        await #expect(throws: DJConnectError.self) {
            _ = try await activity.reconcileOrdinaryAlertConsent(askDJ: true, moments: false, nativeToken: nil,
                registrationID: nil, installation: self.expectedInstallation, isCurrent: { true })
        }
    }

    @Test func activityReadinessRecoversAfterTwoUnavailableReads() async throws {
        var attempts = 0
        var delays: [Duration] = []
        let response = try await DJConnectOrdinaryLiveActivityTerminalReadiness.readWithAvailabilityRetry(
            isCurrent: { true }, sleep: { delays.append($0) }
        ) {
            attempts += 1
            if attempts <= 2 { throw DJConnectError.server(statusCode: 503, message: nil) }
            return Data([1])
        }
        #expect(response == Data([1]))
        #expect(attempts == 3)
        #expect(delays == [.milliseconds(400), .seconds(1)])
    }

    @Test func activityReadinessDoesNotRetryAnAuthorizationFailure() async {
        var attempts = 0
        await #expect(throws: DJConnectError.self) {
            try await DJConnectOrdinaryLiveActivityTerminalReadiness.readWithAvailabilityRetry(
                isCurrent: { true }, sleep: { _ in Issue.record("An authorization failure must not retry") }
            ) {
                attempts += 1
                throw DJConnectError.server(statusCode: 403, message: nil)
            }
        }
        #expect(attempts == 1)
    }

    @Test func activityReadinessDoesNotRetryAfterTheOriginalScopeCloses() async {
        var current = true
        var attempts = 0
        await #expect(throws: CancellationError.self) {
            try await DJConnectOrdinaryLiveActivityTerminalReadiness.readWithAvailabilityRetry(
                isCurrent: { current }, sleep: { _ in current = false }
            ) {
                attempts += 1
                throw DJConnectError.server(statusCode: 503, message: nil)
            }
        }
        #expect(attempts == 1)
    }

    @Test func activityReadinessAvailabilityRetryIsBounded() async {
        var attempts = 0
        var delays: [Duration] = []
        await #expect(throws: DJConnectError.self) {
            try await DJConnectOrdinaryLiveActivityTerminalReadiness.readWithAvailabilityRetry(
                isCurrent: { true }, sleep: { delays.append($0) }
            ) {
                attempts += 1
                throw DJConnectError.server(statusCode: 503, message: nil)
            }
        }
        #expect(attempts == 4)
        #expect(delays == [.milliseconds(400), .seconds(1), .seconds(2)])
    }

    private func fields(now: Int64) -> ([String: DirectRichWireJSON], [String: DirectRichWireJSON]) {
        let challenge: [String: DirectRichWireJSON] = [
            "version": .integer(1), "audience": .string("djconnect-installation-paired-transport"),
            "operation_id": .string(operation), "ha_install_id": .string(expectedInstallation),
            "install_credential_id": .string("fixture-credential"), "challenge_id": .string("fixture-challenge"),
            "challenge_nonce": .string(String(repeating: "A", count: 43)), "expires_at_ms": .integer(now + 60_000),
        ]
        let original: [String: DirectRichWireJSON] = [
            "version": .integer(1), "operation_id": .string(operation), "pairing_generation": .string("fixture-pair"),
            "pair_binding": .string(String(repeating: "a", count: 64)),
            "owner_binding": .string(String(repeating: "b", count: 64)),
            "device_binding": .string(String(repeating: "c", count: 64)),
            "core_key_thumbprint": .string(String(repeating: "d", count: 64)),
            "client_type": .string("ios"), "apns_environment": .string(environment),
        ]
        return (challenge, original)
    }

    private func parse(challenge: [String: DirectRichWireJSON], original: [String: DirectRichWireJSON],
                       now: Int64, metadataOnly: Bool = false) throws -> NeutralPairedTransportChallenge {
        let bytes = try DirectRichWireJSON.object(["version": .integer(1), "challenge": .object(challenge),
                                                    "original": .object(original)]).canonicalData()
        return try .init(reply: bytes, installation: expectedInstallation, clientType: "ios",
                         environment: environment, started: .now, now: now, metadataOnly: metadataOnly)
    }

    private func checkAlertRenewal(_ challenge: NeutralPairedTransportChallenge, saved: Data,
                                   renewed: Data, now: Int64) async throws {
        typealias Alerts = OrdinaryAlertConsent
        #expect(throws: DJConnectError.self) { _ = try challenge.hostWakePairing(from: saved, now: now) }
        let current = try challenge.hostWakePairing(from: renewed, now: now)
        #expect(current.operation == operation && current.expiresAt > now)
        var state = Alerts.State()
        let id = "alert-recipient"
        state.recipient = .init(registrationID: id, generation: nil)
        for channel in Alerts.Channel.allCases {
            state.choices[channel.rawValue] = .init(enabled: true, registrationID: id,
                consentGeneration: String(repeating: channel == .askDJ ? "a" : "b", count: 32))
        }
        let storage = Alerts.Storage(load: { state }, save: { _ in Issue.record("Unexpected choice change") })
        let channels = try await Alerts.reconcile(wanted: [.askDJ, .moments], nativeToken: Data(repeating: 3, count: 32),
            registrationID: id, scope: "renewal", transport: current.operation, pairingGeneration: current.generation,
            environment: environment, storage: storage, isCurrent: { current.expiresAt > now }) { _, _ in
                Issue.record("Renewing transport must not issue a duplicate consent operation")
                throw DJConnectError.invalidResponse
            }
        #expect(channels == [.askDJ, .moments])
    }

    @Test func exactNeutralTranscriptAndReceiptCannotBindAnotherInstallationOrRole() async throws {
        let now: Int64 = 1_798_000_000_000
        let (challenge, original) = fields(now: now)
        let received = try parse(challenge: challenge, original: original, now: now)
        let digest = received.clientDataHash.map { String(format: "%02x", $0) }.joined()
        #expect(digest == "413046b247e0d6f384b8600de3faa2fcfea76a47457696e299c5e1b2c6b0711b")
        let bytes = try received.registration(key: Data(repeating: 3, count: 32).base64EncodedString(), proof: Data([1, 2]))
        let payload = try #require(try DirectRichWireJSON.parse(bytes, maximumBytes: 16_384).object)
        #expect(Set(payload.keys) == ["version", "operation_id", "apple_proof"])
        #expect(payload["apple_proof"]?.object?["proof_b64"] == .string("AQI="))

        let receipt: [String: DirectRichWireJSON] = [
            "version": .integer(1), "state": .string("registered"),
            "audience": .string(NeutralPairedTransportChallenge.audience), "operation_id": .string(operation),
            "ha_install_id": .string(expectedInstallation), "install_credential_id": .string("fixture-credential"),
            "pairing_generation": .string("fixture-pair"), "core_key_thumbprint": .string(String(repeating: "d", count: 64)),
            "client_type": .string("ios"), "apns_environment": .string(environment),
            "transcript_sha256": .string(digest), "evidence_expires_at_ms": .integer(now + 360_000),
        ]
        try received.validateReceipt(DirectRichWireJSON.object(receipt).canonicalData(), now: now)
        let expiry = now + 420_000
        let refreshed = try received.refreshedReceipt(DirectRichWireJSON.object(receipt).canonicalData(),
                                                       expiresAt: expiry, now: now + 380_000)
        try await checkAlertRenewal(received, saved: DirectRichWireJSON.object(receipt).canonicalData(),
                                   renewed: refreshed, now: now + 380_000)
        #expect(try DirectRichWireJSON.parse(refreshed, maximumBytes: 4_096).object ==
            receipt.merging(["evidence_expires_at_ms": .integer(expiry)], uniquingKeysWith: { _, latest in latest }))
        #expect(throws: DJConnectError.self) {
            _ = try received.refreshedReceipt(DirectRichWireJSON.object(receipt).canonicalData(),
                                              expiresAt: now, now: now)
        }
        for (field, value) in [("ha_install_id", .string("other-ha")), ("state", .string("pending")),
             ("transcript_sha256", .string(String(repeating: "a", count: 64))), ("opt_in", .bool(true))] as [(String, DirectRichWireJSON)] {
            let modified = receipt.merging([field: value], uniquingKeysWith: { _, new in new })
            #expect(throws: DJConnectError.self) {
                try received.validateReceipt(DirectRichWireJSON.object(modified).canonicalData(), now: now)
            }
        }
    }

    @Test func lostReceiptRecoveryUsesTheOriginalExpiredChallengeAndStagedProof() throws {
        let now: Int64 = 1_798_000_000_000
        let (challenge, original) = fields(now: now - 120_000)
        let retained = try parse(challenge: challenge, original: original, now: now, metadataOnly: true)
        #expect(!retained.isCurrent)
        let key = Data(repeating: 3, count: 32).base64EncodedString()
        let proof = Data([1, 2])
        let submitted = try retained.registration(key: key, proof: proof)
        #expect(try retained.receiptRecoveryRegistration(key: key, proof: proof, established: nil) == submitted)
        #expect(try retained.receiptRecoveryRegistration(key: key, proof: proof, established: (operation, key)) == submitted)
        #expect(throws: DJConnectError.invalidResponse) {
            try retained.receiptRecoveryRegistration(key: key, proof: proof, established: ("replaced-operation", key))
        }
        #expect(throws: DJConnectError.invalidResponse) {
            try retained.receiptRecoveryRegistration(key: key, proof: proof,
                established: (operation, Data(repeating: 4, count: 32).base64EncodedString()))
        }
        let digest = retained.clientDataHash.map { String(format: "%02x", $0) }.joined()
        let expiry = now + 360_000
        var receipt: [String: DirectRichWireJSON] = [
            "version": .integer(1), "state": .string("registered"),
            "audience": .string(NeutralPairedTransportChallenge.audience), "operation_id": .string(operation),
            "ha_install_id": .string(expectedInstallation), "install_credential_id": .string("fixture-credential"),
            "pairing_generation": .string("fixture-pair"), "core_key_thumbprint": .string(String(repeating: "d", count: 64)),
            "client_type": .string("ios"), "apns_environment": .string(environment),
            "transcript_sha256": .string(digest), "evidence_expires_at_ms": .integer(expiry),
        ]
        var response: [String: DirectRichWireJSON] = [
            "version": .integer(1), "state": .string("retained"),
            "expires_at_ms": .integer(expiry), "receipt": .object(receipt),
        ]
        let data = try DirectRichWireJSON.object(response).canonicalData()
        #expect(try retained.recoveredReceipt(data, now: now) == DirectRichWireJSON.object(receipt).canonicalData())
        #expect(throws: DJConnectError.invalidResponse) { try retained.recoveredReceipt(data, now: expiry) }
        response["expires_at_ms"] = .integer(expiry + 1)
        #expect(throws: DJConnectError.invalidResponse) {
            try retained.recoveredReceipt(DirectRichWireJSON.object(response).canonicalData(), now: now)
        }
        response["expires_at_ms"] = .integer(expiry)
        response["receipt"] = nil
        #expect(throws: DJConnectError.invalidResponse) {
            try retained.recoveredReceipt(DirectRichWireJSON.object(response).canonicalData(), now: now)
        }
        receipt["transcript_sha256"] = .string(String(repeating: "a", count: 64))
        response["receipt"] = .object(receipt)
        #expect(throws: DJConnectError.invalidResponse) {
            try retained.recoveredReceipt(DirectRichWireJSON.object(response).canonicalData(), now: now)
        }
    }

    @Test func lostReceiptRecoveryNegotiatesOnlyForRegisteredOrStaleIOS() throws {
        for state in ["absent", "pending", "registered", "expired", "expired_unregistered", "stale", "retired"] {
            let status = try NeutralPairedTransportStatus(body: DirectRichWireJSON.object([
                "version": .integer(1), "state": .string(state),
                "expires_at_ms": state == "absent" ? .null : .integer(42),
            ]).canonicalData())
            #expect(status.needsLostReceiptRecovery(clientType: "ios", hasSavedReceipt: false) ==
                (state == "registered" || state == "stale"))
            #expect(!status.needsLostReceiptRecovery(clientType: "ios", hasSavedReceipt: true))
            #expect(!status.needsLostReceiptRecovery(clientType: "macos", hasSavedReceipt: false))
        }
    }

    @Test func nativeMacProfileIsBoundInBothSignedObjectsAndBothResponses() async throws {
        typealias Profile = NeutralPairedTransportAttestationProfile
        let now: Int64 = 1_798_000_000_000
        let (mobileChallenge, mobileOriginal) = fields(now: now)
        let profile = Profile.macProjectRelease
        let named = DirectRichWireJSON.string(profile.rawValue)
        var challenge = mobileChallenge
        challenge["attestation_profile"] = named
        var original = mobileOriginal
        original["client_type"] = .string("macos")
        original["attestation_profile"] = named
        func parse(_ challenge: [String: DirectRichWireJSON], _ original: [String: DirectRichWireJSON],
                   client: String = "macos", apns: String = "sandbox", profile: Profile? = .macProjectRelease) throws
            -> NeutralPairedTransportChallenge {
            let envelope = try DirectRichWireJSON.object(["version": .integer(1), "challenge": .object(challenge),
                                                        "original": .object(original)]).canonicalData()
            return try .init(reply: envelope, installation: expectedInstallation, clientType: client,
                             environment: apns, profile: profile, started: .now, now: now)
        }
        let bound = try parse(challenge, original)
        let digest = bound.clientDataHash.map { String(format: "%02x", $0) }.joined()
        #expect(digest == "9c5cebdab3c6db03a50b79c3fb3e6f60e3ca3453058952d12f09ab8d344058ee")
        let exactTranscript = try DirectRichWireJSON.array([
            .string("DJC-INSTALLATION-PAIRED-TRANSPORT-V1"), .string("POST"),
            .string("/v1/push/native/installation/transport/register"), .object(challenge), .object(original),
        ]).canonicalData()
        #expect(bound.clientDataHash == Data(SHA256.hash(data: exactTranscript)))
        #expect(bound.clientDataHash != (try self.parse(challenge: mobileChallenge, original: mobileOriginal, now: now)).clientDataHash)
        let outgoing = try bound.registration(key: Data(repeating: 3, count: 32).base64EncodedString(), proof: Data([1]))
        let outgoingFields = try #require(DirectRichWireJSON.parse(outgoing, maximumBytes: 4096).object)
        #expect(Set(outgoingFields.keys) == ["version", "operation_id", "apple_proof"])
        var receipt: [String: DirectRichWireJSON] = [
            "version": .integer(1), "state": .string("registered"), "audience": .string(NeutralPairedTransportChallenge.audience),
            "operation_id": .string(operation), "ha_install_id": .string(expectedInstallation),
            "install_credential_id": .string("fixture-credential"), "pairing_generation": .string("fixture-pair"),
            "core_key_thumbprint": .string(String(repeating: "d", count: 64)), "client_type": .string("macos"),
            "apns_environment": .string("sandbox"), "transcript_sha256": .string(digest),
            "attestation_profile": named, "evidence_expires_at_ms": .integer(now + 360_000),
        ]
        let saved = try DirectRichWireJSON.object(receipt).canonicalData()
        try bound.validateReceipt(saved, now: now)
        func macStatus(_ state: String, expires: Int64) throws -> NeutralPairedTransportStatus {
            let body = try DirectRichWireJSON.object(["version": .integer(1), "state": .string(state),
                "expires_at_ms": .integer(expires), "attestation_profile": named]).canonicalData()
            return try .init(body: body, profile: profile)
        }
        let current = try macStatus("registered", expires: now + 420_000)
        let renewed = try current.refreshedMacProjectReceipt(saved, original: bound, now: now + 380_000)
        try await checkAlertRenewal(bound, saved: saved, renewed: renewed, now: now + 380_000)
        try bound.validateReceipt(renewed, now: now + 380_000)
        let earlier = try macStatus("registered", expires: now + 20)
        let shortened = try earlier.refreshedMacProjectReceipt(saved, original: bound, now: now)
        #expect(throws: DJConnectError.self) { try bound.validateReceipt(shortened, now: now + 21) }
        #expect(throws: DJConnectError.self) {
            _ = try earlier.refreshedMacProjectReceipt(saved, original: bound, now: now + 20)
        }
        for state in ["retired", "pending", "expired", "stale", "expired_unregistered", "expired_apple_evidence"] {
            let closed = try macStatus(state, expires: now + 100)
            #expect(throws: DJConnectError.self) {
                _ = try closed.refreshedMacProjectReceipt(saved, original: bound, now: now)
            }
        }
        var mismatched = receipt
        mismatched["operation_id"] = .string("other")
        let foreign = try DirectRichWireJSON.object(mismatched).canonicalData()
        #expect(throws: DJConnectError.self) {
            _ = try current.refreshedMacProjectReceipt(foreign, original: bound, now: now)
        }
        receipt["attestation_profile"] = nil
        #expect(throws: DJConnectError.self) {
            try bound.validateReceipt(DirectRichWireJSON.object(receipt).canonicalData(), now: now)
        }
        for invalid in [nil, .string("production"), .null] as [DirectRichWireJSON?] {
            var badChallenge = challenge; badChallenge["attestation_profile"] = invalid
            var badOriginal = original; badOriginal["attestation_profile"] = invalid
            #expect(throws: DJConnectError.self) { _ = try parse(badChallenge, original) }
            #expect(throws: DJConnectError.self) { _ = try parse(challenge, badOriginal) }
        }
        #expect(throws: DJConnectError.self) { _ = try parse(challenge, original, client: "ios") }
        #expect(throws: DJConnectError.self) { _ = try parse(challenge, original, apns: "production") }
        #expect(throws: DJConnectError.self) { _ = try parse(challenge, original, profile: nil) }
        let status: [String: DirectRichWireJSON] = ["version": .integer(1), "state": .string("pending"),
            "expires_at_ms": .integer(now + 100), "attestation_profile": named]
        let bytes = try DirectRichWireJSON.object(status).canonicalData()
        #expect(try NeutralPairedTransportStatus(body: bytes, profile: profile).state == .pending)
        #expect(throws: DJConnectError.self) { _ = try NeutralPairedTransportStatus(body: bytes) }
        #expect(Profile.selector(apnsEnvironment: "sandbox", profile: profile, operationID: operation) ==
            .object(["version": .integer(1), "apns_environment": .string("sandbox"),
                     "attestation_profile": named, "operation_id": .string(operation)]))
        #expect(Profile.selector(apnsEnvironment: "sandbox", profile: nil) ==
            .object(["version": .integer(1), "apns_environment": .string("sandbox")]))
    }

    @Test func macPolicySigningShapeDoesNotTreatAnAbsentGrantAsAnAppleProof() {
        typealias Profile = NeutralPairedTransportAttestationProfile
        func valid(bundle: String? = "dev.djconnect.mac", appID: String? = "ZEML4LPXH4.dev.djconnect.mac",
                   team: String? = "ZEML4LPXH4", aps: String? = "development", optIn: [String]? = ["CDhash"],
                   explicit: Bool = false, release: String? = Profile.macProjectRelease.rawValue) -> Bool {
            Profile.nativeMacSigningShape(bundleID: bundle, applicationID: appID, teamID: team, aps: aps, optIn: optIn,
                                          appAttestEnvironmentPresent: explicit, releaseProfile: release)
        }
        #expect(valid())
        #expect(!valid(explicit: true))
        #expect(!valid(bundle: "dev.djconnect.mac.track-insight-widget"))
        #expect(!valid(appID: "OTHER.dev.djconnect.mac"))
        #expect(!valid(team: nil))
        #expect(!valid(aps: "production"))
        #expect(!valid(aps: nil))
        #expect(!valid(optIn: ["CDhash", "*"]))
        #expect(!valid(release: nil))
        #expect(!valid(release: "macos_sandbox_apns_production_app_attest_v1"))
        #expect(!valid(release: "allow_all"))
    }

    @Test func activityRegistrationDoesNotConfuseEndOnlyAndScopedUpdateProof() {
        let terminal = DJConnectOrdinaryLiveActivityRegistration(operationID: "end", expiresAtMilliseconds: 10)
        let scoped = DJConnectOrdinaryLiveActivityRegistration(operationID: "update", expiresAtMilliseconds: 10,
            updateScope: .neutralExistingActivity)
        #expect(terminal.isCurrent(updateScope: nil, nowMilliseconds: 9))
        #expect(!terminal.isCurrent(updateScope: .neutralExistingActivity, nowMilliseconds: 9))
        #expect(!scoped.isCurrent(updateScope: nil, nowMilliseconds: 9))
        #expect(scoped.isCurrent(updateScope: .neutralExistingActivity, nowMilliseconds: 9))
        #expect(!scoped.isCurrent(updateScope: .neutralExistingActivity, nowMilliseconds: 10))
    }

    @Test func rejectsExpiredWrongPairOrUnknownChallengeFields() throws {
        let now: Int64 = 1_798_000_000_000
        let (challenge, original) = fields(now: now)
        for (field, value) in [("ha_install_id", .string("other-ha")), ("challenge_nonce", .string("bad")),
             ("operation_id", .string("replacement")), ("expires_at_ms", .integer(now)),
             ("expires_at_ms", .integer(now + 120_001)), ("permission", .bool(true))] as [(String, DirectRichWireJSON)] {
            let modified = challenge.merging([field: value], uniquingKeysWith: { _, new in new })
            #expect(throws: DJConnectError.self) {
                _ = try parse(challenge: modified, original: original, now: now)
            }
        }
        let wrongEnvironment = original.merging(["apns_environment": .string("production")], uniquingKeysWith: { _, new in new })
        #expect(throws: DJConnectError.self) {
            _ = try parse(challenge: challenge, original: wrongEnvironment, now: now)
        }
    }

    @Test func bootstrapRequiresClosedPairedStatusAndExactProofRequest() throws {
        for (body, status, expected) in [
            (#"{"version":1,"state":"ready"}"#, false, NeutralPairedTransportBootstrapReply.ready),
            (#"{"version":1,"state":"pending"}"#, false, NeutralPairedTransportBootstrapReply.pending),
            (#"{"error":"native_transport_bootstrap_proof_required"}"#, true, NeutralPairedTransportBootstrapReply.proofRequired),
        ] {
            #expect(try NeutralPairedTransportBootstrapReply(body: Data(body.utf8), isProofRequiredStatus: status) == expected)
        }
        for (body, status) in [
            (#"{"version":1,"state":"ready","consent":true}"#, false),
            (#"{"version":1,"state":"ready"}"#, true),
            (#"{"error":"native_transport_bootstrap_proof_required","version":1}"#, true),
            (#"{"error":"native_transport_bootstrap_proof_required"}"#, false),
            (#"{"version":1,"state":"pending","state":"ready"}"#, false),
        ] {
            #expect(throws: DJConnectError.self) {
                _ = try NeutralPairedTransportBootstrapReply(body: Data(body.utf8), isProofRequiredStatus: status)
            }
        }
    }

    #if os(macOS)
    @Test func signedMacProjectHostAndProtectedCanaryNeverFallBackToOneAnother() throws {
        typealias Route = DJConnectMacPushHostRoute
        typealias Wire = DJConnectMacCanaryWire
        let profile = NeutralPairedTransportAttestationProfile.macProjectRelease.rawValue
        let pin = Wire.Pin(version: 1, scope: Wire.scope, installationSHA256: String(repeating: "a", count: 64),
                           brokerCertificateSHA1: String(repeating: "b", count: 40), brokerCDHash: String(repeating: "c", count: 40))
        let marker = try JSONSerialization.jsonObject(with: Wire.encode(pin))
        #expect(Route.select(signedProfile: profile, marker: nil) == .projectRelease)
        #expect(Route.select(signedProfile: profile, marker: marker) == .protectedCanary(pin))
        for value in [nil, "", "macos_sandbox_apns_production_app_attest_v1", "unknown"] as [String?] {
            #expect(Route.select(signedProfile: value, marker: nil) == nil)
            #expect(Route.select(signedProfile: value, marker: marker) == nil)
        }
        for malformed: Any in [NSNull(), false, "invalid", ["version": 1]] as [Any] {
            #expect(Route.select(signedProfile: profile, marker: malformed) == nil)
        }
        var changed = try #require(marker as? [String: Any])
        changed["extra"] = "denied"
        #expect(Route.select(signedProfile: profile, marker: changed) == nil)
    }

    @Test func enrollmentJournalReopensExistingPairAndSupportsNewPair() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: support) }

        let original = Data("original challenge".utf8)
        let first = try NeutralPairedTransportJournal(name: "original-pair", supportDirectory: support)
        #expect(try !first.isOccupied())
        try first.claim(original: original)

        let reopened = try NeutralPairedTransportJournal(name: "original-pair", supportDirectory: support)
        #expect(try reopened.isOccupied())
        #expect(try reopened.current().journal.original() == original)
        try first.retainReceipt(Data("first receipt".utf8))
        let currentReceipt = Data("current receipt".utf8)
        try reopened.retainReceipt(currentReceipt)
        #expect(try first.savedReceipt() == currentReceipt)
        #expect(try !first.hasRetainedRenewalEvidence())
        let refreshed = Data("verified newer receipt".utf8)
        try reopened.retainRefreshedReceipt(refreshed)
        try reopened.retainRenewalEvidenceConfirmation()
        #expect(try first.savedReceipt() == refreshed)
        #expect(try first.hasRetainedRenewalEvidence())

        let newPair = try NeutralPairedTransportJournal(name: "new-pair", supportDirectory: support)
        #expect(try !newPair.isOccupied())
        try newPair.claim(original: Data("new challenge".utf8))
        #expect(try newPair.savedReceipt() == nil)
        #expect(try !newPair.hasRetainedRenewalEvidence())
        #expect(try first.original() == original)
    }

    @Test func enrollmentJournalPersistsTheExpiredEvidencePredecessorWithItsSuccessor() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: support) }

        let now: Int64 = 1_798_000_000_000
        let (firstChallenge, firstOriginal) = fields(now: now)
        let first = try parse(challenge: firstChallenge, original: firstOriginal, now: now)
        let journal = try NeutralPairedTransportJournal(name: "original-pair", supportDirectory: support)
        try journal.claim(original: first.reply)
        try journal.retainReceipt(Data("original receipt".utf8))
        var nextChallenge = firstChallenge
        var nextOriginal = firstOriginal
        nextOriginal["operation_id"] = .string("new-operation")
        nextChallenge["operation_id"] = .string("new-operation")
        let next = try parse(challenge: nextChallenge, original: nextOriginal, now: now)
        _ = try journal.claimSuccessor(next, expiredEvidencePredecessor: first.operationID)

        let reopened = try NeutralPairedTransportJournal(name: "original-pair", supportDirectory: support)
        let selection = try reopened.current()
        #expect(selection.successor == next.operationID)
        #expect(try selection.journal.expiredEvidencePredecessor() == first.operationID)
        #expect(try selection.journal.original() == next.reply && selection.journal.savedReceipt() == nil)
        #expect(try reopened.savedReceipt() == Data("original receipt".utf8))
        #expect(throws: DJConnectError.invalidResponse) {
            _ = try reopened.claimSuccessor(next, expiredEvidencePredecessor: "other-operation")
        }
    }

    @Test func enrollmentJournalRejectsExistingNonDirectoryAndSymlink() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appendingPathComponent("DJConnectNeutralPairedTransport-v1")

        try Data([0]).write(to: root)
        #expect(throws: DJConnectError.self) {
            _ = try NeutralPairedTransportJournal(name: "pair", supportDirectory: support)
        }
        try FileManager.default.removeItem(at: root)

        let unrelated = support.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: unrelated)
        #expect(throws: DJConnectError.self) {
            _ = try NeutralPairedTransportJournal(name: "pair", supportDirectory: support)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: unrelated.path).isEmpty)
    }
    #endif

    @Test @MainActor func staleTransportRequiresRestoreWhileRegisteredTransportKeepsCurrentEvidence() async throws {
        enum RestoreFailure: Error, Equatable { case unavailable }
        let stale = try NeutralPairedTransportStatus(body: Data(
            #"{"version":1,"state":"stale","expires_at_ms":42}"#.utf8))
        let registered = try NeutralPairedTransportStatus(body: Data(
            #"{"version":1,"state":"registered","expires_at_ms":600000}"#.utf8))
        var calls = 0
        func unavailable() async throws -> Int {
            calls += 1
            throw RestoreFailure.unavailable
        }

        await #expect(throws: RestoreFailure.unavailable) {
            try await stale.restoreEvidenceReply(hasRetainedEvidence: true, exchange: unavailable)
        }
        #expect(calls == 1)
        let restored = try await stale.restoreEvidenceReply(hasRetainedEvidence: true, exchange: { 84 })
        #expect(restored == 84)
        let stillRegistered = try await registered.restoreEvidenceReply(hasRetainedEvidence: false, exchange: unavailable)
        #expect(stillRegistered == nil)
        let alreadyRetained = try await registered.restoreEvidenceReply(
            hasRetainedEvidence: true, now: 299_999, exchange: unavailable)
        #expect(alreadyRetained == nil)
        #expect(calls == 2)
        let renewed = try await registered.restoreEvidenceReply(
            hasRetainedEvidence: true, now: 300_000, exchange: { 900_000 })
        #expect(renewed == 900_000)
        let stillValid = try await registered.restoreEvidenceReply(
            hasRetainedEvidence: true, now: 300_001, exchange: unavailable)
        #expect(stillValid == nil)
        #expect(calls == 3)
        await #expect(throws: CancellationError.self) {
            try await registered.restoreEvidenceReply(hasRetainedEvidence: false, exchange: { () async throws -> Int in
                throw CancellationError()
            })
        }
    }

    @Test func onlyHardAppleExpiryCanReplaceAnEstablishedPhoneRegistration() throws {
        for state in ["absent", "pending", "registered", "expired", "expired_unregistered", "stale", "retired", "expired_apple_evidence"] {
            let status = try NeutralPairedTransportStatus(body: DirectRichWireJSON.object([
                "version": .integer(1), "state": .string(state),
                "expires_at_ms": state == "absent" ? .null : .integer(42),
            ]).canonicalData())
            #expect(status.permitsExpiredEvidenceRecovery(clientType: "ios", now: 42) == (state == "expired_apple_evidence"))
            #expect(!status.permitsExpiredEvidenceRecovery(clientType: "ios", now: 41))
            #expect(!status.permitsExpiredEvidenceRecovery(clientType: "macos", now: 42))
            #expect(!status.permitsNewChallenge(predecessorExpiry: 42, submitted: true,
                                               hasReceipt: true, hasEstablishedKey: true))
        }
        let selector = NeutralPairedTransportAttestationProfile.selector(apnsEnvironment: "sandbox",
            profile: nil, expiredPredecessorID: "previous-op")
        #expect(try selector.canonicalData() == Data(#"{"apns_environment":"sandbox","expired_predecessor_id":"previous-op","version":1}"#.utf8))
    }

    @Test func onlyExactExpiryWithoutRegistrationCanRequestAnotherChallenge() throws {
        for state in ["absent", "pending", "registered", "expired", "expired_unregistered", "stale", "retired"] {
            let expiry: DirectRichWireJSON = state == "absent" ? .null : .integer(42)
            let status = try NeutralPairedTransportStatus(body: DirectRichWireJSON.object([
                "version": .integer(1), "state": .string(state), "expires_at_ms": expiry,
            ]).canonicalData())
            #expect(status.permitsNewChallenge(predecessorExpiry: 42, submitted: false,
                                               hasReceipt: false, hasEstablishedKey: false) ==
                    (state == "expired" || state == "expired_unregistered"))
            #expect(!status.permitsNewChallenge(predecessorExpiry: 43, submitted: false,
                                                hasReceipt: false, hasEstablishedKey: false))
            #expect(status.permitsNewChallenge(predecessorExpiry: 42, submitted: true,
                                               hasReceipt: false, hasEstablishedKey: false) ==
                    (state == "expired_unregistered"))
            #expect(!status.permitsNewChallenge(predecessorExpiry: 42, submitted: false,
                                                hasReceipt: true, hasEstablishedKey: false))
            #expect(!status.permitsNewChallenge(predecessorExpiry: 42, submitted: false,
                                                hasReceipt: false, hasEstablishedKey: true))
        }
        for body in [
            #"{"version":1,"state":"absent","expires_at_ms":42}"#,
            #"{"version":1,"state":"expired","expires_at_ms":null}"#,
            #"{"version":1,"state":"expired","expires_at_ms":0}"#,
            #"{"version":1,"state":"expired","expires_at_ms":42,"ready":true}"#,
            #"{"version":1,"state":"restored","expires_at_ms":42}"#,
        ] {
            #expect(throws: DJConnectError.self) {
                _ = try NeutralPairedTransportStatus(body: Data(body.utf8))
            }
        }
    }

    @Test func successorNeedsFreshOperationAndUnchangedOriginalPair() throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let (oldChallenge, oldOriginal) = fields(now: now - 120_000)
        let previous = try parse(challenge: oldChallenge, original: oldOriginal, now: now, metadataOnly: true)
        #expect(!previous.isCurrent)

        var (nextChallenge, nextOriginal) = fields(now: now)
        nextChallenge["operation_id"] = .string("successor")
        nextOriginal["operation_id"] = .string("successor")
        let successor = try parse(challenge: nextChallenge, original: nextOriginal, now: now)
        #expect(successor.isSuccessor(of: previous))
        #expect(!successor.isSuccessor(of: successor))
        #expect(!(try parse(challenge: nextChallenge, original: nextOriginal, now: now,
                            metadataOnly: true).isSuccessor(of: previous)))
        for key in ["pair_binding", "owner_binding", "device_binding", "core_key_thumbprint", "pairing_generation"] {
            let changed = nextOriginal.merging([key: .string(String(repeating: "e", count: 64))]) { _, new in new }
            #expect(!(try parse(challenge: nextChallenge, original: changed, now: now).isSuccessor(of: previous)))
        }
        nextChallenge["install_credential_id"] = .string("replacement-credential")
        #expect(!(try parse(challenge: nextChallenge, original: nextOriginal, now: now).isSuccessor(of: previous)))
    }

    @Test func neutralEnrollmentUsesOnlyTheVerifiedRemoteOfTheCurrentPair() throws {
        let local = try #require(URL(string: "http://ha.local:8123"))
        let remote = try #require(URL(string: "https://ha.example"))
        let newlyAdvertised = try #require(URL(string: "https://other.example"))
        let saved = DJConnectNeutralHTTPSRoute(pairing: "own-pair", verifiedOrigin: remote)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: remote,
                                                  saved: saved, pairing: "own-pair") == remote)
        let normalizedRemote = try #require(URL(string: "https://HA.example:443/"))
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: normalizedRemote,
                                                  saved: saved, pairing: "own-pair") == remote)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: newlyAdvertised,
                                                  saved: saved, pairing: "own-pair") == nil)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: remote,
                                                  saved: nil, pairing: "own-pair") == nil)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: remote,
                                                  saved: saved, pairing: "replacement-pair") == nil)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: remote, configuredRemote: newlyAdvertised,
                                                  saved: nil, pairing: "own-pair") == remote)
        for raw in ["https://ha.example/next", "https://ha.example?forward=true",
                    "https://someone@ha.example", "https://ha.example:8443"] {
            let alternative = try #require(URL(string: raw))
            #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: alternative,
                                                      saved: saved, pairing: "own-pair") == nil)
        }
    }

    @Test func authenticatedStatusCanConfirmTheExistingHTTPSRoute() throws {
        let configured = try #require(URL(string: "https://ha.example"))
        let advertised = try #require(URL(string: "https://HA.example:443/"))
        let local = try #require(URL(string: "http://ha.local:8123"))
        let replacement = try #require(URL(string: "https://replacement.example"))
        #expect(DJConnectNeutralHTTPSRoute.confirmationCandidate(
            previous: configured, advertised: advertised, configured: configured) == configured)
        #expect(DJConnectNeutralHTTPSRoute.confirmationCandidate(
            previous: configured, advertised: replacement, configured: configured) == nil)
        #expect(DJConnectNeutralHTTPSRoute.confirmationCandidate(
            previous: configured, advertised: replacement, configured: replacement) == nil)
        #expect(DJConnectNeutralHTTPSRoute.confirmationCandidate(
            previous: local, advertised: local, configured: local) == nil)
        #expect(DJConnectNeutralHTTPSRoute.select(activeStatusOrigin: local, configuredRemote: configured,
                                                  saved: nil, pairing: "own-pair") == nil)
    }

    @Test func retainedAttestationPublicKeyMustMatchTheEstablishedAppleKeyID() throws {
        // Public self-signed P-256 fixture only. It is not an Apple receipt.
        let certificate = try #require(Data(base64Encoded: """
        MIIBfjCCASSgAwIBAgIUdzxtqTeO+qWxJKUvFWNiYmsqFlMwCgYIKoZIzj0EAwIw
        JTEjMCEGA1UEAwwaREpDb25uZWN0IHRlc3QgY2VydGlmaWNhdGUwHhcNMjYxMjA0
        MDg1NTEzWhcNMjYxMjA1MDg1NTEzWjAlMSMwIQYDVQQDDBpESkNvbm5lY3QgdGVz
        dCBjZXJ0aWZpY2F0ZTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABNIMku/wjHyd
        YpjO+VhLRttiINSmee8DPCngEXKzZPclTSp4uXgmYlPIY+FvNOADVaRsX+P5r/Jy
        U2vtQ7uOqPWjMjAwMB0GA1UdDgQWBBTvp90QfkS0crmF+4/zYOpmnv0l3jAPBgNV
        HRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIDLq+i0CfguSKYXjhnK1x+Co
        zQSHt57kkyDJBuPOc6ZuAiEAraxXA5Aon1v8se3T7imT2ojWuEExy2VwVzyC7Snj
        4sk=
        """, options: .ignoreUnknownCharacters))
        let publicSPKI = try #require(Data(base64Encoded:
            "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE0gyS7/CMfJ1imM75WEtG22Ig1KZ57wM8KeARcrNk9yVNKni5eCZiU8hj4W804ANVpGxf4/mv8nJTa+1Du46o9Q=="))
        let keyID = "nkAX+zWLVo05v6YXUIVKbVUovc5/H5DjgC3pHBM+2a4="

        func item(_ major: UInt8, _ body: Data) -> Data {
            let count = body.count
            let prefix: [UInt8] = count < 24 ? [major << 5 | UInt8(count)]
                : [major << 5 | 25, UInt8(count >> 8), UInt8(count & 255)]
            return Data(prefix) + body
        }
        func text(_ value: String) -> Data { item(3, Data(value.utf8)) }
        let fmt = text("fmt") + text("apple-appattest")
        let authentication = text("authData") + item(2, Data(repeating: 0, count: 100))
        let chain = text("x5c") + Data([0x82]) + item(2, certificate) + item(2, Data([1]))
        let statement = text("attStmt") + Data([0xA2]) + text("receipt") + item(2, Data([1])) + chain
        let valid = Data([0xA3]) + statement + authentication + fmt
        #expect(try NeutralAppAttestPublicEvidence.publicKey(attestation: valid, keyID: keyID) == publicSPKI)
        let duplicate = Data([0xA3]) + fmt + fmt + statement
        let missingReceipt = text("attStmt") + Data([0xA1]) + chain
        let incomplete = Data([0xA3]) + fmt + authentication + missingReceipt
        let malformedInputs: [Data] = [Data(valid.dropLast()), valid + Data([0]), duplicate, incomplete]
        for malformed in malformedInputs {
            #expect(throws: (any Error).self) {
                _ = try NeutralAppAttestPublicEvidence.publicKey(attestation: malformed, keyID: keyID)
            }
        }
        #expect(throws: (any Error).self) {
            _ = try NeutralAppAttestPublicEvidence.publicKey(attestation: valid,
                keyID: Data(repeating: 0, count: 32).base64EncodedString())
        }
    }

    @Test func ordinaryActivityReadinessAcceptsOnlyTheExactTerminalScope() throws {
        let reply: [String: DirectRichWireJSON] = [
            "contract_version": .integer(1), "ready": .bool(true), "installation_id": .string("installation"),
            "session_id": .string("session"), "consent_revision": .integer(7), "platform": .string("ipados"),
            "apns_environment": .string("production"), "token_role": .string("live_activity_update"),
            "terminal_end_only": .bool(true),
        ]
        func check(_ values: [String: DirectRichWireJSON]) throws {
            try OrdinaryLiveActivityTargetProof.validateTerminalReadiness(
                DirectRichWireJSON.object(values).canonicalData(), installation: "installation", session: "session",
                consentRevision: 7, platform: "ipados", environment: "production")
        }
        try check(reply)
        let changes: [(String, DirectRichWireJSON)] = [
            ("terminal_end_only", .bool(false)), ("ready", .bool(false)), ("token_role", .string("host_wake")),
            ("session_id", .string("other")), ("consent_revision", .integer(6)), ("apns_environment", .string("sandbox")),
            ("installation_id", .string("other")), ("allows_updates", .bool(true)),
        ]
        for (field, value) in changes {
            let modified = reply.merging([field: value]) { _, new in new }
            #expect(throws: DJConnectError.self) { try check(modified) }
        }
    }

    @Test func ordinaryActivityChallengeBindsRotationAndUsesExactAPITranscript() throws {
        let now: Int64 = 1_800_000_000_000
        let observation = try #require(DJConnectActivityPushToken(token: Data(repeating: 1, count: 32),
            activityID: "activity-id", presentationID: "present-id"))
        let attributes = Data(#"{"presentationID":"present-id"}"#.utf8)
        let tokenDigest = OrdinaryLiveActivityTargetProof.hex(Data(SHA256.hash(data: observation.token)))
        let attributeDigest = OrdinaryLiveActivityTargetProof.hex(Data(SHA256.hash(data: attributes)))
        let operation = "11111111-2222-4333-8444-555555555555"
        let consent = "11111111-2222-4333-8444-666666666666"
        let previous = "11111111-2222-4333-8444-777777777777"
        let challengeID = "11111111-2222-4333-8444-888888888888"
        let authorization = String(repeating: "f", count: 64)
        let target = DJConnectOrdinaryLiveActivityTarget(observation: observation,
            presentationGeneration: "present-epoch", attributesUTF8: attributes)
        let expected = OrdinaryLiveActivityTargetProof.Expected(sessionID: "session", purposeID: "purpose",
            authorizationSHA256: authorization, purposeExpiresAt: now + 900_000,
            consentRevision: 7, consentGeneration: consent, transportOperation: "transport",
            platform: "ios", environment: "sandbox", target: target, previousOperation: previous)
        let request = try #require(try DirectRichWireJSON.parse(expected.challengeRequest(now: now), maximumBytes: 4096).object)
        #expect(request["native_token_sha256"] == .string(tokenDigest))
        #expect(request["apns_token"] == nil)
        #expect(request["expected_registration_operation_id"] == .string(previous))
        let original: [String: DirectRichWireJSON] = [
            "version": .integer(1), "token_role": .string("live_activity_update"),
            "transport_operation_id": .string("transport"), "operation_id": .string(operation),
            "role_core_key_thumbprint": .string(String(repeating: "a", count: 64)),
            "owner_binding_sha256": .string(String(repeating: "b", count: 64)),
            "device_binding_sha256": .string(String(repeating: "c", count: 64)),
            "source_binding_sha256": .string(String(repeating: "d", count: 64)),
            "session_binding_sha256": .string(String(repeating: "e", count: 64)),
            "platform": .string("ios"), "apns_environment": .string("sandbox"),
            "consent_generation": .string(consent), "original_authorize_request_sha256": .string(authorization),
            "activity_id": .string(observation.activityID), "presentation_id": .string(observation.presentationID),
            "presentation_generation": .string(target.presentationGeneration),
            "attributes_utf8_sha256": .string(attributeDigest), "native_token_sha256": .string(tokenDigest),
            "expected_registration_operation_id": .string(previous), "issued_at_ms": .integer(now),
            "expires_at_ms": .integer(now + 4_000), "original_activity_expires_at_ms": .integer(now + 900_000),
        ]
        let challenge: [String: DirectRichWireJSON] = [
            "version": .integer(1), "challenge_id": .string(challengeID), "first_role": .bool(true),
            "nonce_b64url": .string(String(repeating: "A", count: 43)), "deadline_ms": .integer(now + 3_500),
            "original_sha256": .string(try DirectRichWireJSON.object(original).digest()),
        ]
        func parse(_ original: [String: DirectRichWireJSON], _ challenge: [String: DirectRichWireJSON],
                   using requested: OrdinaryLiveActivityTargetProof.Expected? = nil) throws
            -> OrdinaryLiveActivityTargetProof {
            let outer = DirectRichWireJSON.object([
                "contract_version": .integer(1), "original": .object(original), "challenge": .object(challenge),
            ])
            return try .init(reply: outer.canonicalData(), expected: requested ?? expected, started: .now, now: now)
        }
        let proof = try parse(original, challenge)
        #expect(proof.challengeID == challengeID)
        #expect(OrdinaryLiveActivityTargetProof.hex(proof.clientDataHash) == "34a4785e2894ee1e8b88cd53e6a2a2f826ab3f264e86118afc4efff56616649f")
        let receipt: [String: DirectRichWireJSON] = [
            "version": .integer(1), "state": .string("registered"), "token_role": .string("live_activity_update"),
            "activity_id": .string(observation.activityID), "presentation_id": .string(observation.presentationID),
            "presentation_generation": .string(target.presentationGeneration),
            "registration_operation_id": .string(operation), "consent_generation": .string(consent),
            "apns_environment": .string("sandbox"), "expires_at_ms": .integer(now + 900_000),
        ]
        #expect(try proof.registration(from: DirectRichWireJSON.object(receipt).canonicalData()).operationID == operation)
        #expect(request["update_scope"] == nil)
        #expect(try proof.registration(from: DirectRichWireJSON.object(receipt).canonicalData()).updateScope == nil)
        var scoped = expected
        scoped.updateScope = .neutralExistingActivity
        let scope = DirectRichWireJSON.string("neutral_existing_activity_v1")
        let scopedRequest = try DirectRichWireJSON.parse(scoped.challengeRequest(now: now), maximumBytes: 4096)
        #expect(scopedRequest.object?["update_scope"] == scope)
        let scopedOriginal = original.merging(["update_scope": scope]) { _, new in new }
        let scopedDigest = try DirectRichWireJSON.object(scopedOriginal).digest()
        let scopedChallenge = challenge.merging(["original_sha256": .string(scopedDigest)]) { _, new in new }
        let scopedProof = try parse(scopedOriginal, scopedChallenge, using: scoped)
        #expect(scopedProof.clientDataHash != proof.clientDataHash)
        #expect(throws: DJConnectError.self) { _ = try parse(scopedOriginal, scopedChallenge) }
        #expect(throws: DJConnectError.self) { _ = try parse(original, challenge, using: scoped) }
        let scopedReceipt = receipt.merging(["update_scope": scope]) { _, new in new }
        #expect(try scopedProof.registration(from: DirectRichWireJSON.object(scopedReceipt).canonicalData()).updateScope == .neutralExistingActivity)
        #expect(throws: DJConnectError.self) {
            _ = try scopedProof.registration(from: DirectRichWireJSON.object(receipt).canonicalData())
        }
        #expect(throws: DJConnectError.self) {
            _ = try proof.registration(from: DirectRichWireJSON.object(scopedReceipt).canonicalData())
        }
        let wrongReceipt = receipt.merging(["registration_operation_id": .string(previous)]) { _, new in new }
        #expect(throws: DJConnectError.self) {
            _ = try proof.registration(from: DirectRichWireJSON.object(wrongReceipt).canonicalData())
        }

        let wrongOriginal: [(String, DirectRichWireJSON)] = [
            ("token_role", .string("host_wake")), ("native_token_sha256", .string(attributeDigest)),
            ("expected_registration_operation_id", .null), ("consent_generation", .string(previous)),
            ("original_activity_expires_at_ms", .integer(now + 900_001)),
        ]
        for (field, wrongValue) in wrongOriginal {
            let changed = original.merging([field: wrongValue]) { _, new in new }
            let changedDigest = try DirectRichWireJSON.object(changed).digest()
            let supplied = challenge.merging(["original_sha256": .string(changedDigest)]) { _, new in new }
            #expect(throws: DJConnectError.self) { _ = try parse(changed, supplied) }
        }
        let late = challenge.merging(["deadline_ms": .integer(now + 4_001)]) { _, new in new }
        #expect(throws: DJConnectError.self) { _ = try parse(original, late) }
    }

    @Test func unavailableOrWithdrawnChallengeCannotClaimOrEnterTheSDK() async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let (challenge, original) = fields(now: now)
        var calls: [String] = []
        var current = true
        for unavailable in [true, false] {
            calls = []
            current = true
            await #expect(throws: (any Error).self) {
                try await NeutralPairedTransportOperation.run(challenge: {
                    calls.append("challenge")
                    if unavailable { throw DJConnectError.invalidResponse }
                    current = false
                    return try parse(challenge: challenge, original: original, now: now)
                }, claim: { admitted in
                    #expect(admitted.operationID == operation)
                    calls.append("claim")
                }, generate: {
                    calls.append("generate")
                    return Data(repeating: 3, count: 32).base64EncodedString()
                }, attest: { _, _ in
                    calls.append("attest")
                    return Data([0])
                }, register: { _, _, _ in calls.append("register") }, isCurrent: { current })
            }
            #expect(calls == ["challenge"])
        }
    }

    @Test func stagesOneClaimBeforeKeyAttestationAndRetainsOwnerAfterEveryAwait() async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let (challenge, original) = fields(now: now)
        var calls: [String] = []
        let key = Data(repeating: 3, count: 32).base64EncodedString()
        try await NeutralPairedTransportOperation.run(challenge: {
            calls.append("challenge")
            return try parse(challenge: challenge, original: original, now: now)
        }, claim: { admitted in
            #expect(admitted.operationID == operation)
            calls.append("claim")
        }, generate: {
            calls.append("generate")
            return key
        }, attest: { supplied, hash in
            calls.append("attest")
            #expect(supplied == key && hash.count == 32)
            return Data([42])
        }, register: { original, supplied, bytes in
            calls.append("register")
            #expect(original.operationID == operation && supplied == key && bytes == Data([42]))
        }, isCurrent: { true })
        #expect(calls == ["challenge", "claim", "generate", "attest", "register"])
    }
}
