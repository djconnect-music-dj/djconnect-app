import Foundation
import Security

/// A redacted readback of independently confirmed native-alert channel consent.
public struct DJConnectOrdinaryAlertConfirmation: Sendable, Equatable {
    public let channels: Set<DJConnectPushChannel>
    public let expiresAtMilliseconds: Int64
}

extension OrdinaryAlertConsent.Channel {
    var pushChannel: DJConnectPushChannel { self == .askDJ ? .askDJ : .moments }
}

/// One confirmed choice or token rotation for the paired native app alerts.
enum OrdinaryAlertConsent {
    static let path = "/api/djconnect/v1/push/native/installation/alerts/consent"

    static let epochHeader = "X-DJConnect-Alert-Transport-Epoch"
    static let contractHeader = "X-DJConnect-Alert-Consent-Contract"

    static func discovery(_ data: Data) throws -> String? {
        guard var fields = try DirectRichWireJSON.parse(data, maximumBytes: 4096).object,
              fields.removeValue(forKey: "not_dispatched_readback") == .bool(true) else {
            throw DJConnectError.invalidResponse
        }
        let version = fields.removeValue(forKey: "version")
        // Old Core returns the original, exact v1 response on an ordinary pair.
        if fields.isEmpty, version == .integer(1) || version == .integer(2) { return nil }
        guard version == .integer(2), fields.count == 1, let epoch = fields["alert_transport_epoch"]?.string,
              DJConnectClient.isWidgetConsentEpoch(epoch) else { throw DJConnectError.invalidResponse }
        return epoch
    }

    static func bind(_ request: inout URLRequest, epoch: String?) throws {
        guard let route = request.url?.path,
              request.value(forHTTPHeaderField: "X-DJConnect-Activity-Transport-Epoch") == nil,
              request.value(forHTTPHeaderField: epochHeader) == nil,
              request.value(forHTTPHeaderField: contractHeader) == nil
        else { throw DJConnectError.invalidResponse }
        if request.httpMethod == "GET", route == path, epoch == nil, request.httpBody == nil {
            request.setValue("2", forHTTPHeaderField: contractHeader)
            return
        }
        guard request.httpMethod == "POST", route == path || route == path + "/status" else {
            throw DJConnectError.invalidResponse
        }
        if let epoch {
            guard DJConnectClient.isWidgetConsentEpoch(epoch) else { throw DJConnectError.invalidResponse }
            request.setValue(epoch, forHTTPHeaderField: epochHeader)
        }
    }

    enum Channel: String, CaseIterable, Sendable {
        case askDJ = "ask_dj"
        case moments = "dj_moments_v1"
    }

    enum Action: String, Codable {
        case register, withdraw, rotate
    }

    enum Lane: Sendable {
        case channel(Channel)
        case recipient

        var key: String {
            switch self {
            case .channel(let channel): return channel.rawValue
            case .recipient: return "recipient"
            }
        }
    }

    enum Request: Sendable {
        case submit(Change)
        case status(Lane)

        var lane: Lane {
            switch self {
            case .submit(let change): return change.lane
            case .status(let lane): return lane
            }
        }
    }

    enum Change: Sendable {
        case register(Channel, nativeToken: Data, privateReplyReadback: Bool)
        case withdraw(Channel)
        case rotate(nativeToken: Data)

        var lane: Lane {
            switch self {
            case .register(let channel, _, _), .withdraw(let channel): return .channel(channel)
            case .rotate: return .recipient
            }
        }

        var action: Action {
            switch self {
            case .register: return .register
            case .withdraw: return .withdraw
            case .rotate: return .rotate
            }
        }
    }

    enum Outcome: Equatable, Sendable {
        case choice(Channel, ChoiceReceipt)
        case rotated(Recipient)
    }

    enum Failure: Error, Equatable {
        case outcomeUnresolved
        case notDispatched(String)
    }

    struct ChoiceReceipt: Codable, Equatable, Sendable {
        let enabled: Bool
        let registrationID: String
        let consentGeneration: String

        var isValid: Bool {
            validID(registrationID) && DirectRichRequest.matches(consentGeneration, "[a-f0-9]{32}")
        }

        var reference: DirectRichWireJSON {
            .object(["registration_id": .string(registrationID), "consent_generation": .string(consentGeneration)])
        }
    }

    struct Recipient: Codable, Equatable, Sendable {
        let registrationID: String
        // The channel receipt has no generation. Retain the first generation
        // only when the relay actually returns one in a rotation receipt.
        let generation: Int64?
    }

    struct Pending: Codable, Equatable {
        let operationID: String
        let action: Action
        let transportOperationID: String
        var expectedRegistrationID: String? = nil
    }

    struct State: Codable, Equatable {
        var version = 1
        var choices: [String: ChoiceReceipt] = [:]
        var recipient: Recipient?
        var pending: [String: Pending] = [:]

        var isValid: Bool {
            version == 1 && choices.allSatisfy { Channel(rawValue: $0.key) != nil && $0.value.isValid }
                && (choices.isEmpty || recipient != nil)
                && (recipient.map { validID($0.registrationID) && ($0.generation ?? 2) >= 2 } ?? true)
                && pending.allSatisfy {
                    let validLane = $0.value.action == .rotate ? $0.key == "recipient" : Channel(rawValue: $0.key) != nil
                    return validLane && DirectRichRequest.isUUID($0.value.operationID) && validID($0.value.transportOperationID)
                        && ($0.value.expectedRegistrationID.map(validID) ?? true)
                }
        }
        /// A rotation preserves the original choice receipt as its revocation
        /// reference, but only the acknowledged current recipient may use it.
        func confirmedChannels(wanted: Set<Channel>, registrationID: String?) -> Set<DJConnectPushChannel> {
            guard isValid, let registrationID, recipient?.registrationID == registrationID,
                  pending[Lane.recipient.key] == nil else { return [] }
            return Set(wanted.compactMap { channel in
                guard choices[channel.rawValue]?.enabled == true, pending[channel.rawValue] == nil else { return nil }
                return channel.pushChannel
            })
        }
    }

    /// Only the opaque receipts and an unreconciled operation ID are stored.
    /// A lost paired HTTP response never turns into a second mutation.
    struct Storage {
        let load: () throws -> State
        let save: (State) throws -> Void

        static func keychain(scope: String) -> Self {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "dev.djconnect.ordinary-alert-consent-v1",
                kSecAttrAccount as String: scope,
                kSecAttrSynchronizable as String: false,
                kSecUseDataProtectionKeychain as String: true,
            ]
            return .init(load: {
                var request = query
                request[kSecReturnData as String] = true
                request[kSecMatchLimit as String] = kSecMatchLimitOne
                var item: CFTypeRef?
                let status = SecItemCopyMatching(request as CFDictionary, &item)
                if status == errSecItemNotFound { return .init() }
                guard status == errSecSuccess, let bytes = item as? Data, bytes.count <= 4096,
                      let state = try? JSONDecoder().decode(State.self, from: bytes), state.isValid
                else { throw DJConnectError.invalidResponse }
                return state
            }, save: { state in
                let update = [kSecValueData as String: try JSONEncoder().encode(state)]
                let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
                if status == errSecSuccess { return }
                guard status == errSecItemNotFound else { throw DJConnectError.invalidResponse }
                var attributes = query
                attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                attributes[kSecValueData as String] = update[kSecValueData as String]
                guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
                    throw DJConnectError.invalidResponse
                }
            })
        }
    }

    @MainActor private static var inFlight: Set<String> = []

    @discardableResult
    @MainActor static func reconcile(wanted: Set<Channel>, nativeToken: Data?, registrationID: String?,
                                    scope: String, transport: String, pairingGeneration: String,
                                    environment: String, storage: Storage,
                                    isCurrent: @escaping @MainActor @Sendable () -> Bool,
                                    reportPartialFailure: (DJConnectPushChannel, any Error) -> Void = { _, _ in },
                                    exchange: (String, Data) async throws -> Data) async throws -> Set<DJConnectPushChannel> {
        func execute(_ request: Request, expectedRegistrationID: String? = nil) async throws {
            _ = try await perform(request, scope: scope, transport: transport, pairingGeneration: pairingGeneration,
                environment: environment, storage: storage, isCurrent: isCurrent,
                expectedRegistrationID: expectedRegistrationID, exchange: exchange)
        }

        // OFF uses its receipt even if the device token or visible recipient is gone.
        var channelFailures: [(Channel, any Error)] = []
        for channel in Channel.allCases {
            do {
                try await execute(.status(.channel(channel)))
                if !wanted.contains(channel), try storage.load().choices[channel.rawValue]?.enabled == true {
                    try await execute(.submit(.withdraw(channel)))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                channelFailures.append((channel, error))
            }
        }

        try await execute(.status(.recipient))
        if !wanted.isEmpty, let nativeToken, let registrationID, validID(registrationID) {
            if let prior = try storage.load().recipient, prior.registrationID != registrationID {
                try await execute(.submit(.rotate(nativeToken: nativeToken)), expectedRegistrationID: registrationID)
            }
            for channel in Channel.allCases where wanted.contains(channel) {
                let state = try storage.load()
                guard state.choices[channel.rawValue]?.enabled != true, state.pending[channel.rawValue] == nil else { continue }
                do {
                    try await execute(.submit(.register(channel, nativeToken: nativeToken, privateReplyReadback: channel == .askDJ)),
                                      expectedRegistrationID: registrationID)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    channelFailures.append((channel, error))
                }
            }
        }
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        let confirmed = try storage.load().confirmedChannels(wanted: wanted, registrationID: registrationID)
        if confirmed.isEmpty, let (_, failure) = channelFailures.first { throw failure }
        for (channel, failure) in channelFailures {
            reportPartialFailure(channel.pushChannel, failure)
        }
        return confirmed
    }

    @MainActor static func perform(_ request: Request, scope: String, transport: String, pairingGeneration: String,
                                   environment: String, storage: Storage,
                                   isCurrent: @escaping @MainActor @Sendable () -> Bool,
                                   expectedRegistrationID: String? = nil,
                                   exchange: (String, Data) async throws -> Data) async throws -> Outcome? {
        guard !Task.isCancelled, isCurrent(), inFlight.insert(scope).inserted else { throw CancellationError() }
        defer { inFlight.remove(scope) }
        var state = try storage.load()
        guard state.isValid, validID(transport), validID(pairingGeneration), ["sandbox", "production"].contains(environment)
        else { throw DJConnectError.invalidResponse }
        let lane = request.lane
        let pending: Pending
        let path: String
        let body: Data
        switch request {
        case .submit(let change):
            guard state.pending[lane.key] == nil else { throw Failure.outcomeUnresolved }
            pending = .init(operationID: UUID().uuidString.lowercased(), action: change.action,
                            transportOperationID: transport, expectedRegistrationID: expectedRegistrationID)
            path = Self.path
            body = try submission(change, state: state, operation: pending.operationID, transport: transport, environment: environment)
            state.pending[lane.key] = pending
            try storage.save(state)
        case .status:
            guard let prior = state.pending[lane.key] else { return nil }
            pending = prior
            path = Self.path + "/status"
            body = try DirectRichWireJSON.object(commonFields(pending.operationID, transport: transport, environment: environment))
                .canonicalData()
        }
        let response: Data
        do {
            response = try await exchange(path, body)
        } catch Failure.notDispatched(let operationID) where path == Self.path && operationID == pending.operationID {
            guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
            state.pending[lane.key] = nil
            try storage.save(state)
            throw Failure.notDispatched(operationID)
        }
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        let outcome = try accept(response, pending: pending, lane: lane, state: &state, pairingGeneration: pairingGeneration)
        state.pending[lane.key] = nil
        try storage.save(state)
        return outcome
    }

    private static func commonFields(_ operation: String, transport: String, environment: String) -> [String: DirectRichWireJSON] {
        ["version": .integer(1), "operation_id": .string(operation),
            "transport_operation_id": .string(transport), "apns_environment": .string(environment)]
    }

    private static func submission(_ change: Change, state: State, operation: String,
                                   transport: String, environment: String) throws -> Data {
        var fields = commonFields(operation, transport: transport, environment: environment)
        fields["action"] = .string(change.action.rawValue)
        switch change {
        case .register(let channel, let token, let privateReply):
            guard channel == .askDJ || !privateReply else { throw DJConnectError.invalidResponse }
            guard state.pending["recipient"] == nil else { throw Failure.outcomeUnresolved }
            fields["enabled"] = .bool(true)
            fields["channel"] = .string(channel.rawValue)
            fields["previous"] = state.choices[channel.rawValue]?.reference ?? .null
            fields["apns_token"] = .string(try tokenHex(token))
            fields["private_reply_readback"] = .bool(privateReply)
        case .withdraw(let channel):
            guard let prior = state.choices[channel.rawValue], prior.enabled else { throw DJConnectError.invalidResponse }
            fields["enabled"] = .bool(false)
            fields["channel"] = .string(channel.rawValue)
            fields["previous"] = prior.reference
        case .rotate(let token):
            guard let prior = state.recipient else { throw DJConnectError.invalidResponse }
            fields["previous_registration_id"] = .string(prior.registrationID)
            fields["apns_token"] = .string(try tokenHex(token))
        }
        return try DirectRichWireJSON.object(fields).canonicalData()
    }

    private static func accept(_ data: Data, pending: Pending, lane: Lane, state: inout State,
                               pairingGeneration: String) throws -> Outcome {
        let common: Set<String> = ["version", "state", "operation_id", "pairing_generation", "registration_id"]
        guard let fields = try DirectRichWireJSON.parse(data, maximumBytes: 4096).object,
              fields["version"] == .integer(1), fields["operation_id"] == .string(pending.operationID),
              fields["pairing_generation"] == .string(pairingGeneration),
              let registrationID = fields["registration_id"]?.string, validID(registrationID),
              pending.expectedRegistrationID.map({ $0 == registrationID }) ?? true
        else { throw DJConnectError.invalidResponse }
        let action = pending.action
        if action == .rotate {
            guard Set(fields.keys) == common.union(["recipient_generation"]), fields["state"] == .string("rotated"),
                  let previous = state.recipient, registrationID != previous.registrationID,
                  let generation = fields["recipient_generation"]?.integer, (2...9_007_199_254_740_991).contains(generation),
                  previous.generation.map({ generation - 1 == $0 }) ?? true
            else { throw DJConnectError.invalidResponse }
            let recipient = Recipient(registrationID: registrationID, generation: generation)
            state.recipient = recipient
            return .rotated(recipient)
        }
        let enabled = action == .register
        guard case .channel(let channel) = lane, Set(fields.keys) == common.union(["channel", "consent_generation"]),
              fields["state"] == .string(enabled ? "registered" : "withdrawn"), fields["channel"] == .string(channel.rawValue),
              let generation = fields["consent_generation"]?.string
        else { throw DJConnectError.invalidResponse }
        let receipt = ChoiceReceipt(enabled: enabled, registrationID: registrationID, consentGeneration: generation)
        guard receipt.isValid else { throw DJConnectError.invalidResponse }
        if enabled {
            guard state.recipient?.registrationID == registrationID || state.recipient == nil else {
                throw DJConnectError.invalidResponse
            }
            if state.recipient == nil { state.recipient = .init(registrationID: registrationID, generation: nil) }
        } else {
            guard state.choices[channel.rawValue]?.reference == receipt.reference else { throw DJConnectError.invalidResponse }
        }
        state.choices[channel.rawValue] = receipt
        return .choice(channel, receipt)
    }

    private static func validID(_ value: String) -> Bool { DirectRichRequest.matches(value, "[A-Za-z0-9_-]{1,128}") }

    private static func tokenHex(_ data: Data) throws -> String {
        guard (16...2048).contains(data.count) else { throw DJConnectError.invalidResponse }
        return data.map { String(format: "%02x", $0) }.joined()
    }
}
