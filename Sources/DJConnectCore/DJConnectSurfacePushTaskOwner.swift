import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Process-local task custody. Native tokens/paired status are candidates, not
/// consent or a qualified original-purpose/clock witness. The public initializer
/// has NO admission factory, so acquisition remains closed in production.
@MainActor public final class DJConnectSurfacePushTaskOwner {
    public enum Role: String, Sendable { case widget, liveActivityUpdate = "live_activity_update" }
    public enum Phase: Equatable { case idle, admissionUnavailable, profileUnavailable, preparing, registering, registeredWithoutReadCustody, registered, uncertain, withdrawn }
    public struct Scope: Equatable, Sendable {
        public let installation: String
        public let binding: String
        public let sessionID: String
        public let origin: URL
        public let deviceID: String
        public let clientType: String
        public let consentGeneration: UUID?
        public init?(installation: String, binding: String, sessionID: String, origin: URL, deviceID: String, clientType: String,
                     consentGeneration: UUID? = nil) {
            guard !installation.isEmpty, installation.utf8.count <= 2048,
                  !binding.isEmpty, binding.utf8.count <= 2048,
                  DJConnectSurfacePushCoordinate.identifier(sessionID), DJConnectSurfacePushCoordinate.identifier(deviceID),
                  ["ios", "macos", "watchos"].contains(clientType),
                  let c = URLComponents(url: origin, resolvingAgainstBaseURL: false),
                  ["http", "https"].contains(c.scheme), c.host?.isEmpty == false,
                  c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
                  c.path.isEmpty || c.path == "/" else { return nil }
            self.installation = installation; self.binding = binding
            self.sessionID = sessionID; self.origin = origin; self.deviceID = deviceID; self.clientType = clientType
            self.consentGeneration = consentGeneration
        }
    }
    public struct Candidate: Equatable, Sendable {
        public let role: Role
        public let token: Data
        public let platform: String
        public let osVersion: String
        public let environment: String?
        public let target: [String: String]
        public init?(role: Role, token: Data, platform: String, osVersion: String,
                     environment: String?, target: [String: String]) {
            let fields: Set<String> = role == .widget
                ? ["instance_id", "app_bundle_id", "extension_bundle_id", "widget_kind"]
                : ["instance_id", "app_bundle_id", "activity_id", "attributes_type"]
            guard (16...2048).contains(token.count), ["ios", "ipados", "macos", "watchos"].contains(platform),
                  role == .widget || DJConnectSurfacePushRequest.matchesLiveActivityTarget(platform: platform, target: target),
                  platform != "watchos" || (role == .widget && target["app_bundle_id"] == "dev.djconnect.ios.watch" &&
                    target["extension_bundle_id"] == DJConnectWatchWidgetPushToken.extensionBundleID &&
                    target["widget_kind"] == DJConnectWatchWidgetPushToken.widgetKind),
                  environment.map({ ["sandbox", "production"].contains($0) }) ?? true, Set(target.keys) == fields,
                  target.values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 200 }) else { return nil }
            self.role = role; self.token = token; self.platform = platform
            self.osVersion = osVersion; self.environment = environment; self.target = target
        }
    }

    // Internal MODEL seam only: no UI/runtime factory, persisted flag, wire rho
    // or public constructor can make one. A genuine factory still requires the
    // independently qualified OS clock/domain + original first-purpose flow.
    final class Admission {
        private var valid = true
        func withdraw() { valid = false }
        func isCurrent() -> Bool {
            guard valid, current() else { valid = false; return false }
            return true
        }
        let consent: [String: Bool]
        let current: () -> Bool
        let bounds: (DJConnectSurfacePushV3Data.Context, ContinuousClock.Instant) -> (purpose: ContinuousClock.Instant, submit: ContinuousClock.Instant)?
        init(modelConsent: [String: Bool], current: @escaping () -> Bool,
             modelBounds: @escaping (DJConnectSurfacePushV3Data.Context, ContinuousClock.Instant) -> (purpose: ContinuousClock.Instant, submit: ContinuousClock.Instant)?) {
            consent = modelConsent; self.current = current; bounds = modelBounds
        }
    }
    private struct Pin {
        let epoch: UUID
        let expiry: Int64
        let deadline: ContinuousClock.Instant
    }
    private struct Registered {
        let candidate: Candidate
        let admission: Admission
        let pin: Pin
        let receipt: DJConnectSurfacePushReceipt
        var coordinate: DJConnectSurfacePushCoordinate { receipt.coordinate }
        let read: DJConnectSurfaceBackgroundRead
        let client: DJConnectClient
    }
    public private(set) var phase: Phase = .idle
    public private(set) var coordinate: DJConnectSurfacePushCoordinate?
    public private(set) var uncertainOperationID: String?
    public var hasReadCustody: Bool {
        guard phase == .registered, let registered else { return false }
        guard registered.admission.isCurrent(), ContinuousClock.now < registered.pin.deadline else {
            withdrawLocally(); return false // Observed loss is terminal; no A→B→A revival.
        }
        return true
    }
    public var hasOwnedTask: Bool { task != nil || readTask != nil || retainedReadTask != nil || watchReadTask != nil || statusTask != nil || onlineStatusTask != nil }
    public var hasCurrentOnlineReadCustody: Bool {
        guard phase == .registered, candidate != nil, candidate == attemptedCandidate,
              let expiry = onlineExpiryMS else { return false }
        return Int64(Date().timeIntervalSince1970 * 1000) < expiry
    }
    public var observationGeneration: UUID { epoch }
    private let role: Role
    private let provider: ((Scope, Candidate) -> Admission?)?
    private var scope: Scope?
    private var candidate: Candidate?
    private var epoch = UUID()
    private var task: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var readTask: Task<DJConnectSurfacePushReadResponse?, Error>?
    private var retainedReadTask: Task<DJConnectPassiveSession?, Error>?
    private var watchReadTask: Task<DJConnectWatchWidgetCache, Error>?
    private var watchReadFloor: (coordinate: DJConnectSurfacePushCoordinate, value: DJConnectWatchWidgetReadFloor)?
    private var statusTask: Task<DJConnectSurfacePushStatus?, Error>?
    private var readGeneration = UUID()
    private var statusGeneration = UUID()
    private var admissionInUse: Admission?
    private var attemptedCandidate: Candidate?
    private var registered: Registered?
    private var onlineTarget: [String: String]?
    private var onlineExpiryMS: Int64?
    private var onlineStatusTask: Task<Void, Never>?
    public private(set) var rejectedOnlinePublicationID: String?
    // A temporary loss of the owner cannot erase an outstanding write.
    // These are comparison data only, never authorization or a credential.
    private var pendingPublicationScope: Scope?
    private var requiredReplacementID: String?
    private var pendingOnlineRead: (request: DJConnectSurfacePushRequest, receipt: DJConnectSurfacePushReceipt)?
    private var pins: [String: Pin] = [:] // Retained minima, including withdrawn/ABA contexts.

    public init(role: Role) { self.role = role; provider = nil }
    init(role: Role, modelProvider: @escaping (Scope, Candidate) -> Admission?) {
        self.role = role; provider = modelProvider
    }
    public func bind(_ next: Scope?) {
        guard next != scope else { return }
        withdrawLocally(); scope = next; candidate = nil
        if let next, let pendingPublicationScope, next != pendingPublicationScope {
            self.pendingPublicationScope = nil
            rejectedOnlinePublicationID = nil; requiredReplacementID = nil
            uncertainOperationID = nil
        }
        attemptedCandidate = nil
        if next != nil { phase = .idle }
    }
    /// No await precedes local withdrawal. Old completions cannot refill read
    /// custody, including same-visible-owner A→B→A and cancelled HTTP replies.
    public func withdrawLocally() {
        if role == .widget, scope?.clientType == "watchos" { DJConnectWatchWidgetRetainedRead.withdraw() }
        epoch = UUID(); registered = nil; coordinate = nil
        onlineTarget = nil
        onlineExpiryMS = nil
        pendingOnlineRead = nil
        watchReadFloor = nil
        admissionInUse?.withdraw(); admissionInUse = nil
        expiryTask?.cancel(); expiryTask = nil
        cancelReads()
        let old = task; task = nil; old?.cancel()
        candidate = nil; phase = .withdrawn
        // Pins are never evicted to create a new first-purpose assumption.
    }
    public func observe(_ next: Candidate?) {
        guard next != candidate else { return }
        // A placed widget can temporarily lack currentPushInfo. Fence reads
        // but retain the acknowledged coordinate for an exact comparison
        // when the framework reports a token again. Removal uses withdrawal.
        if next == nil, role == .widget, scope?.clientType != "watchos",
           task == nil, onlineExpiryMS != nil, uncertainOperationID == nil {
            suspendOnlineWidget()
            return
        }
        let resumeRead = phase == .withdrawn && pendingOnlineRead != nil && next != nil && next == attemptedCandidate
        if !resumeRead { pendingOnlineRead = nil }
        if role == .widget, scope?.clientType == "watchos", registered != nil {
            DJConnectWatchWidgetRetainedRead.withdraw()
        }
        if task != nil || phase == .uncertain {
            cancelReads()
            registered = nil; admissionInUse?.withdraw()
            expiryTask?.cancel(); expiryTask = nil
            task?.cancel(); task = nil; epoch = UUID()
            candidate = next; phase = .uncertain
            return // Never replace a possibly sent write with another UUID.
        }
        expiryTask?.cancel(); expiryTask = nil
        cancelReads()
        registered = nil // Rotation scrubs local reads before preparation awaits.
        candidate = next
        if resumeRead { phase = .registeredWithoutReadCustody }
        if next == nil { withdrawLocally() }
    }
    public func nativeActivityEnded(_ activityID: String) {
        guard role == .liveActivityUpdate, candidate?.target["activity_id"] == activityID else { return }
        withdrawLocally()
    }
    /// Explicitly selected operation; repeated calls on the same observed token
    /// never retry an uncertain result or an already owned task.
    public func register(using client: DJConnectClient, observationGeneration: UUID) {
        guard !Task.isCancelled, observationGeneration == epoch, task == nil, phase != .uncertain, let scope, let candidate,
              candidate.role == role, candidate != attemptedCandidate, client.baseURL == scope.origin,
              client.identity.deviceID == scope.deviceID, client.identity.clientType.rawValue == scope.clientType else { return }
        guard role == .widget else { phase = .profileUnavailable; return }
        guard let admission = provider?(scope, candidate), admission.isCurrent() else {
            phase = .admissionUnavailable; return
        }
        if let registered, registered.candidate == candidate { return }
        let started = ContinuousClock.now // Original C0, before ANY await/child scheduling.
        let operation = DJConnectOperationIdentity.uuidV7(milliseconds: Int(Date().timeIntervalSince1970 * 1000))
        guard let environment = candidate.environment, let request = DJConnectSurfacePushRequest(identity: client.identity, sessionID: scope.sessionID,
            operationID: operation, platform: candidate.platform, osVersion: candidate.osVersion,
            target: candidate.target, token: candidate.token, environment: environment,
            consent: admission.consent, expected: coordinate) else { phase = .admissionUnavailable; return }
        let captured = epoch, expected = coordinate
        attemptedCandidate = candidate; admissionInUse = admission
        phase = .preparing
        task = Task { [weak self] in
            guard let self else { return }
            defer { if epoch == captured { task = nil } }
            await performRegistration(client: client, scope: scope, candidate: candidate, admission: admission,
                                      request: request, operation: operation, started: started, captured: captured, expected: expected)
        }
    }
    /// Background and inactive callbacks can repeat before consent is read
    /// again. A receipt is comparison data only. Keep it in memory under the
    /// existing scope and fence every publisher and pending read.
    public func suspendOnlineWidget() {
        let acknowledged = role == .widget && scope?.clientType != "watchos"
            && uncertainOperationID == nil && onlineExpiryMS != nil
        let expiry = onlineExpiryMS, target = onlineTarget, previous = coordinate
        let pending = pendingOnlineRead
        withdrawLocally()
        if acknowledged {
            onlineExpiryMS = expiry
            onlineTarget = target
            coordinate = previous
            pendingOnlineRead = pending
        }
    }

    /// The caller can only suspend an already known binding. A different
    /// owner, origin, Session or choice discards the previous evidence.
    public func suspendOnlineWidget(ifMatching retained: Scope?) {
        guard let retained, scope == retained else { bind(nil); return }
        suspendOnlineWidget()
    }

    /// The Watch's original passive grant is part of Core's push admission.
    /// A later grant in the same Session cannot adopt the earlier reader.
    /// Keep a comparison fence until a different authorized publication and
    /// preparation have both been acknowledged. Never replay a pending write.
    public func withdrawWatchWidgetGrant(_ evidence: DJConnectClient.WidgetFirstKeyEvidence?) {
        guard role == .widget, let scope, scope.clientType == "watchos" else { return }
        if let publication = evidence?.projectPublicationID, rejectedOnlinePublicationID == nil {
            pendingPublicationScope = scope
            rejectedOnlinePublicationID = publication
        }
        withdrawLocally()
    }

    /// Called only after new consent readback. Core removes expired rows, so a
    /// fresh preparation must not rotate the old coordinate. Expiry itself is
    /// never admission: leave the owner withdrawn until new inventory arrives.
    public func retireExpiredOnlineRegistration() -> Bool {
        retireExpiredOnlineRegistration(atMS: Int64(Date().timeIntervalSince1970 * 1000))
    }

    func retireExpiredOnlineRegistration(atMS now: Int64) -> Bool {
        guard role == .widget, !Task.isCancelled, task == nil, uncertainOperationID == nil,
              phase == .registered || phase == .registeredWithoutReadCustody || phase == .withdrawn,
              let onlineExpiryMS, now >= onlineExpiryMS else { return false }
        withdrawLocally()
        attemptedCandidate = nil
        return true
    }

    // A denied online request can have committed. Keep its uncertainty and
    // fence further submits, including after another foreground transition.
    private func rejectOnlinePublication(_ evidence: DJConnectClient.WidgetFirstKeyEvidence?,
                                         notify: @MainActor () -> Void) {
        guard let id = evidence?.projectPublicationID,
              rejectedOnlinePublicationID == nil else { return }
        pendingPublicationScope = scope
        rejectedOnlinePublicationID = id
        phase = .uncertain
        if requiredReplacementID == nil { notify() }
    }

    /// The caller has just received the matching new Core preparation ACK.
    /// Drop the old coordinate only for an acknowledged successor of the
    /// rejected publication. A fresh WidgetCenter observation is still needed.
    public func acceptReplacementPreparation(_ evidence: DJConnectClient.WidgetFirstKeyEvidence) -> Bool {
        guard let rejectedOnlinePublicationID, !Task.isCancelled, task == nil, onlineStatusTask == nil,
              scope != nil, pendingPublicationScope == scope,
              evidence.supersedesWidgetPublication(rejectedOnlinePublicationID) else { return false }
        withdrawLocally()
        self.rejectedOnlinePublicationID = nil
        attemptedCandidate = nil; uncertainOperationID = nil
        requiredReplacementID = evidence.projectPublicationID
        return true
    }

    enum OnlineStatus { case current, rejected, unconfirmed }

    static func checkOnlineStatus(_ client: DJConnectClient, session: String,
                                  coordinate: DJConnectSurfacePushCoordinate, platform: String, expiry: Int64,
                                  current: @escaping @MainActor @Sendable () -> Bool) async -> OnlineStatus {
        do {
            let receipt = try await client.onlineWidgetStatus(sessionID: session,
                registrationID: coordinate.registration_id, isCurrent: current).registration
            guard current(), receipt.coordinate == coordinate, receipt.token_role == "widget",
                  receipt.platform == platform, receipt.expires_at_ms == expiry else { return .unconfirmed }
            switch receipt.state {
            case "registered": return .current
            case "withdrawn", "expired", "revoked": return .rejected
            default: return .unconfirmed
            }
        } catch DJConnectError.profile(_, 403, _) {
            return current() ? .rejected : .unconfirmed
        } catch { return .unconfirmed }
    }

    /// Core acknowledges registration independently of issuing the extension's
    /// read credential. Only installed local custody may authorize a timeline.
    public func registerOnline(using client: DJConnectClient, observationGeneration: UUID, lockedDisplay: Bool,
                               evidence: DJConnectClient.WidgetFirstKeyEvidence? = nil,
                               onRejection: @escaping @MainActor () -> Void = {},
                               reportPhase: @escaping @MainActor (Phase) -> Void = { _ in },
                               authorityIsCurrent: @escaping @MainActor @Sendable () -> Bool) {
        guard role == .widget, !Task.isCancelled, authorityIsCurrent(), observationGeneration == epoch,
              task == nil, onlineStatusTask == nil, phase != .uncertain, rejectedOnlinePublicationID == nil,
              pendingPublicationScope == nil || uncertainOperationID == nil,
              requiredReplacementID == nil || (evidence?.projectPublicationID == requiredReplacementID && evidence?.expired == false),
              let scope, let candidate, candidate.role == .widget,
              scope.consentGeneration != nil,
              client.baseURL == scope.origin, client.identity.deviceID == scope.deviceID,
              client.identity.clientType.rawValue == scope.clientType,
              registered == nil, let realm = candidate.environment,
              let environment = DJConnectPushEnvironment(rawValue: realm),
              onlineTarget == nil || onlineTarget == candidate.target else { return }
        // A terminal rejection can arrive before WidgetCenter rotates its token.
        // Verify the exact old coordinate before either reuse or rotation. Only
        // a new authorized publication may replace a revoked generation.
        if let coordinate, let onlineExpiryMS, evidence?.projectPublicationID != nil {
            guard Int64(Date().timeIntervalSince1970 * 1000) < onlineExpiryMS else { return }
            if phase == .registered { phase = .withdrawn }
            let check = UUID()
            statusGeneration = check
            onlineStatusTask = Task { [weak self] in
                guard let self else { return }
                defer { if statusGeneration == check { onlineStatusTask = nil } }
                let current: @MainActor @Sendable () -> Bool = {
                    !Task.isCancelled && self.epoch == observationGeneration && self.statusGeneration == check &&
                        self.scope == scope && self.candidate == candidate && self.coordinate == coordinate &&
                        authorityIsCurrent()
                }
                let status = await Self.checkOnlineStatus(client, session: scope.sessionID, coordinate: coordinate,
                    platform: candidate.platform, expiry: onlineExpiryMS, current: current)
                guard current() else { return }
                switch status {
                case .current:
                    guard Int64(Date().timeIntervalSince1970 * 1000) < onlineExpiryMS else { return }
                    submitOnline(client, scope: scope, candidate: candidate, environment: environment,
                        lockedDisplay: lockedDisplay, evidence: evidence, onRejection: onRejection,
                        reportPhase: reportPhase, authorityIsCurrent: authorityIsCurrent)
                case .rejected:
                    rejectOnlinePublication(evidence, notify: onRejection)
                    reportPhase(phase)
                case .unconfirmed: break
                }
            }
            return
        }
        submitOnline(client, scope: scope, candidate: candidate, environment: environment,
            lockedDisplay: lockedDisplay, evidence: evidence, onRejection: onRejection,
            reportPhase: reportPhase, authorityIsCurrent: authorityIsCurrent)
    }

    private func submitOnline(_ client: DJConnectClient, scope: Scope, candidate: Candidate,
                              environment: DJConnectPushEnvironment, lockedDisplay: Bool,
                              evidence: DJConnectClient.WidgetFirstKeyEvidence?,
                              onRejection: @escaping @MainActor () -> Void,
                              reportPhase: @escaping @MainActor (Phase) -> Void,
                              authorityIsCurrent: @escaping @MainActor @Sendable () -> Bool) {
        let pending = pendingOnlineRead
        let request: DJConnectSurfacePushRequest
        if let pending {
            guard phase == .registeredWithoutReadCustody, candidate == attemptedCandidate,
                  pending.receipt.expires_at_ms > Int64(Date().timeIntervalSince1970 * 1000) else { return }
            request = pending.request
        } else {
            if candidate == attemptedCandidate {
                guard phase == .withdrawn, let coordinate, let onlineExpiryMS,
                      DJConnectWidgetOnlineRead.hasRetainedRead(origin: scope.origin, sessionID: scope.sessionID,
                          environment: environment, platform: candidate.platform, coordinate: coordinate,
                          expiry: onlineExpiryMS), authorityIsCurrent() else { return }
                phase = .registered
                reportPhase(phase)
                return
            }
            let operation = DJConnectOperationIdentity.uuidV7(milliseconds: Int(Date().timeIntervalSince1970 * 1000))
            guard let registration = DJConnectSurfacePushRequest(identity: client.identity, sessionID: scope.sessionID,
                operationID: operation, platform: candidate.platform, osVersion: candidate.osVersion,
                target: candidate.target, token: candidate.token, environment: environment.rawValue,
                consent: ["background_read": true, "os_snapshot_cache": true, "locked_display": lockedDisplay,
                          "external_push_content": false, "allow_remote_start": false], expected: coordinate) else { return }
            request = registration
            attemptedCandidate = candidate; phase = .registering
            if evidence?.projectPublicationID != nil { pendingPublicationScope = scope }
            uncertainOperationID = operation
        }
        let captured = epoch
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if epoch == captured {
                    task = nil
                    if authorityIsCurrent() { reportPhase(phase) }
                }
            }
            let current: @MainActor @Sendable () -> Bool = {
                !Task.isCancelled && self.epoch == captured && self.scope == scope &&
                    self.candidate == candidate && authorityIsCurrent()
            }
            do {
                let receipt: DJConnectSurfacePushReceipt
                if let pending {
                    receipt = pending.receipt
                } else {
                    receipt = try await client.registerPreparedWidgetOnline(request, isCurrent: current)
                    guard current() else { throw CancellationError() }
                    coordinate = receipt.coordinate; onlineTarget = candidate.target
                    onlineExpiryMS = receipt.expires_at_ms
                    uncertainOperationID = nil; phase = .registeredWithoutReadCustody
                    pendingOnlineRead = (request, receipt)
                }
                let reader = try await client.authorizeOnlineWidgetRead(request, receipt: receipt, isCurrent: current)
                guard current() else { return }
                try DJConnectWidgetOnlineRead.retain(.init(origin: scope.origin, sessionID: scope.sessionID,
                    environment: environment, authorization: reader))
                pendingOnlineRead = nil
                pendingPublicationScope = nil; requiredReplacementID = nil
                phase = .registered
                #if canImport(WidgetKit)
                if !DJConnectLocalization.isQualificationProcess, let widgetKind = candidate.target["widget_kind"] {
                    let kinds = receipt.platform == "watchos"
                        ? DJConnectWatchWidgetPlacement.sessionTimelineKinds : [widgetKind]
                    for kind in kinds { WidgetCenter.shared.reloadTimelines(ofKind: kind) }
                }
                #endif
            } catch {
                guard epoch == captured else { return }
                if phase == .registeredWithoutReadCustody {
                    switch error as? DJConnectError {
                    case .authStale?, .profile?, .server(statusCode: 410, message: _)?:
                        // A denied read is not a transient failure or an expiry.
                        // Keep the candidate fenced until the scope changes.
                        withdrawLocally()
                    default: break
                    }
                    return
                }
                // A failed registration can include a committed Core write.
                // Keep the original operation and wait for an explicit new scope.
                phase = .uncertain
                if case .profile(_, 403, _)? = error as? DJConnectError, current() {
                    rejectOnlinePublication(evidence, notify: onRejection)
                }
            }
        }
    }

    private func performRegistration(client: DJConnectClient, scope: Scope, candidate: Candidate, admission: Admission,
                                     request: DJConnectSurfacePushRequest, operation: String, started: ContinuousClock.Instant,
                                     captured: UUID, expected: DJConnectSurfacePushCoordinate?) async {
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && self.epoch == captured && self.scope == scope && self.candidate == candidate && admission.isCurrent()
        }
        do {
            let prepared = try await prepareRegistrationContext(client: client, scope: scope, admission: admission,
                request: request, operation: operation, started: started, captured: captured, current: current)
            let context = prepared.context, mapped = prepared.bounds, deadline = prepared.pin.deadline, pin = prepared.pin
            guard current(), ContinuousClock.now < min(mapped.submit, deadline) else { throw CancellationError() }
            let reply = try await sendRegistration(request, context: context, operation: operation, client: client,
                current: current, submit: mapped.submit, deadline: deadline)
            try acceptRegistrationReply(reply, context: context, candidate: candidate, admission: admission,
                pin: pin, client: client, current: current, submit: mapped.submit, expected: expected, captured: captured)
        } catch {
            guard epoch == captured else { return }
            registered = nil
            // A failed context can also lose first-purpose history; don't
            // create a new original UUID from another polling callback.
            phase = uncertainOperationID != nil ? .uncertain : .withdrawn
        }
    }
    private struct PreparedRegistrationContext {
        let context: DJConnectSurfacePushV3Data.Context
        let bounds: (purpose: ContinuousClock.Instant, submit: ContinuousClock.Instant)
        let pin: Pin
    }

    private func prepareRegistrationContext(client: DJConnectClient, scope: Scope, admission: Admission,
                                            request: DJConnectSurfacePushRequest, operation: String, started: ContinuousClock.Instant,
                                            captured: UUID, current: @escaping @MainActor @Sendable () -> Bool) async throws -> PreparedRegistrationContext {
        guard current(), ContinuousClock.now < started.advanced(by: .seconds(30)) else { throw CancellationError() }
        let contextBytes = try JSONSerialization.data(withJSONObject: ["contract_version": 3,
            "device_id": request.deviceID, "client_type": request.clientType,
            "session_id": scope.sessionID, "operation_id": operation])
        uncertainOperationID = operation
        let raw = try await client.nativeSurfacePushV3POST("context", bytes: contextBytes, isCurrent: current)
        let context = try DJConnectSurfacePushV3Data.decodeContext(raw, matchingOperation: operation)
        guard current(), let mapped = admission.bounds(context, started),
              mapped.submit <= mapped.purpose,
              mapped.submit <= started.advanced(by: .milliseconds(context.contextRemainingAtOriginalStartMS)),
              mapped.purpose <= started.advanced(by: .milliseconds(context.purposeRemainingAtOriginalStartMS)) else { throw CancellationError() }
        let previous = pins[context.purposeReference]
        guard previous.map({ $0.epoch == captured && $0.expiry == context.purposeExpiryMS }) ?? (pins.count < 128) else { throw CancellationError() }
        let deadline = min(previous?.deadline ?? mapped.purpose, mapped.purpose)
        let pin = Pin(epoch: captured, expiry: context.purposeExpiryMS, deadline: deadline)
        pins[context.purposeReference] = pin
        return .init(context: context, bounds: mapped, pin: pin)
    }

    private func sendRegistration(_ request: DJConnectSurfacePushRequest, context: DJConnectSurfacePushV3Data.Context,
                                  operation: String, client: DJConnectClient, current: @escaping @MainActor @Sendable () -> Bool,
                                  submit: ContinuousClock.Instant, deadline: ContinuousClock.Instant) async throws -> Data {
        guard var body = try JSONSerialization.jsonObject(with: request.bytes) as? [String: Any] else { throw DJConnectError.invalidResponse }
        body["contract_version"] = 3; body["context_handle"] = context.contextHandle
        let bytes = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        phase = .registering; uncertainOperationID = operation
        return try await client.nativeSurfacePushV3POST("register", bytes: bytes, isCurrent: {
            current() && ContinuousClock.now < min(submit, deadline)
        })
    }

    private func acceptRegistrationReply(_ reply: Data, context: DJConnectSurfacePushV3Data.Context, candidate: Candidate,
                                         admission: Admission, pin: Pin, client: DJConnectClient,
                                         current: @escaping @MainActor @Sendable () -> Bool, submit: ContinuousClock.Instant,
                                         expected: DJConnectSurfacePushCoordinate?, captured: UUID) throws {
        let deadline = pin.deadline
        guard current(), ContinuousClock.now < min(submit, deadline) else { throw CancellationError() }
        let (receipt, read) = try decodeRegistrationReceipt(reply, context: context, candidate: candidate, expected: expected)
        guard current() else { throw CancellationError() }
        registered = Registered(candidate: candidate, admission: admission, pin: pin,
            receipt: receipt, read: read, client: client)
        coordinate = receipt.coordinate; uncertainOperationID = nil; phase = .registered
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, self.epoch == captured else { return }
            self.withdrawLocally()
        }
    }

    private func decodeRegistrationReceipt(_ reply: Data, context: DJConnectSurfacePushV3Data.Context,
                                           candidate: Candidate, expected: DJConnectSurfacePushCoordinate?) throws
        -> (receipt: DJConnectSurfacePushReceipt, read: DJConnectSurfaceBackgroundRead) {
        guard case .confirmed(let confirmed) = try DJConnectSurfacePushV3Data.decodeRegistration(reply, matchingContext: context),
              confirmed.receipt.platform == candidate.platform else { throw DJConnectError.invalidResponse }
        let value = try JSONDecoder().decode(DJConnectSurfacePushResponse.self, from: reply)
        guard let receipt = value.registration, let read = value.background_read,
              expected == nil || (receipt.coordinate.registration_id == expected?.registration_id &&
                receipt.coordinate.generation == expected?.generation &&
                expected!.revision < Int.max && receipt.coordinate.revision == expected!.revision + 1) else { throw DJConnectError.invalidResponse }
        return (receipt, read)
    }

    private func cancelReads() {
        readGeneration = UUID(); statusGeneration = UUID()
        readTask?.cancel(); readTask = nil; statusTask?.cancel(); statusTask = nil
        onlineStatusTask?.cancel(); onlineStatusTask = nil
        retainedReadTask?.cancel(); retainedReadTask = nil
        watchReadTask?.cancel(); watchReadTask = nil
    }
    /// Status is metadata only: it never reconstructs credentials or admission.
    public func status() async throws -> DJConnectSurfacePushStatus? {
        guard !Task.isCancelled, statusTask == nil, hasReadCustody, let scope, let value = registered else { return nil }
        let captured = epoch, operation = UUID(); statusGeneration = operation
        let pending = Task<DJConnectSurfacePushStatus?, Error> {
            try await value.client.surfacePushStatus(sessionID: scope.sessionID,
                registrationID: value.coordinate.registration_id, isCurrent: {
                    self.epoch == captured && self.scope == scope && self.hasReadCustody && self.candidate == value.candidate
                })
        }
        statusTask = pending
        defer { if statusGeneration == operation { statusTask = nil } }
        let result = try await withTaskCancellationHandler { try await pending.value } onCancel: { pending.cancel() }
        guard !Task.isCancelled, epoch == captured, statusGeneration == operation,
              scope == self.scope, hasReadCustody, candidate == value.candidate else { return nil }
        return result
    }
    /// This original scoped read never publishes a native cache or mints a
    /// field/extension lifetime. Cold B and display rights are separate gates.
    public func read() async throws -> DJConnectSurfacePushReadResponse? {
        guard !Task.isCancelled, readTask == nil, retainedReadTask == nil, watchReadTask == nil,
              hasReadCustody, let scope, let value = registered else { return nil }
        let captured = epoch, operation = UUID(); readGeneration = operation
        let pending = Task<DJConnectSurfacePushReadResponse?, Error> {
            let transport = try value.client.nativeSurfaceBackgroundTransport()
            let result = try await transport.read(value.read, isCurrent: {
                self.epoch == captured && self.scope == scope && self.hasReadCustody && self.candidate == value.candidate
            })
            guard self.epoch == captured, self.hasReadCustody,
                  result.success, result.contract_version == 1,
                  result.registration.coordinate == value.coordinate,
                  result.registration.expires_at_ms == value.pin.expiry,
                  result.registration.state == "registered", result.registration.token_role == self.role.rawValue,
                  result.registration.platform == value.candidate.platform,
                  result.registration.cache_policy == "private,no-store",
                  result.cache_policy == "private,no-store", result.passive_session.hasValidFields else { return nil }
            return result
        }
        readTask = pending
        defer { if readGeneration == operation { readTask = nil } }
        let result = try await withTaskCancellationHandler { try await pending.value } onCancel: { pending.cancel() }
        guard !Task.isCancelled, epoch == captured, readGeneration == operation,
              scope == self.scope, hasReadCustody, candidate == value.candidate else { return nil }
        return result
    }

    /// Joins the original registration to a still-current, explicit retained
    /// grant in this process. The scoped credential never leaves this task.
    func readRetainedWidget(_ grant: DJConnectRetainedWidgetGrant,
                            grantIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectPassiveSession? {
        guard role == .widget, !Task.isCancelled, readTask == nil, retainedReadTask == nil, watchReadTask == nil,
              hasReadCustody, let scope, scope.sessionID == grant.sessionID, let value = registered,
              grantIsCurrent() else { return nil }
        let operation = UUID()
        readGeneration = operation
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && self.readGeneration == operation && self.scope == scope &&
                self.hasReadCustody && self.candidate == value.candidate && grantIsCurrent()
        }
        let pending = Task<DJConnectPassiveSession?, Error> {
            let authorization = try await value.client.authorizeRetainedWidget(sessionID: grant.sessionID,
                grantID: grant.id, original: value.receipt, originalDeadline: value.pin.deadline, isCurrent: current)
            let transport = try value.client.nativeSurfaceBackgroundTransport()
            return try await transport.retainedWidgetRead(authorization, original: value.receipt,
                grant: grant, originalDeadline: value.pin.deadline, isCurrent: current)
        }
        retainedReadTask = pending
        defer { if readGeneration == operation { retainedReadTask = nil } }
        let result = try await withTaskCancellationHandler { try await pending.value } onCancel: { pending.cancel() }
        let now = Date()
        guard current(), now < Date(timeIntervalSince1970: Double(value.receipt.expires_at_ms) / 1000),
              let result, result.isCurrent(at: now) else { return nil }
        return result
    }
    func readWatchWidget(grant: DJConnectWatchWidgetResponse,
                         grantIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectWatchWidgetCache? {
        guard role == .widget, let scope, scope.clientType == "watchos", scope.consentGeneration != nil,
              scope.sessionID == grant.passive_session.session_id, readTask == nil, retainedReadTask == nil, watchReadTask == nil,
              hasReadCustody, let value = registered, value.candidate.platform == "watchos", grantIsCurrent() else { return nil }
        let operation = UUID()
        readGeneration = operation
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && self.readGeneration == operation && self.scope == scope &&
                self.hasReadCustody && self.candidate == value.candidate && grantIsCurrent()
        }
        // A later read of this registration must use the same grant and cannot
        // move behind an already accepted frame, even if the original grant could.
        let retainedFloor = watchReadFloor.flatMap { $0.coordinate == value.coordinate ? $0.value : nil }
        let floor = try retainedFloor ?? DJConnectWatchWidgetReadFloor(grant: grant)
        guard floor.matches(grant) else { throw DJConnectError.invalidResponse }
        let pending = Task<DJConnectWatchWidgetCache, Error> {
            let transport = try value.client.nativeSurfaceBackgroundTransport()
            return try await transport.watchWidgetRead(value.read, original: value.receipt, grant: grant,
                originalDeadline: value.pin.deadline, floor: retainedFloor, isCurrent: current)
        }
        watchReadTask = pending
        defer { if readGeneration == operation { watchReadTask = nil } }
        do {
            let result = try await withTaskCancellationHandler { try await pending.value } onCancel: { pending.cancel() }
            guard current(), result.isCurrent(at: Date()) else { return nil }
            let acceptedFloor = try floor.advancing(to: result.projection)
            watchReadFloor = (value.coordinate, acceptedFloor)
            if let realm = value.candidate.environment, let environment = DJConnectPushEnvironment(rawValue: realm) {
                try? DJConnectWatchWidgetRetainedRead.retain(origin: scope.origin, environment: environment,
                    receipt: value.receipt, credential: value.read, floor: acceptedFloor, originalDeadline: value.pin.deadline)
            }
            return result
        } catch let error as DJConnectError {
            if current() {
                switch error {
                case .authStale, .profile: withdrawLocally()
                default: break
                }
            }
            throw error
        }
    }

    /// Revoke claims local withdrawal synchronously; remote completion grants nothing.
    public func revoke() {
        // Copy NO read credential or native token into the revocation task.
        let proof = registered.map { (current: $0.admission.current, deadline: $0.pin.deadline,
                                       coordinate: $0.coordinate, client: $0.client) }
        let originalScope = scope
        withdrawLocally()
        guard !Task.isCancelled, let proof, let originalScope, proof.current(),
              ContinuousClock.now < proof.deadline else { return }
        let captured = epoch
        task = Task { [weak self] in
            guard let self else { return }
            defer { if epoch == captured { task = nil } }
            _ = try? await proof.client.revokeSurfacePush(sessionID: originalScope.sessionID,
                operationID: DJConnectOperationIdentity.uuidV7(milliseconds: Int(Date().timeIntervalSince1970 * 1000)),
                expected: proof.coordinate, isCurrent: {
                    !Task.isCancelled && self.epoch == captured && self.scope == originalScope &&
                    proof.current() && ContinuousClock.now < proof.deadline
                })
        }
    }
}

/// Dedicated Watch consumer. Native token custody is separate from Moments;
/// the production owner's original admission factory remains closed until the
/// Watch issuer/clock/read purpose has been independently qualified.
@MainActor public final class DJConnectWatchWidgetPushOwner {
    private let owner = DJConnectSurfacePushTaskOwner(role: .widget)
    public init() {}
    public var phase: DJConnectSurfacePushTaskOwner.Phase { owner.phase }
    public var observationGeneration: UUID { owner.observationGeneration }
    public func bind(_ scope: DJConnectSurfacePushTaskOwner.Scope?) {
        guard let scope, scope.clientType == "watchos", scope.deviceID.hasPrefix("djconnect-watchos-"),
              scope.consentGeneration != nil else { owner.withdrawLocally(); owner.bind(nil); return }
        owner.bind(scope)
    }
    public func observe(_ candidate: DJConnectSurfacePushTaskOwner.Candidate?) {
        guard let candidate, candidate.platform == "watchos", candidate.role == .widget else { owner.observe(nil); return }
        owner.observe(candidate)
    }
    public func register(using client: DJConnectClient, observationGeneration: UUID) {
        guard client.identity.clientType == .watchos else { return }
        owner.register(using: client, observationGeneration: observationGeneration)
    }
    public func read(grant: DJConnectWatchWidgetResponse,
                     grantIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DJConnectWatchWidgetCache? {
        try await owner.readWatchWidget(grant: grant, grantIsCurrent: grantIsCurrent)
    }
    public func withdrawLocally() { owner.withdrawLocally() }
}
