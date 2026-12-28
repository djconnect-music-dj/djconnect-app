import Foundation
#if canImport(DeviceCheck)
import DeviceCheck
#endif

/// Operational SDK custody only. A journal phase or successful return is never
/// a Widget issuer, native clock permission, or restored surface admission.
@MainActor enum WidgetFirstKeyOperation {
    enum Phase: String, Codable, Sendable {
        case generationStarted, keyGenerated, attestationStarted, attestationRetryable
        case proofReady, registrationStarted, registered
    }
    struct Record: Codable, Sendable {
        let challenge: DJConnectClient.WidgetFirstKeyChallenge
        var phase: Phase
        var keyIdentifier: String?
        var proof: Data?
        var receipt: Data? = nil // Comparison DATA only, never restored admission.
        var projectPublicationOperationID: String? = nil // Prior Relay lookup only.
        var replacesUnsubmittedOperationID: String? = nil
    }
    enum Failure: Error { case closed, sdkOutcomeUnknown, invalidRecord }
    private static let replacementCooldownMilliseconds: Int64 = 15 * 60 * 1_000

    struct Ports {
        let load: @MainActor () throws -> Record?
        let save: @MainActor (Record) throws -> Void
        let challenge: @MainActor () async throws -> DJConnectClient.WidgetFirstKeyChallenge
        let ownerCurrent: @MainActor () -> Bool
        let current: @MainActor (DJConnectClient.WidgetFirstKeyChallenge) -> Bool
        var canReplaceExpiredUnsubmittedAttempt: @MainActor (DJConnectClient.WidgetFirstKeyChallenge, Int64) -> Bool = { _, _ in false }
        var canReplaceExpiredSubmittedAttempt: @MainActor (Record, Int64) -> Bool = { _, _ in false }
        let generateKey: @MainActor () async throws -> String
        let attestKey: @MainActor (String, Data) async throws -> Data
        let register: @MainActor (DJConnectClient.WidgetFirstKeyChallenge, String, Data) async throws -> Data
        let status: @MainActor (DJConnectClient.WidgetFirstKeyChallenge) async throws -> Data
    }
    private static func check(_ record: Record, ports: Ports) throws {
        try Task.checkCancellation()
        guard ports.ownerCurrent(), ports.current(record.challenge) else { throw Failure.closed }
    }
    private static func validate(_ record: Record) throws {
        if record.phase == .generationStarted {
            guard record.keyIdentifier == nil, record.proof == nil else { throw Failure.invalidRecord }
            return
        }
        guard let key = record.keyIdentifier, let bytes = Data(base64Encoded: key), bytes.count == 32,
              bytes.base64EncodedString() == key else { throw Failure.invalidRecord }
        if [.proofReady, .registrationStarted].contains(record.phase) {
            guard let proof = record.proof, (1...16_384).contains(proof.count) else { throw Failure.invalidRecord }
        } else { guard record.proof == nil else { throw Failure.invalidRecord }; return }
    }
    private static func retainReceipt(_ data: Data, record: inout Record, ports: Ports) throws {
        guard (1...4096).contains(data.count) else { throw Failure.invalidRecord }
        record.phase = .registered; record.proof = nil; record.receipt = data
        // A late actual ACK is retained as comparison DATA even if its UI owner
        // was withdrawn during await. It cannot restore the old role/admission.
        try ports.save(record)
    }
    private static func submitPreparedProof(_ record: inout Record, ports: Ports) async throws {
        try check(record, ports: ports)
        guard record.phase == .proofReady, record.receipt == nil, let key = record.keyIdentifier,
              let proof = record.proof else { throw Failure.invalidRecord }
        record.phase = .registrationStarted
        try ports.save(record)
        let data = try await ports.register(record.challenge, key, proof)
        try retainReceipt(data, record: &record, ports: ports)
        try check(record, ports: ports)
    }

    private static func attestPreparedKey(_ record: inout Record, ports: Ports) async throws {
        try check(record, ports: ports)
        guard let key = record.keyIdentifier else { throw Failure.invalidRecord }
        record.phase = .attestationStarted
        try ports.save(record)
        let proof: Data
        do {
            proof = try await ports.attestKey(key, record.challenge.clientDataHash)
        } catch {
            #if canImport(DeviceCheck)
            let failure = error as NSError
            if failure.domain == DCErrorDomain, failure.code == DCError.serverUnavailable.rawValue,
               !Task.isCancelled, ports.ownerCurrent(), ports.current(record.challenge) {
                // Apple explicitly permits using these same inputs after a
                // server outage. An uncertain callback or rejected key stays fenced.
                record.phase = .attestationRetryable
                try ports.save(record)
            }
            #endif
            throw error
        }
        guard (1...16_384).contains(proof.count) else { throw Failure.invalidRecord }
        record.proof = proof; record.phase = .proofReady
        try ports.save(record)
        try await submitPreparedProof(&record, ports: ports)
    }

    static func run(_ ports: Ports) async throws {
        try Task.checkCancellation()
        guard ports.ownerCurrent() else { throw Failure.closed }
        var abandonedChallenge: DJConnectClient.WidgetFirstKeyChallenge?
        var abandonedOperation: String?
        var priorAbandonedOperation: String?
        if var previous = try ports.load() {
            try validate(previous)
            let cooldown = previous.replacesUnsubmittedOperationID == nil ? 0 : replacementCooldownMilliseconds
            let (retryAfter, overflow) = previous.challenge.expiresAtMS.addingReportingOverflow(cooldown)
            let expiredUnsubmitted = [.generationStarted, .keyGenerated, .attestationStarted,
                                      .attestationRetryable, .proofReady].contains(previous.phase)
                && previous.receipt == nil && !overflow
                && ports.canReplaceExpiredUnsubmittedAttempt(previous.challenge, retryAfter)
            let expiredSubmitted = [.registrationStarted, .registered].contains(previous.phase)
                && !overflow && ports.canReplaceExpiredSubmittedAttempt(previous, retryAfter)
            if expiredUnsubmitted || expiredSubmitted {
                // A fresh server challenge is required before replacing the
                // journal. The submitted proof is never replayed.
                abandonedChallenge = previous.challenge
                abandonedOperation = previous.challenge.operationID
                priorAbandonedOperation = previous.replacesUnsubmittedOperationID
            } else {
                if previous.phase == .proofReady {
                    try await submitPreparedProof(&previous, ports: ports)
                    return
                }
                if previous.phase == .attestationRetryable {
                    try await attestPreparedKey(&previous, ports: ports)
                    return
                }
                try check(previous, ports: ports)
                guard [.registrationStarted, .registered].contains(previous.phase) else {
                    throw Failure.sdkOutcomeUnknown
                }
                let data = try await ports.status(previous.challenge)
                try retainReceipt(data, record: &previous, ports: ports)
                try check(previous, ports: ports)
                return
            }
        }

        let challenge = try await ports.challenge()
        guard abandonedChallenge?.permitsSuccessor(challenge) != false,
              challenge.operationID != abandonedOperation, challenge.operationID != priorAbandonedOperation else {
            throw Failure.invalidRecord
        }
        var record = Record(challenge: challenge, phase: .generationStarted,
                            replacesUnsubmittedOperationID: abandonedOperation)
        try check(record, ports: ports)
        try ports.save(record)
        let key = try await ports.generateKey()
        guard let bytes = Data(base64Encoded: key), bytes.count == 32,
              bytes.base64EncodedString() == key else { throw Failure.invalidRecord }
        record.keyIdentifier = key; record.phase = .keyGenerated
        try ports.save(record)
        try await attestPreparedKey(&record, ports: ports)
    }
}
