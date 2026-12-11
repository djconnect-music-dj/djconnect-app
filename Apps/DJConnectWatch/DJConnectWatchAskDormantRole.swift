// Unmounted source candidate. No route, entitlement change or actual Apple callsite.
import Foundation
#if os(watchOS) && !targetEnvironment(simulator) && canImport(DeviceCheck)
import DeviceCheck
import WatchKit
#endif

@MainActor
final class WatchAskFirstKeyCandidate {
    static let purpose = "watch_ask_dj_first_key"

    struct Scope: Equatable, Encodable {
        let purpose: String
        let pairingEpoch: String
        let ownerReceiptDigest: String
        let askConsentRevision: UInt64
        let nativeRegistrationDigest: String
        let protectedReleaseDigest: String
    }

    struct Grant: Equatable {
        let scope: Scope
        let challengeNonce: Data
        // Provided by the separately authenticated Ask issuer; not a caller hash.
        let protectedClientDataHash: Data
        let operation: String
        let expiresAt: UInt64
    }

    struct Issued {
        let scope: Scope
        let operation: String
        let keyID: String
        let attestation: Data

        /// Closed protected-handoff wire: raw Apple key ID unchanged and
        /// standard base64 attestation. Not an authenticated request itself.
        func encodedHandoff() throws -> Data {
            struct Wire: Encodable {
                let scope: Scope
                let operation: String
                let keyID: String
                let attestation_b64: String
            }
            return try JSONEncoder().encode(Wire(scope:scope,operation:operation,keyID:keyID,
                                                 attestation_b64:attestation.base64EncodedString()))
        }
    }

    struct Lifecycle {
        let nowMonotonicMs: () -> UInt64
        let isForegroundNativeHost: () -> Bool
        let exactPairAndExplicitAskChoiceCurrent: (Scope) -> Bool
    }

    struct ProtectedIssuer {
        // Verifies exact release, enrolled native Watch custody, current owner/pair,
        // explicit independent Ask consent and fresh scoped challenge. Absent in product.
        let currentGrant: (Scope, Data) async -> Grant?
        let isStillCurrent: (Grant) -> Bool
    }

    struct Journal {
        // Atomic durable attempt for exact role + pair and registration, reserves
        // before any Apple key work. Unknown/duplicate never retries automatically.
        let reserveOnce: (Grant) async -> Bool
        // Atomic, still-bound retained outcome. No send/device enrollment here.
        let retainAttestation: (Grant, String, Data) async -> Bool
    }

    struct AppleService {
        let support: () -> Bool
        let generate: () async throws -> String
        let attest: (String, Data) async throws -> Data
    }

    enum Rejected: Error { case closed }
    private var running = false

    func run(scope: Scope, nonce: Data, lifecycle: Lifecycle, issuer: ProtectedIssuer? = nil,
             journal: Journal? = nil, service: AppleService? = nil) async throws -> Issued {
        guard !running, !Task.isCancelled, let issuer, let journal, let service,
              scope.purpose == Self.purpose, nonce.count == 32, !nonce.allSatisfy({ $0 == 0 }),
              scope.askConsentRevision > 0, scope.askConsentRevision <= 9_007_199_254_740_991,
              isIdentifier(scope.pairingEpoch),
              isDigest(scope.ownerReceiptDigest), isDigest(scope.nativeRegistrationDigest),
              isDigest(scope.protectedReleaseDigest), lifecycle.isForegroundNativeHost(),
              lifecycle.exactPairAndExplicitAskChoiceCurrent(scope) else { throw Rejected.closed }
        running = true
        defer { running = false }
        let started = lifecycle.nowMonotonicMs()

        guard let grant = await issuer.currentGrant(scope, nonce), grant.scope == scope,
              grant.challengeNonce == nonce, grant.protectedClientDataHash.count == 32,
              !grant.protectedClientDataHash.allSatisfy({ $0 == 0 }),
              isIdentifier(grant.operation, rejectAllZero:false),
              grant.expiresAt > started, grant.expiresAt - started <= 5_000
        else { throw Rejected.closed }
        var previous = started
        func current() -> Bool {
            let time = lifecycle.nowMonotonicMs()
            guard !Task.isCancelled, previous <= time, time < grant.expiresAt,
                  lifecycle.isForegroundNativeHost(), lifecycle.exactPairAndExplicitAskChoiceCurrent(scope),
                  issuer.isStillCurrent(grant) else { return false }
            previous = time
            return true
        }
        guard current(), service.support(), current(), await journal.reserveOnce(grant), current(),
              service.support(), current() else { throw Rejected.closed }

        let key = try await service.generate()
        guard current(), key.utf8.count == 44, let decodedKeyID=Data(base64Encoded:key),
              decodedKeyID.count == 32, decodedKeyID.base64EncodedString() == key else { throw Rejected.closed }
        let attestation = try await service.attest(key, grant.protectedClientDataHash)
        guard current(), (1...9_216).contains(attestation.count),
              await journal.retainAttestation(grant, key, attestation), current() else { throw Rejected.closed }
        return Issued(scope: scope, operation: grant.operation, keyID: key, attestation: attestation)
    }

    private func isIdentifier(_ s: String, rejectAllZero: Bool = true) -> Bool {
        (1...160).contains(s.utf8.count) && s.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        } && (!rejectAllZero || !s.utf8.allSatisfy { $0 == 48 })
    }

    private func isDigest(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && !s.utf8.allSatisfy { $0 == 48 }
    }

    #if os(watchOS) && !targetEnvironment(simulator) && canImport(DeviceCheck)
    // Local platform guards are necessary, not a protected release/owner proof.
    // These are never constructed/called in the model tests or an app callsite.
    static var physicalWatchHostForeground: Bool {
        Bundle.main.bundleIdentifier == "dev.djconnect.ios.watch" &&
            Bundle.main.bundleURL.pathExtension == "app" &&
            Bundle.main.object(forInfoDictionaryKey:"NSExtension") == nil &&
            WKApplication.shared().applicationState == .active
    }

    static func dormantNativeAdapter() -> AppleService {
        AppleService(support: {
            physicalWatchHostForeground && DCAppAttestService.shared.isSupported
        }, generate: {
            guard physicalWatchHostForeground, DCAppAttestService.shared.isSupported
            else { throw Rejected.closed }
            return try await DCAppAttestService.shared.generateKey()
        }, attest: { key, hash in
            guard physicalWatchHostForeground, DCAppAttestService.shared.isSupported
            else { throw Rejected.closed }
            return try await DCAppAttestService.shared.attestKey(key, clientDataHash: hash)
        })
    }
    #endif
}

/// Typed provenance for a *local* Ask choice, never protected owner evidence.
enum WatchAskDJChoiceOrigin {
    case explicitAskDJ
    case combinedOrBookkeeping
}

@MainActor
struct WatchAskDJExplicitAction {
    struct Choice: Equatable {
        let scope: String
        let request: UUID
        let revision: UInt64
        let enabled: Bool
    }

    private var revision: UInt64 = 0
    private var pendingRevision: UInt64?
    private(set) var current: Choice?

    mutating func begin(origin: WatchAskDJChoiceOrigin) -> UInt64? {
        guard origin == .explicitAskDJ else { return nil }
        invalidate()
        guard revision < .max else { return nil }
        revision += 1
        pendingRevision = revision
        return revision
    }

    mutating func record(selection: UInt64?, scope: String, request: UUID, enabled: Bool) {
        guard let selection, selection == pendingRevision else { return }
        pendingRevision = nil
        current = .init(scope:scope,request:request,revision:selection,enabled:enabled)
    }

    mutating func invalidate() {
        current = nil
        pendingRevision = nil
    }
}
