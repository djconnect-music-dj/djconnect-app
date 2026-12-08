import CryptoKit
import Foundation
#if os(watchOS) && !targetEnvironment(simulator) && canImport(DeviceCheck)
import DeviceCheck
import UserNotifications
import WatchKit
#endif

/// Separate Watch notification role. No WidgetKit, Smart Stack, phone key,
/// ordinary APNs registration, preview, or legacy preference is an admission.
public enum DJConnectWatchMomentEnrollment {
    public static let role = "watch_moment_alert"
    public static let watchBundle = "dev.djconnect.ios.watch"
    static let audience = "djconnect-watch-moment-alert-first-key"
    static let privateProofPath = "/internal/push/watch/moments/first-key"
    static let signedCapability = "DJConnectProtectedWatchMomentsFirstKey"
    static let signedAttestEnvironment = "DJConnectProtectedWatchMomentsAppAttestEnvironment"
    static let maximumProofBytes = 9_216

    public enum Availability: Equatable, Sendable {
        case wrongTarget, unqualifiedDistribution, appAttestUnavailable, needsProtectedCoreOwner
    }

    /// This does not read Preferences, start App Attest or claim success.
    /// No normal distribution stamps the protected Watch capability today.
    @MainActor public static var currentAvailability: Availability {
        #if os(watchOS) && !targetEnvironment(simulator) && canImport(DeviceCheck)
        guard Bundle.main.bundleIdentifier == watchBundle,
              !DJConnectLocalization.isQualificationProcess else { return .wrongTarget }
        guard liveRelease != nil else { return .unqualifiedDistribution }
        return DCAppAttestService.shared.isSupported ? .needsProtectedCoreOwner : .appAttestUnavailable
        #else
        return .wrongTarget
        #endif
    }

    enum Failure: Error, Equatable { case closed, invalid, expired, pending }

    struct Release: Equatable, Sendable {
        let build: String
        let apns: DJConnectPushEnvironment
        let appAttest: String

        var valid: Bool {
            Self.buildNumber(build) && (
                (apns == .sandbox && appAttest == "development") ||
                (apns == .production && appAttest == "production")
            )
        }

        static func buildNumber(_ value: String) -> Bool { matches(value, #"\A[1-9][0-9]{0,19}\z"#) }
    }

    /// Comes from the protected Core owner for one current Watch lifecycle and
    /// signed Watch consent. Values are independently matched against the
    /// exact server original, not first learned from that original.
    struct Scope: Equatable, Sendable {
        let installation: String
        let receiver: String
        let incarnation: String
        let epoch: Int64
        let keyFingerprint: String
        let profileHash: String
        let deviceID: String
        let registrationID: String
        let tokenSHA256: String
        let release: Release
        let protectedReleaseSHA256: String
        let consentGeneration: String
        /// Local hash of the current native HA origin and original Watch pair,
        /// not part of the private API wire and never sent to Apple/APNs.
        let localPairingSHA256: String

        var valid: Bool {
            [installation,receiver,incarnation].allSatisfy(lifecycleID) &&
            (1...9_007_199_254_740_991).contains(epoch) &&
            [keyFingerprint,profileHash,tokenSHA256,protectedReleaseSHA256,consentGeneration,localPairingSHA256].allSatisfy(digest) &&
            matches(deviceID,#"\Adjconnect-watchos-[A-Za-z0-9]{12}\z"#) && identifier(registrationID) && release.valid
        }

        func journalCoordinate() throws -> String {
            guard valid else { throw Failure.invalid }
            return sha256(try canonical(["DJC-WATCH-MOMENTS-JOURNAL-V1",installation,receiver,incarnation,epoch,
                keyFingerprint,profileHash,deviceID,registrationID,tokenSHA256,release.build,release.apns.rawValue,
                release.appAttest,protectedReleaseSHA256,consentGeneration,localPairingSHA256]))
        }
    }

    struct ConfirmedConsent: Equatable, Sendable {
        let revision: Int64
        let operation: String

        init(revision: Int64, operation: String) throws {
            guard (1...9_007_199_254_740_991).contains(revision),
                  matches(operation, #"\A[A-Za-z0-9._~-]{1,160}\z"#) else { throw Failure.invalid }
            self.revision = revision
            self.operation = operation
        }

        init(_ receipt: DJConnectWatchMomentPreference.Receipt) throws {
            guard receipt.isOn, let operation = receipt.operationID else { throw Failure.closed }
            try self.init(revision:receipt.revision,operation:operation)
        }
    }

    /// Short-lived Core projection. This is not consent, an Apple key grant,
    /// permission to replay registration, or a displayed-alert receipt.
    struct PreKeyScope: Decodable {
        static let route = "push/native/watch-moments/scope"
        static let maximumResponseBytes = 4_096
        static let lifetimeMS: Int64 = 30_000
        private static let fields: Set<String> = ["version","scope","state","nonce","expires_at_ms","installation",
            "receiver","incarnation","epoch","key_fingerprint","ha_user_hash","device_id","registration_id",
            "apns_token_sha256","apns_environment","protected_release_receipt_sha256","watch_build",
            "app_attest_environment","consent_generation"]

        private let version: Int
        private let scope: String
        private let state: String
        private let nonce: String
        private let expires_at_ms: Int64
        private let installation: String
        private let receiver: String
        private let incarnation: String
        private let epoch: Int64
        private let key_fingerprint: String
        private let ha_user_hash: String
        private let device_id: String
        private let registration_id: String
        private let apns_token_sha256: String
        private let apns_environment: String
        private let protected_release_receipt_sha256: String
        private let watch_build: String
        private let app_attest_environment: String
        private let consent_generation: String

        struct Clock: Sendable {
            let wall: Int64
            let uptime: TimeInterval

            static func now() -> Self {
                .init(wall: Int64(Date().timeIntervalSince1970 * 1000), uptime: ProcessInfo.processInfo.systemUptime)
            }

            var valid: Bool { (1...9_007_199_254_740_991).contains(wall) && uptime.isFinite && uptime >= 0 }
        }

        /// All four comparison values come from the native host, not from
        /// the scope response, a preference receipt, or the companion phone.
        struct NativeBinding: Sendable {
            let deviceID: String
            let tokenSHA256: String
            let release: Release
            let localPairingSHA256: String
        }

        struct Fresh: Sendable {
            let binding: Scope
            fileprivate let observed: Clock
            fileprivate let expiresAt: Int64
            fileprivate let uptimeDeadline: TimeInterval

            func isCurrent(at now: Clock) -> Bool {
                now.valid && observed.wall <= now.wall && now.wall < expiresAt &&
                    observed.uptime <= now.uptime && now.uptime < uptimeDeadline
            }
        }

        static func request(nonce: String, consent: ConfirmedConsent) throws -> Data {
            guard webToken(nonce) else { throw Failure.invalid }
            return try canonical(["version":1,"scope":role,"nonce":nonce,
                "expected_consent_revision":consent.revision,"expected_consent_operation":consent.operation])
        }

        static func parse(_ raw: Data, nonce: String, local: NativeBinding, started: Clock, observed: Clock) throws -> Fresh {
            _ = try closed(raw, keys: fields, limit: maximumResponseBytes)
            let value = try JSONDecoder().decode(Self.self, from: raw)
            guard webToken(nonce), value.version == 1, value.scope == role, value.state == "pre_key_scope",
                  value.nonce == nonce, value.device_id == local.deviceID, value.apns_token_sha256 == local.tokenSHA256,
                  value.apns_environment == local.release.apns.rawValue, value.watch_build == local.release.build,
                  value.app_attest_environment == local.release.appAttest else { throw Failure.invalid }
            let binding = Scope(installation:value.installation,receiver:value.receiver,incarnation:value.incarnation,
                epoch:value.epoch,keyFingerprint:value.key_fingerprint,profileHash:value.ha_user_hash,deviceID:value.device_id,
                registrationID:value.registration_id,tokenSHA256:local.tokenSHA256,release:local.release,
                protectedReleaseSHA256:value.protected_release_receipt_sha256,consentGeneration:value.consent_generation,
                localPairingSHA256:local.localPairingSHA256)
            guard binding.valid else { throw Failure.invalid }
            guard started.valid, observed.valid, started.wall <= observed.wall, started.uptime <= observed.uptime,
                  value.expires_at_ms > observed.wall, value.expires_at_ms - observed.wall <= lifetimeMS
            else { throw Failure.expired }
            // Never extend a lease because the response arrived slowly or the
            // wall clock moved. Enforce both clocks at dispatch and handoff.
            let budget = min(lifetimeMS, value.expires_at_ms - started.wall)
            let fresh = Fresh(binding:binding,observed:observed,expiresAt:value.expires_at_ms,
                              uptimeDeadline:started.uptime + Double(budget) / 1000)
            guard fresh.isCurrent(at:observed) else { throw Failure.expired }
            return fresh
        }

        @MainActor static func read(nonce: String, local: NativeBinding, clock: @MainActor () -> Clock,
            isCurrent: @MainActor () -> Bool, transport: @MainActor (String) async throws -> Data) async throws -> Fresh {
            try Task.checkCancellation()
            guard isCurrent() else { throw Failure.closed }
            guard webToken(nonce) else { throw Failure.invalid }
            let started = clock()
            guard started.valid else { throw Failure.expired }
            let raw = try await transport(nonce)
            try Task.checkCancellation()
            guard isCurrent() else { throw Failure.closed }
            return try parse(raw,nonce:nonce,local:local,started:started,observed:clock())
        }
    }

    struct Original: Decodable, Equatable, Sendable {
        let version: Int
        let audience: String
        let operation_id: String
        let installation: String
        let receiver: String
        let incarnation: String
        let epoch: Int64
        let key_fingerprint: String
        let ha_user_hash: String
        let device_id: String
        let registration_id: String
        let apns_token_sha256: String
        let apns_environment: String
        let protected_release_receipt_sha256: String
        let challenge_nonce: String
        let expires_at_ms: Int64
        let consent_generation: String
        let watch_build: String
        let app_attest_environment: String

        private static let fields: Set<String> = ["version","audience","operation_id","installation","receiver",
            "incarnation","epoch","key_fingerprint","ha_user_hash","device_id","registration_id","apns_token_sha256",
            "apns_environment","protected_release_receipt_sha256","challenge_nonce","expires_at_ms","consent_generation",
            "watch_build","app_attest_environment"]

        struct Validated {
            let original: Original
            let clientDataHash: Data
            let transcriptSHA256: String
            let wallStart: Int64
            let uptimeStart: TimeInterval
            let uptimeDeadline: TimeInterval

            func current(wall: Int64, uptime: TimeInterval) -> Bool {
                wall >= wallStart && wall < original.expires_at_ms && uptime.isFinite &&
                uptime >= uptimeStart && uptime < uptimeDeadline
            }
        }

        static func parse(_ raw: Data, expected scope: Scope, wall: Int64,
                          requestUptime: TimeInterval, uptime: TimeInterval) throws -> Validated {
            let object = try closed(raw, keys: fields, limit: 4_096)
            let value = try JSONDecoder().decode(Self.self, from: raw)
            guard scope.valid, value.version == 1, value.audience == DJConnectWatchMomentEnrollment.audience,
                  identifier(value.operation_id), webToken(value.challenge_nonce),
                  value.installation == scope.installation, value.receiver == scope.receiver,
                  value.incarnation == scope.incarnation, value.epoch == scope.epoch,
                  value.key_fingerprint == scope.keyFingerprint, value.ha_user_hash == scope.profileHash,
                  value.device_id == scope.deviceID, value.registration_id == scope.registrationID,
                  value.apns_token_sha256 == scope.tokenSHA256, value.apns_environment == scope.release.apns.rawValue,
                  value.protected_release_receipt_sha256 == scope.protectedReleaseSHA256,
                  value.consent_generation == scope.consentGeneration, value.watch_build == scope.release.build,
                  value.app_attest_environment == scope.release.appAttest else { throw Failure.invalid }
            guard wall > 0, value.expires_at_ms > wall, value.expires_at_ms <= 9_007_199_254_740_991,
                  value.expires_at_ms - wall <= 120_000,
                  requestUptime.isFinite, requestUptime >= 0, uptime.isFinite, uptime >= requestUptime else { throw Failure.expired }
            // Conservative: deduct transit by starting the monotonic window at
            // the request, not when the untrusted response finished arriving.
            let deadline = requestUptime + Double(value.expires_at_ms - wall) / 1000
            guard uptime < deadline else { throw Failure.expired }
            let bytes = try canonical(["DJC-WATCH-MOMENTS-FIRST-KEY-V1","POST",privateProofPath,object])
            let hash = Data(SHA256.hash(data:bytes))
            return .init(original:value,clientDataHash:hash,transcriptSHA256: lowerHex(hash),
                         wallStart:wall,uptimeStart:uptime,uptimeDeadline:deadline)
        }
    }

    /// Local equality check for trusted Core readback; not the API's private
    /// authority handle, signed consent, APNs delivery or placement proof.
    struct Retained: Equatable, Codable, Sendable {
        let operationID: String
        let consentGeneration: String
        let transcriptSHA256: String
        let appleKeySHA256: String
        let expiresAtMS: Int64
        var role: String { DJConnectWatchMomentEnrollment.role }

        func matches(_ pending: Record, _ scope: Scope, wall: Int64) -> Bool {
            guard let started = pending.submittedAtMS, (1...9_007_199_254_740_991).contains(started), started <= wall,
                  wall < expiresAtMS, expiresAtMS <= 9_007_199_254_740_991, expiresAtMS - started <= 86_400_000
            else { return false }
            return operationID == pending.operationID && consentGeneration == scope.consentGeneration &&
                transcriptSHA256 == pending.transcriptSHA256 && appleKeySHA256 == pending.appleKeySHA256 &&
                digest(transcriptSHA256) && digest(appleKeySHA256)
        }
    }

    struct StatusRequest: Equatable, Sendable {
        let scope: Scope
        let operationID: String
        let transcriptSHA256: String
        let appleKeySHA256: String
    }

    /// An actual positive route/port must be composed by Core from a current
    /// authenticated Watch pair and audited private API owner. No stock
    /// endpoint, URL, phone Widget helpers, proof from disk or fallback.
    @MainActor protocol ProtectedCoreOwner {
        func original(for scope: Scope) async throws -> Data
        func submit(proof: Data, original: Original, scope: Scope) async throws -> Retained
        func retained(_ status: StatusRequest) async throws -> Retained
    }

    struct Record: Codable, Equatable, Sendable {
        enum Phase: String, Codable { case claiming, generating, attesting, submitting, checkingStatus, retained }
        let coordinate: String
        var phase: Phase
        var operationID: String?
        var transcriptSHA256: String?
        var appleKeySHA256: String?
        var submittedAtMS: Int64?
        var receipt: Retained?
    }

    @MainActor struct Ports {
        let load: () throws -> Record?
        let save: (Record) throws -> Void
        let current: () -> Bool
        let canUseApple: () async -> Bool
        let wall: () -> Int64
        let uptime: () -> TimeInterval
        let owner: any ProtectedCoreOwner
        let generate: () async throws -> String
        let attest: (String, Data) async throws -> Data
    }

    /// A reserved original is used at most once. Raw native token, App Attest
    /// key ID and attestation never enter the journal. If the one proof
    /// submission may have committed, a later pass queries only exact status.
    @MainActor static func run(scope: Scope, ports: Ports) async throws -> Retained {
        let coordinate = try scope.journalCoordinate()
        func ensureCurrent() throws {
            try Task.checkCancellation()
            guard ports.current() else { throw Failure.closed }
        }
        try ensureCurrent()
        // A retained comparison record is not meaningful when foreground
        // physical Watch alert permission was withdrawn.
        guard await ports.canUseApple() else { throw Failure.closed }
        try ensureCurrent()
        if var saved = try ports.load() {
            guard saved.coordinate == coordinate else { throw Failure.closed }
            if saved.phase == .retained, let receipt = saved.receipt,
               receipt.matches(saved,scope,wall:ports.wall()) { return receipt }
            guard saved.phase == .submitting,
                  let operation = saved.operationID, identifier(operation),
                  let transcript = saved.transcriptSHA256, digest(transcript),
                  let key = saved.appleKeySHA256, digest(key),
                  let at = saved.submittedAtMS, (1...9_007_199_254_740_991).contains(at),
                  at <= ports.wall(), ports.wall() < at + 86_400_000
            else { throw Failure.pending }
            saved.phase = .checkingStatus
            try ports.save(saved)
            try ensureCurrent()
            let receipt = try await ports.owner.retained(.init(scope:scope,operationID:operation,
                transcriptSHA256:transcript,appleKeySHA256:key))
            try ensureCurrent()
            guard receipt.matches(saved,scope,wall:ports.wall()) else { throw Failure.invalid }
            saved.phase = .retained; saved.receipt = receipt
            try ports.save(saved)
            return receipt
        }
        var saved = Record(coordinate:coordinate,phase:.claiming)
        try ports.save(saved)
        let started = ports.uptime()
        let raw = try await ports.owner.original(for:scope)
        try ensureCurrent()
        let prepared = try Original.parse(raw,expected:scope,wall:ports.wall(),requestUptime:started,uptime:ports.uptime())
        func beforeNative() async throws {
            try ensureCurrent()
            guard await ports.canUseApple() else { throw Failure.closed }
            try ensureCurrent()
            guard prepared.current(wall:ports.wall(),uptime:ports.uptime()) else { throw Failure.expired }
        }
        saved.operationID = prepared.original.operation_id
        saved.transcriptSHA256 = prepared.transcriptSHA256
        saved.phase = .generating
        try ports.save(saved)
        try await beforeNative()
        let key = try await ports.generate()
        try ensureCurrent()
        guard let decoded = Data(base64Encoded:key), decoded.count == 32, decoded.base64EncodedString() == key
        else { throw Failure.invalid }
        saved.appleKeySHA256 = sha256(Data(key.utf8))
        saved.phase = .attesting
        try ports.save(saved)
        try await beforeNative()
        let proof = try await ports.attest(key, prepared.clientDataHash)
        try ensureCurrent()
        guard (1...maximumProofBytes).contains(proof.count),
              prepared.current(wall:ports.wall(),uptime:ports.uptime()) else { throw Failure.expired }
        let body = try canonical(["version":1,"operation_id":prepared.original.operation_id,
            "key_id_b64":key,"attestation_b64":proof.base64EncodedString()])
        saved.phase = .submitting; saved.submittedAtMS = ports.wall()
        try ports.save(saved)
        try await beforeNative()
        let receipt = try await ports.owner.submit(proof:body,original:prepared.original,scope:scope)
        try ensureCurrent()
        guard receipt.matches(saved,scope,wall:ports.wall()) else { throw Failure.invalid }
        saved.phase = .retained; saved.receipt = receipt
        try ports.save(saved)
        return receipt
    }

    /// APNs registry hashes canonical lower-hex UTF-8 token text. The sole
    /// input of this helper is WatchKit's native Data callback, never a
    /// legacy stored token, a Widget token or a phone-provided registration.
    static func nativeTokenDigest(_ data: Data) -> String? {
        guard (1...256).contains(data.count) else { return nil }
        return sha256(Data(lowerHex(data).utf8))
    }

    #if os(watchOS) && !targetEnvironment(simulator) && canImport(DeviceCheck)
    @MainActor private static var inFlight = false

    @MainActor static var liveRelease: Release? {
        let bundle = Bundle.main
        guard bundle.bundleIdentifier == watchBundle, !DJConnectLocalization.isQualificationProcess,
              bundle.object(forInfoDictionaryKey:signedCapability) as? String == "watch_moment_app_attest_v1",
              let environment = DJConnectPushEnvironment(signedAppleEnvironment:DJConnectPushEnvironment.internalSigningEnvironment),
              let build = bundle.object(forInfoDictionaryKey:"CFBundleVersion") as? String,
              let attest = bundle.object(forInfoDictionaryKey:signedAttestEnvironment) as? String else { return nil }
        let release = Release(build:build,apns:environment,appAttest:attest)
        return release.valid ? release : nil
    }

    /// Exact native driver: invoke only from a future mounted Watch/Core
    /// adapter after explicit choice and a fresh watchOS callback. No
    /// public constructor accepts an arbitrary proof or Apple API override.
    @MainActor static func enroll(scope: Scope, on client: DJConnectClient, currentNativeToken: Data,
                                  owner: any ProtectedCoreOwner,
                                  isCurrent: @escaping @MainActor () -> Bool) async throws -> Retained {
        func stillBound() -> Bool {
            isCurrent() && client.identity.deviceID == scope.deviceID &&
                (try? client.watchMomentEnrollmentPairDigest()) == scope.localPairingSHA256
        }
        guard !inFlight, liveRelease == scope.release,
              nativeTokenDigest(currentNativeToken) == scope.tokenSHA256, stillBound()
        else { throw Failure.closed }
        let service = DCAppAttestService.shared
        guard service.isSupported else { throw Failure.closed }
        inFlight = true
        defer { inFlight = false }
        let directory = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                     appropriateFor:nil,create:true)
            .appendingPathComponent("DJConnectWatchMomentFirstKey-v1",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        var location = directory, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
        let journal = directory.appendingPathComponent(try scope.journalCoordinate())
        let ports = Ports(load:{
            do {
                let bytes = try Data(contentsOf:journal)
                guard bytes.count <= 4_096 else { throw Failure.invalid }
                return try JSONDecoder().decode(Record.self,from:bytes)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }, save:{ state in
            try JSONEncoder().encode(state).write(to:journal,options:[.atomic,.completeFileProtection])
        },current:{
            stillBound() && WKApplication.shared().applicationState == .active && liveRelease == scope.release
        },canUseApple:{
            guard service.isSupported, WKApplication.shared().applicationState == .active else { return false }
            // Observe permission only. The product toggle owns prompting.
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            return settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
        },wall:{Int64(Date().timeIntervalSince1970*1000)},uptime:{ProcessInfo.processInfo.systemUptime},
        owner:owner,generate:{try await service.generateKey()},attest:{try await service.attestKey($0,clientDataHash:$1)})
        return try await run(scope:scope,ports:ports)
    }
    #endif

    static func canonical(_ value: Any) throws -> Data {
        guard JSONSerialization.isValidJSONObject(value) else { throw Failure.invalid }
        return try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.withoutEscapingSlashes])
    }
    private static func closed(_ raw: Data, keys: Set<String>, limit: Int) throws -> [String:Any] {
        guard raw.count <= limit else { throw Failure.invalid }
        try DJConnectSurfacePushJSON.validate(raw)
        guard let value = try JSONSerialization.jsonObject(with:raw) as? [String:Any], Set(value.keys) == keys
        else { throw Failure.invalid }
        return value
    }
    static func sha256(_ bytes: Data) -> String { lowerHex(Data(SHA256.hash(data:bytes))) }
    private static func lowerHex(_ bytes: Data) -> String { bytes.map { String(format:"%02x",$0) }.joined() }
    private static func digest(_ text: String) -> Bool { matches(text,#"\A[0-9a-f]{64}\z"#) }
    private static func identifier(_ text: String) -> Bool { matches(text,#"\A[A-Za-z0-9_-]{1,128}\z"#) }
    private static func lifecycleID(_ text: String) -> Bool { matches(text,#"\A[A-Za-z0-9._~-]{1,160}\z"#) }
    private static func matches(_ text: String,_ regex: String) -> Bool { text.range(of:regex,options:.regularExpression) != nil }
    private static func webToken(_ text: String) -> Bool {
        guard matches(text,#"\A[A-Za-z0-9_-]{43}\z"#),
              let data = Data(base64Encoded:text.replacingOccurrences(of:"-",with:"+")
                .replacingOccurrences(of:"_",with:"/")+"="),data.count == 32 else { return false }
        return data.base64EncodedString().replacingOccurrences(of:"+",with:"-")
            .replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"") == text
    }
}
