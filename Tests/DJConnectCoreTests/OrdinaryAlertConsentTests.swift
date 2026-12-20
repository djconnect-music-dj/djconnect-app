import Foundation
import Testing
@testable import DJConnectCore

@MainActor @Suite struct OrdinaryAlertConsentTests {
    private typealias JSON = DirectRichWireJSON
    private typealias Alert = OrdinaryAlertConsent

    private final class Journal {
        var state = Alert.State()
        var storage: Alert.Storage { .init(load: { self.state }, save: { self.state = $0 }) }
    }

    private let askConsent = String(repeating: "a", count: 32)
    private let momentsConsent = String(repeating: "b", count: 32)
    private let first = Data(repeating: 49, count: 32)
    private let second = Data(repeating: 84, count: 32)
    private let pairing = "paired-generation"

    private func fields(_ data: Data) throws -> [String: JSON] {
        try #require(JSON.parse(data, maximumBytes: 8192).object)
    }

    private func response(_ request: [String: JSON], state: String, registration: String,
                          additional: [String: JSON], pairing: String? = nil) throws -> Data {
        let operation = try #require(request["operation_id"]?.string)
        #expect(DirectRichRequest.isUUID(operation))
        var fields: [String: JSON] = ["version": .integer(1), "state": .string(state),
            "operation_id": .string(operation), "pairing_generation": .string(pairing ?? self.pairing),
            "registration_id": .string(registration)]
        for (key, value) in additional { fields[key] = value }
        return try JSON.object(fields).canonicalData()
    }

    private func apply(_ change: Alert.Change, scope: String = "current-paired-provider", journal: Journal,
                       exchange: (Data) async throws -> Data) async throws -> Alert.Outcome {
        let result = try await Alert.perform(.submit(change), scope: scope, transport: "current-transport",
            pairingGeneration: pairing, environment: "production", storage: journal.storage,
            isCurrent: { true }) { path, body in
            #expect(path == Alert.path)
            return try await exchange(body)
        }
        return try #require(result)
    }

    private func recover(_ lane: Alert.Lane, transport: String = "current-transport", journal: Journal,
                         exchange: (Data) async throws -> Data) async throws -> Alert.Outcome? {
        try await Alert.perform(.status(lane), scope: "current-paired-provider", transport: transport,
            pairingGeneration: pairing, environment: "production", storage: journal.storage,
            isCurrent: { true }) { path, body in
            #expect(path == Alert.path + "/status")
            return try await exchange(body)
        }
    }

    @Test func rotationDoesNotRewriteChannelReceiptsAndWithdrawalUsesTheOriginalReference() async throws {
        let journal = Journal()
        for (channel, generation) in [(Alert.Channel.askDJ, askConsent), (.moments, momentsConsent)] {
            _ = try await apply(.register(channel, nativeToken: first, privateReplyReadback: channel == .askDJ),
                                journal: journal) { bytes in
                let request = try fields(bytes)
                #expect(Set(request.keys) == ["version", "operation_id", "transport_operation_id", "apns_environment",
                    "action", "enabled", "channel", "previous", "apns_token", "private_reply_readback"])
                #expect(request["action"] == .string("register"))
                #expect(request["enabled"] == .bool(true))
                #expect(request["previous"] == .null)
                #expect(request["apns_token"] == .string(String(repeating: "31", count: 32)))
                #expect(request["private_reply_readback"] == .bool(channel == .askDJ))
                #expect(journal.state.pending[channel.rawValue]?.operationID == request["operation_id"]?.string)
                #expect(journal.state.pending[channel.rawValue]?.action == .register)
                return try response(request, state: "registered", registration: "recipient-a",
                    additional: ["channel": .string(channel.rawValue), "consent_generation": .string(generation)])
            }
        }
        let choices = journal.state.choices
        let rotated = try await apply(.rotate(nativeToken: second), journal: journal) { bytes in
            let request = try fields(bytes)
            #expect(Set(request.keys) == ["version", "operation_id", "transport_operation_id", "apns_environment",
                "action", "previous_registration_id", "apns_token"])
            #expect(request["action"] == .string("rotate"))
            #expect(request["previous_registration_id"] == .string("recipient-a"))
            #expect(request["apns_token"] == .string(String(repeating: "54", count: 32)))
            return try response(request, state: "rotated", registration: "recipient-b", additional: ["recipient_generation": .integer(2)])
        }
        #expect(rotated == .rotated(.init(registrationID: "recipient-b", generation: 2)))
        #expect(journal.state.choices == choices)
        let ask = try #require(choices[Alert.Channel.askDJ.rawValue])
        _ = try await apply(.withdraw(.askDJ), journal: journal) { bytes in
            let request = try fields(bytes)
            #expect(Set(request.keys) == ["version", "operation_id", "transport_operation_id", "apns_environment",
                "action", "enabled", "channel", "previous"])
            #expect(request["enabled"] == .bool(false))
            #expect(request["previous"] == ask.reference)
            return try response(request, state: "withdrawn", registration: ask.registrationID,
                additional: ["channel": .string("ask_dj"), "consent_generation": .string(ask.consentGeneration)])
        }
        #expect(journal.state.choices["ask_dj"]?.enabled == false)
        #expect(journal.state.choices["dj_moments_v1"] == choices["dj_moments_v1"])
        #expect(journal.state.recipient?.registrationID == "recipient-b")
        #expect(journal.state.pending.isEmpty)
        let persisted = String(decoding: try JSONEncoder().encode(journal.state), as: UTF8.self)
        #expect(!persisted.contains(String(repeating: "31", count: 32)))
        #expect(!persisted.contains(String(repeating: "54", count: 32)))
    }

    @Test func lostResponsesAndForeignPairReceiptsRemainUnresolvedWithoutReplaying() async throws {
        let journal = Journal()
        await #expect(throws: URLError.self) {
            _ = try await apply(.register(.askDJ, nativeToken: first, privateReplyReadback: true), journal: journal) { _ in
                throw URLError(.networkConnectionLost)
            }
        }
        let originalPending = try #require(journal.state.pending["ask_dj"])
        journal.state = try JSONDecoder().decode(Alert.State.self, from: JSONEncoder().encode(journal.state))
        await #expect(throws: Alert.Failure.outcomeUnresolved) {
            _ = try await apply(.register(.askDJ, nativeToken: second, privateReplyReadback: true), journal: journal) { _ in
                Issue.record("Uncertain choice was sent again")
                return Data()
            }
        }
        await #expect(throws: DJConnectError.self) {
            _ = try await apply(.register(.moments, nativeToken: first, privateReplyReadback: false), journal: journal) { bytes in
                try response(fields(bytes), state: "registered", registration: "foreign-recipient",
                    additional: ["channel": .string("dj_moments_v1"), "consent_generation": .string(momentsConsent)],
                    pairing: "foreign-pair")
            }
        }
        #expect(journal.state.choices.isEmpty)
        #expect(journal.state.recipient == nil)
        #expect(journal.state.pending["ask_dj"] == originalPending)
        #expect(journal.state.pending["dj_moments_v1"] != nil)
    }

    @Test func exactPreDispatchRejectionReleasesOnlyItsOwnPendingOperation() async throws {
        let journal = Journal()
        await #expect(throws: Alert.Failure.self) {
            _ = try await apply(.register(.askDJ, nativeToken: first, privateReplyReadback: true), journal: journal) { bytes in
                let operation = try #require(fields(bytes)["operation_id"]?.string)
                throw Alert.Failure.notDispatched(operation)
            }
        }
        #expect(journal.state.pending.isEmpty)
        await #expect(throws: Alert.Failure.self) {
            _ = try await apply(.register(.moments, nativeToken: first, privateReplyReadback: false), journal: journal) { _ in
                throw Alert.Failure.notDispatched(UUID().uuidString.lowercased())
            }
        }
        #expect(journal.state.pending["dj_moments_v1"] != nil)
    }

    @Test func normalChoicesUseConfirmedVisibleRecipientAndWithdrawIndependently() async throws {
        let journal = Journal()
        var recorded: [(String, String)] = []
        func reconcile(_ wanted: Set<Alert.Channel>, token: Data?, registration: String?) async throws -> Set<DJConnectPushChannel> {
            try await Alert.reconcile(wanted: wanted, nativeToken: token, registrationID: registration,
                scope: "app-lifecycle", transport: "current-transport", pairingGeneration: pairing,
                environment: "production", storage: journal.storage, isCurrent: { true }) { path, bytes in
                    #expect(path == Alert.path)
                    let request = try fields(bytes)
                    let action = try #require(request["action"]?.string)
                    let channel = try #require(request["channel"]?.string)
                    recorded.append((action, channel))
                    return try response(request, state: action == "register" ? "registered" : "withdrawn",
                        registration: "recipient-a", additional: ["channel": .string(channel),
                            "consent_generation": .string(channel == "ask_dj" ? askConsent : momentsConsent)])
                }
        }

        #expect(try await reconcile([.askDJ, .moments], token: first, registration: nil) == [])
        #expect(recorded.isEmpty)
        #expect(try await reconcile([.askDJ, .moments], token: first, registration: "recipient-a") == [.askDJ, .moments])
        #expect(try await reconcile([.askDJ, .moments], token: first, registration: "recipient-a") == [.askDJ, .moments])
        #expect(try await reconcile([.moments], token: nil, registration: nil) == [])
        #expect(recorded.map { $0.0 + "/" + $0.1 } == ["register/ask_dj", "register/dj_moments_v1", "withdraw/ask_dj"])
        #expect(journal.state.choices["ask_dj"]?.enabled == false)
        #expect(journal.state.choices["dj_moments_v1"]?.enabled == true)
    }

    @Test(arguments: OrdinaryAlertConsent.Channel.allCases)
    func oneLostChannelResponsePreservesOnlyTheOtherConfirmedChannel(failed: OrdinaryAlertConsent.Channel) async throws {
        let journal = Journal()
        let sibling: Alert.Channel = failed == .askDJ ? .moments : .askDJ
        var attempted: [String] = []
        var reported: [DJConnectPushChannel] = []
        let confirmed = try await Alert.reconcile(wanted: [.askDJ, .moments], nativeToken: first,
            registrationID: "recipient-a", scope: "partial-" + failed.rawValue, transport: "current-transport",
            pairingGeneration: pairing, environment: "production", storage: journal.storage,
            isCurrent: { true }, reportPartialFailure: { channel, error in
                reported.append(channel)
                #expect((error as? URLError)?.code == .networkConnectionLost)
            }) { path, bytes in
                #expect(path == Alert.path)
                let request = try fields(bytes)
                let channel = try #require(request["channel"]?.string)
                attempted.append(channel)
                if channel == failed.rawValue { throw URLError(.networkConnectionLost) }
                return try response(request, state: "registered", registration: "recipient-a",
                    additional: ["channel": .string(channel), "consent_generation": .string(askConsent)])
            }

        #expect(attempted == Alert.Channel.allCases.map(\.rawValue))
        #expect(confirmed == [sibling.pushChannel])
        #expect(reported == [failed.pushChannel])
        #expect(journal.state.pending[failed.rawValue]?.action == .register)
        #expect(journal.state.pending[sibling.rawValue] == nil)
        #expect(journal.state.choices[failed.rawValue] == nil)
    }

    @Test func recipientWithoutExactResolvedChoiceNeverConfirmsAChannel() {
        let journal = Journal()
        let currentID = "recipient-current"
        journal.state.recipient = .init(registrationID: currentID, generation: 2)
        #expect(journal.state.confirmedChannels(wanted: [.askDJ, .moments], registrationID: currentID) == [])
        journal.state.choices[Alert.Channel.askDJ.rawValue] = .init(
            enabled: true, registrationID: "previous-before-confirmed-rotation", consentGeneration: askConsent)
        #expect(journal.state.confirmedChannels(wanted: [.askDJ, .moments], registrationID: currentID) == [.askDJ])
        #expect(journal.state.confirmedChannels(wanted: [.askDJ], registrationID: "stale-recipient") == [])
        #expect(journal.state.confirmedChannels(wanted: [.moments], registrationID: currentID) == [])
        for lane in ["ask_dj", "recipient"] {
            journal.state.pending[lane] = .init(operationID: UUID().uuidString.lowercased(),
                action: lane == "recipient" ? .rotate : .withdraw, transportOperationID: "transport")
            #expect(journal.state.confirmedChannels(wanted: [.askDJ], registrationID: currentID) == [])
            journal.state.pending = [:]
        }
    }

    @Test func readbackUsesThePendingActionAndCurrentPairedTransportWithoutSendingTokenAgain() async throws {
        let journal = Journal()
        await #expect(throws: URLError.self) {
            _ = try await apply(.register(.askDJ, nativeToken: first, privateReplyReadback: true), journal: journal) { _ in
                throw URLError(.networkConnectionLost)
            }
        }
        let pending = try #require(journal.state.pending["ask_dj"])
        #expect(pending.transportOperationID == "current-transport")
        #expect(pending.action == .register)
        journal.state = try JSONDecoder().decode(Alert.State.self, from: JSONEncoder().encode(journal.state))
        await #expect(throws: DJConnectError.self) {
            _ = try await recover(.channel(.askDJ), transport: "successor-transport", journal: journal) { bytes in
                let request = try fields(bytes)
                #expect(request["transport_operation_id"] == .string("successor-transport"))
                #expect(request["operation_id"] == .string(pending.operationID))
                throw DJConnectError.invalidResponse
            }
        }
        #expect(journal.state.pending["ask_dj"] == pending)
        let recovered = try await recover(.channel(.askDJ), journal: journal) { bytes in
            let request = try fields(bytes)
            #expect(request == ["version": .integer(1), "apns_environment": .string("production"),
                "transport_operation_id": .string("current-transport"), "operation_id": .string(pending.operationID)])
            return try response(request, state: "registered", registration: "recipient-a",
                additional: ["channel": .string("ask_dj"), "consent_generation": .string(askConsent)])
        }
        #expect(recovered == .choice(.askDJ, .init(enabled: true, registrationID: "recipient-a", consentGeneration: askConsent)))
        #expect(journal.state.pending.isEmpty)
        let idle = try await recover(.channel(.askDJ), journal: journal) { _ in
            Issue.record("Status was requested without a pending operation")
            return Data()
        }
        #expect(idle == nil)
    }
}
