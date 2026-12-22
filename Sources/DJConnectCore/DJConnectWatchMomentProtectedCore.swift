import Foundation
#if os(watchOS) && !targetEnvironment(simulator) && canImport(DeviceCheck)
import UserNotifications
import WatchKit
#endif

/// A direct paired Watch→Core client seam. The paths belong to a future Core
/// composition and are deliberately not mounted by this offline change.
extension DJConnectWatchMomentEnrollment {
    enum CoreAction: String, Sendable {
        case challenge, register, status
        var route: String { "push/native/watch-moments/" + rawValue }
    }

    /// The caller's coordinates are comparison evidence. Core resolves and
    /// verifies the real pending pair, Profile, opt-in and release itself.
    static func challengeRequest(scope: Scope) throws -> Data {
        guard scope.valid else { throw Failure.invalid }
        return try canonical(["version":1,"scope":role,"consent_generation":scope.consentGeneration,
            "registration_id":scope.registrationID,"apns_token_sha256":scope.tokenSHA256,
            "apns_environment":scope.release.apns.rawValue,
            "protected_release_receipt_sha256":scope.protectedReleaseSHA256])
    }

    static func registerRequest(proof: Data, original: Original, scope: Scope) throws -> Data {
        guard scope.valid, original.consent_generation == scope.consentGeneration,
              original.device_id == scope.deviceID, original.registration_id == scope.registrationID,
              (1...12_576).contains(proof.count) else { throw Failure.invalid }
        try DJConnectSurfacePushJSON.validate(proof)
        guard let supplied = try JSONSerialization.jsonObject(with:proof) as? [String:Any],
              try canonical(supplied) == proof,
              Set(supplied.keys) == ["version","operation_id","key_id_b64","attestation_b64"],
              supplied["operation_id"] as? String == original.operation_id else { throw Failure.invalid }
        return try canonical(["version":1,"scope":role,"operation_id":original.operation_id,
                              "consent_generation":scope.consentGeneration,"apple_proof":supplied])
    }

    static func statusRequest(_ status: StatusRequest) throws -> Data {
        guard status.scope.valid else { throw Failure.invalid }
        return try canonical(["version":1,"scope":role,"operation_id":status.operationID,
            "consent_generation":status.scope.consentGeneration,"first_key_transcript_sha256":status.transcriptSHA256,
            "apple_key_sha256":status.appleKeySHA256])
    }

    struct ProtectedReceipt: Decodable, Equatable, Sendable {
        private let version: Int
        private let scope: String
        private let state: String
        private let operation_id: String
        private let consent_generation: String
        private let first_key_transcript_sha256: String
        private let apple_key_sha256: String
        private let expires_at_ms: Int64

        /// No category flag, HTTP success or generic registration can decode
        /// as the purpose's independently retained first-key ACK.
        static func parse(_ raw: Data) throws -> Retained {
            try DJConnectSurfacePushJSON.validate(raw)
            guard raw.count <= 1_024, let fields = try JSONSerialization.jsonObject(with:raw) as? [String:Any],
                  Set(fields.keys) == ["version","scope","state","operation_id","consent_generation",
                    "first_key_transcript_sha256","apple_key_sha256","expires_at_ms"] else { throw Failure.invalid }
            let v = try JSONDecoder().decode(Self.self,from:raw)
            guard v.version == 1, v.scope == role, v.state == "retained",
                  v.operation_id.range(of:#"\A[A-Za-z0-9_-]{1,128}\z"#,options:.regularExpression) != nil,
                  [v.consent_generation,v.first_key_transcript_sha256,v.apple_key_sha256].allSatisfy({
                      $0.range(of:#"\A[0-9a-f]{64}\z"#,options:.regularExpression) != nil
                  }), (1...9_007_199_254_740_991).contains(v.expires_at_ms) else { throw Failure.invalid }
            return .init(operationID:v.operation_id,consentGeneration:v.consent_generation,
                transcriptSHA256:v.first_key_transcript_sha256,appleKeySHA256:v.apple_key_sha256,expiresAtMS:v.expires_at_ms)
        }
    }

    /// The ordinary ACK is only transport evidence from this direct request.
    /// No cached Ask/mirrored ACK is an input. An independently signed scope
    /// must return the same registration ID before the first-key path starts.
    @MainActor static func withCurrentNativeRegistration<Result>(
        expectedEnvironment: DJConnectPushEnvironment, isCurrent: @MainActor () -> Bool,
        claimDispatch: @MainActor () -> Bool = { true },
        register: @MainActor () async throws -> DJConnectCommandResponse,
        scope: @MainActor (String) async throws -> (registrationID: String, evidence: Result)
    ) async throws -> Result {
        try Task.checkCancellation()
        // Consume the presenter attempt only at the first possible write.
        // A missing acknowledgement must never permit a second dispatch.
        guard isCurrent(), claimDispatch() else { throw Failure.closed }
        let receipt = try await register()
        try Task.checkCancellation()
        guard isCurrent(), receipt.hasExplicitSuccess, receipt.success, receipt.pushRegistered == true,
              receipt.pushEnvironment == expectedEnvironment,
              let id = receipt.pushRegistrationID,
              id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil
        else { throw Failure.closed }
        let result = try await scope(id)
        try Task.checkCancellation()
        guard isCurrent(), result.registrationID == id else { throw Failure.closed }
        return result.evidence
    }

    #if os(watchOS) && !targetEnvironment(simulator) && canImport(DeviceCheck)
    @MainActor private struct DirectCoreOwner: ProtectedCoreOwner {
        let client: DJConnectClient
        let isCurrent: @MainActor @Sendable () -> Bool
        let freshness: PreKeyScope.Fresh

        func original(for scope: Scope) async throws -> Data {
            let current: @MainActor @Sendable () -> Bool = {
                isCurrent() && freshness.isCurrent(at:.now())
            }
            guard current(), scope == freshness.binding else { throw Failure.expired }
            return try await client.watchMomentProofExchange(.challenge,scope:scope,body:challengeRequest(scope:scope),isCurrent:current)
        }

        func submit(proof: Data, original: Original, scope: Scope) async throws -> Retained {
            try ProtectedReceipt.parse(await client.watchMomentProofExchange(.register,scope:scope,
                body:registerRequest(proof:proof,original:original,scope:scope),isCurrent:isCurrent))
        }

        func retained(_ status: StatusRequest) async throws -> Retained {
            try ProtectedReceipt.parse(await client.watchMomentProofExchange(.status,scope:status.scope,
                body:statusRequest(status),isCurrent:isCurrent))
        }
    }

    @MainActor private static var preKeyExchangeInFlight = false

    /// Product-only Watch entry. The observed preference is comparison, not
    /// authority: independently read the current authenticated receipt again,
    /// then require the protected Core owner to compare that exact ON operation.
    /// No grant, key, proof or registration handle leaves this facade.
    @MainActor public static func presentProtectedFirstKey(on client: DJConnectClient,
        currentNativeToken: Data, currentConfirmedConsent: DJConnectWatchMomentPreference.Receipt,
        ordinaryAskDJEnabled: Bool, locale: String, replacesRevokedRegistrationID: String?,
        claimDispatch: @MainActor () -> Bool,
        isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws {
        guard isCurrent(), currentAvailability == .needsProtectedCoreOwner else { throw Failure.closed }
        let consent = try ConfirmedConsent(currentConfirmedConsent)
        _ = try await enrollViaPairedCore(on:client,currentNativeToken:currentNativeToken,
            observedReceipt:currentConfirmedConsent,consent:consent,ordinaryAskDJEnabled:ordinaryAskDJEnabled,
            locale:locale,replacesRevokedRegistrationID:replacesRevokedRegistrationID,claimDispatch:claimDispatch,isCurrent:isCurrent)
    }

    /// Internal protected-only composition point. The product loader must
    /// hold the current confirmed signed consent and its fresh raw WatchKit
    /// token for the whole call. No public caller, opt-in, or fallback.
    @MainActor private static func enrollViaPairedCore(on client: DJConnectClient, currentNativeToken: Data,
        observedReceipt: DJConnectWatchMomentPreference.Receipt, consent: ConfirmedConsent, ordinaryAskDJEnabled: Bool,
        locale: String, replacesRevokedRegistrationID: String?, claimDispatch: @MainActor () -> Bool,
        isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> Retained {
        guard !preKeyExchangeInFlight, currentAvailability == .needsProtectedCoreOwner,
              let release = liveRelease, let digest = nativeTokenDigest(currentNativeToken), isCurrent(),
              WKApplication.shared().applicationState == .active else { throw Failure.closed }
        let pairing = try client.watchMomentEnrollmentPairDigest()
        let current: @MainActor @Sendable () -> Bool = {
            isCurrent() && WKApplication.shared().applicationState == .active && liveRelease == release &&
                (try? client.watchMomentEnrollmentPairDigest()) == pairing
        }
        preKeyExchangeInFlight = true
        defer { preKeyExchangeInFlight = false }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard current(), settings.authorizationStatus == .authorized, settings.alertSetting == .enabled
        else { throw Failure.closed }
        let readback = try await client.readSignedWatchMomentPreference(isCurrent:current)
        guard current(), readback == observedReceipt, try ConfirmedConsent(readback) == consent
        else { throw Failure.closed }
        var random = SystemRandomNumberGenerator()
        let nonce = Data((0..<32).map { _ in UInt8.random(in:.min ... .max,using:&random) })
            .base64EncodedString().replacingOccurrences(of:"+",with:"-")
            .replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        let local = PreKeyScope.NativeBinding(deviceID:client.identity.deviceID,tokenSHA256:digest,
            release:release,localPairingSHA256:pairing)
        let registration = DJConnectPushRegistrationRequest(identity:client.identity,
            pushToken:currentNativeToken.map { String(format:"%02x",$0) }.joined(),
            pushEnvironment:release.apns, appBundleID:"dev.djconnect.ios.watch",
            locale:locale, notificationCategories:ordinaryAskDJEnabled ? ["ask_dj"] : [],
            privateReplyReadback:ordinaryAskDJEnabled ? true : nil,
            replacesRevokedRegistrationID:replacesRevokedRegistrationID)
        let freshness = try await withCurrentNativeRegistration(expectedEnvironment:release.apns,isCurrent:current,claimDispatch:claimDispatch) {
            try await client.registerPushNotifications(registration)
        } scope: { _ in
            let evidence = try await PreKeyScope.read(nonce:nonce,local:local,clock:{.now()},isCurrent:current) { value in
                try await client.watchMomentPreKeyScopeExchange(nonce:value,pairing:pairing,consent:consent,isCurrent:current)
            }
            return (evidence.binding.registrationID, evidence)
        }
        guard current(), freshness.isCurrent(at:.now()) else { throw Failure.expired }
        // Only initial challenge dispatch consumes the projection lease;
        // existing challenge clocks govern App Attest once it is obtained,
        // and any unknown register result stays in the status-only journal.
        return try await enroll(scope:freshness.binding,on:client,currentNativeToken:currentNativeToken,
            owner:DirectCoreOwner(client:client,isCurrent:current,freshness:freshness),isCurrent:current)
    }
    #endif
}
