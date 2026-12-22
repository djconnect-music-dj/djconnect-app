import DJConnectCore
import Foundation

#if os(iOS) && canImport(ActivityKit)
// The SDK's Activity reference predates Sendable annotations. Our bookkeeping
// and state observation stay on MainActor; lifecycle calls are serialized by
// the app model and await ActivityKit's own asynchronous implementation.
@preconcurrency import ActivityKit
import UIKit

/// Called serially by the app model. Widget, Lock Screen and Island consume
/// exactly the same admitted snapshot. Playback alone can never start it.
@available(iOS 16.1, *)
@MainActor
enum DJConnectSessionSurfaceActivityController {
    /// Native side of the future receiving port. Only an actual request result
    /// can create this object. It supplies no rich-start/read/relay permission,
    /// no rate qualification and no cold-process adoption.
    @MainActor final class NativeTarget: SessionSurfaceRetirableHandle {
        private let activity: Activity<DJConnectSessionLiveActivityAttributes>
        let originalAttributes: Data
        let dispatchCapture: DJConnectNativeSurfaceClockCapture
        private let custody: SessionSurfaceNativeCustody.Ticket
        private(set) var isRetired = false
        var activityID: String { activity.id }
        var presentationID: String { activity.attributes.presentationID }
        var originalPresentationGeneration: String? { isCurrent ? custody.originalPresentationGeneration : nil }
        fileprivate init(activity: Activity<DJConnectSessionLiveActivityAttributes>, attributes: Data,
                         custody: SessionSurfaceNativeCustody.Ticket, capture: DJConnectNativeSurfaceClockCapture) {
            self.activity = activity; originalAttributes = attributes; self.custody = custody
            dispatchCapture = capture
        }
        var ownsLifecycle: Bool { !isRetired && custody.isOwnerCurrent }
        var isCurrent: Bool {
            guard ownsLifecycle,
                  activity.activityState == .active || activity.activityState == .stale,
                  (try? JSONEncoder().encode(activity.attributes)) == originalAttributes else { return false }
            let inventory = Activity<DJConnectSessionLiveActivityAttributes>.activities.filter { $0.id == activity.id }
            return inventory.count == 1 && inventory[0].attributes.presentationID == presentationID
        }
        var currentPlaybackFrame: DJConnectDirectActivityPlayback? {
            guard isCurrent, activity.activityState == .active, let deadline = activity.content.staleDate,
                  Date() < deadline else { return nil }
            return activity.content.state.directActivityPlayback
        }

        func observePlayback(_ receive: @MainActor () async -> Void) async {
            let updates = activity.contentUpdates
            if currentPlaybackFrame != nil { await receive() }
            for await _ in updates {
                guard !Task.isCancelled, isCurrent else { break }
                if currentPlaybackFrame != nil { await receive() }
            }
        }

        func refreshArtwork(for frame: DJConnectDirectActivityPlayback) async -> Bool {
            guard #available(iOS 17.2, *), currentPlaybackFrame == frame else { return false }
            let content = activity.content
            guard content.state.directActivityPlayback == frame else { return false }
            await activity.update(content, timestamp: frame.observedAt)
            return true
        }
        var canFillInitialPlayback: Bool {
            let state = activity.content.state
            return isCurrent && state.directActivityPlayback == nil && state.playbackObservation == nil &&
                state.rich?.directFrameID == nil && state.neutralActivityFreshness(at: Date(), systemStale: false) == nil
        }
        var hasCurrentRegisteredPublication: Bool {
            let snapshot = activity.content.state
            return isCurrent && snapshot.rich?.directFrameID != nil && snapshot.isCurrent(at: Date())
        }
        func hasNewerPlayback(than observation: Date, publication: SessionSurfaceNativeCustody.Ticket,
                              at now: Date) -> Bool {
            guard isCurrent, activity.activityState == .active,
                  let shared = UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier),
                  !DJConnectSessionSurfaceSnapshot.privateCacheFallbackSuppressed(in: shared) else { return false }
            let content = activity.content
            guard let frame = content.state.directActivityPlayback,
                  frame.presentationID == presentationID else { return false }
            return publication.retainsNewerPlayback(frame,
                permission: .load(from: shared, at: now), after: observation, staleDate: content.staleDate, at: now)
        }
        func hasNewerNeutralStatus(than priorObservation: Date, at now: Date) -> Bool {
            guard isCurrent, activity.activityState == .active else { return false }
            let content = activity.content
            guard let staleDate = content.staleDate, now < staleDate else { return false }
            return content.state.hasNewerNeutralActivityStatus(than: priorObservation, at: now, systemStale: false)
        }
        func update(_ content: ActivityContent<DJConnectSessionSurfaceSnapshot>,
                    publication: SessionSurfaceNativeCustody.Ticket) async {
            guard isCurrent, publication.canPublish() else { return }
            await activity.update(content)
        }
        func updateRegistered(_ publication: DJConnectDirectActivityPublication) async throws -> Bool {
            guard isCurrent, publication.isCurrent else { return false }
            try publication.stageArtwork()
            guard isCurrent, publication.isCurrent else { return false }
            // Existing SDK result only; no request, migration or adoption.
            await activity.update(ActivityContent(state: publication.snapshot, staleDate: publication.snapshot.expiresAt))
            return isCurrent && publication.isCurrent
        }
        func retire() { isRetired = true }
    }
    private static let nativeTargets = SessionSurfaceNativeHandleRegistry<NativeTarget>()

    static func ownedHostWakeTarget(presentationID: String) -> NativeTarget? {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }
        let matching = nativeTargets.values.filter { $0.presentationID == presentationID && $0.isCurrent }
        return matching.count == 1 ? matching[0] : nil
    }

    static func endForPrivatePlaybackWithdrawal(presentationID: String, activityID: String?) async {
        let matches = Activity<DJConnectSessionLiveActivityAttributes>.activities.filter {
            $0.attributes.presentationID == presentationID && (activityID == nil || $0.id == activityID)
        }
        guard matches.count == 1, let activity = matches.first else { return }
        DJConnectSessionSurfacePresentation.applicationEnded(presentationID, wasDismissed: false,
            activityID: activity.id, in: .standard)
        withdrawPush(activity)
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    /// Negative cleanup only. No cold SDK object becomes a positive target.
    static func retirePrivateContentForStatusMode() async {
        for old in Activity<DJConnectSessionLiveActivityAttributes>.activities where old.content.state.playbackObservation == nil {
            DJConnectSessionSurfacePresentation.applicationEnded(old.attributes.presentationID,
                wasDismissed: old.activityState == .dismissed, activityID: old.id, in: .standard)
            withdrawPush(old)
            await old.end(nil, dismissalPolicy: .immediate)
        }
    }
    private static let pushRequestedKey = "DJConnectSessionActivity.pushRequestedID.v1"
    private static var stateObservers: [String: Task<Void, Never>] = [:]
    private static var tokenObservers: [String: Task<Void, Never>] = [:]
    private static var nativePushChanged: (@MainActor (DJConnectActivityPushToken?, String) -> Void)?
    private static func withdrawPush(_ activity: Activity<DJConnectSessionLiveActivityAttributes>) {
        withdrawPush(activity, target: nativeTargets[activity.id])
    }
    private static func withdrawPush(_ activity: Activity<DJConnectSessionLiveActivityAttributes>, target: NativeTarget?) {
        if let target { nativeTargets.retire(target, id: activity.id) }
        if let content = activity.content.state.rich {
            DJConnectDirectActivityArtworkCache.withdraw(for: content)
        }
        nativePushChanged?(nil, activity.id) // The model fences removal by exact native activity ID.
        tokenObservers.removeValue(forKey: activity.id)?.cancel()
        DJConnectActivityPushToken.withdraw(activityID: activity.id, in: .standard)
        if UserDefaults.standard.string(forKey: pushRequestedKey) == activity.id {
            UserDefaults.standard.removeObject(forKey: pushRequestedKey)
        }
    }
    private static func recordPush(_ token: Data, for activity: Activity<DJConnectSessionLiveActivityAttributes>) {
        guard nativeTargets[activity.id]?.isCurrent == true,
              let pending = DJConnectActivityPushToken(token: token, activityID: activity.id,
                  presentationID: activity.attributes.presentationID) else { return }
        if (try? DJConnectActivityPushToken.recordIfCurrent(pending, in: .standard)) == true {
            nativePushChanged?(pending, activity.id)
        }
    }
    private static func observe(_ activity: Activity<DJConnectSessionLiveActivityAttributes>) {
        guard stateObservers[activity.id] == nil else { return }
        let originalTarget = nativeTargets[activity.id]
        if let token = activity.pushToken { recordPush(token, for: activity) }
        tokenObservers[activity.id] = Task {
            for await token in activity.pushTokenUpdates {
                guard !Task.isCancelled else { break }
                recordPush(token, for: activity)
            }
        }
        stateObservers[activity.id] = Task {
            for await state in activity.activityStateUpdates {
                if state == .dismissed {
                    DJConnectSessionSurfacePresentation.userDismissed(activity.attributes.presentationID, activityID: activity.id, in: .standard)
                    break
                }
                if state == .ended {
                    if let originalTarget, nativeTargets[activity.id] === originalTarget, originalTarget.ownsLifecycle {
                        DJConnectSessionSurfacePresentation.observedSystemEnd(activity.attributes.presentationID,
                            activityID: activity.id, in: .standard)
                    }
                    break
                }
            }
            withdrawPush(activity, target: originalTarget)
            stateObservers[activity.id] = nil
        }
    }
    // Fresh actual SDK inventory only. Never restore authority from a pending
    // token saved by a previous process or from a different Activity instance.
    static func currentNativePushToken(presentationID: String?) -> DJConnectActivityPushToken? {
        guard ActivityAuthorizationInfo().areActivitiesEnabled, let presentationID else { return nil }
        let inventory = Activity<DJConnectSessionLiveActivityAttributes>.activities.filter {
            $0.attributes.presentationID == presentationID && ($0.activityState == .active || $0.activityState == .stale)
        }
        guard inventory.count == 1, let activity = inventory.first,
              nativeTargets[activity.id]?.isCurrent == true, let token = activity.pushToken,
              DJConnectSessionSurfacePresentation.ownsPushToken(presentationID: presentationID,
                  activityID: activity.id, in: .standard) else { return nil }
        return DJConnectActivityPushToken(token: token, activityID: activity.id, presentationID: presentationID)
    }
    private static func endCurrentActivities(publication: SessionSurfaceNativeCustody.Ticket, reason: String,
        preservePlayback: @MainActor (String) -> Bool) async -> String? {
        // Negative current-owner work does not require a positive content lease.
        let activities = Activity<DJConnectSessionLiveActivityAttributes>.activities
        var retained = false
        for activity in activities {
            guard publication.isCurrent else { return nil }
            if reason == "snapshot_expired", preservePlayback(activity.id) {
                retained = true
                continue
            }
            DJConnectSessionSurfacePresentation.applicationEnded(activity.attributes.presentationID,
                wasDismissed: activity.activityState == .dismissed, activityID: activity.id, in: .standard)
            withdrawPush(activity)
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        if retained { return "Session Live Activity retained; reason=newer_registered_playback" }
        return activities.isEmpty ? nil : "Session Live Activity ended by app; reason=\(reason)"
    }
    static func sync(snapshot: DJConnectSessionSurfaceSnapshot?, presentationID: String?,
                     canStart: Bool, publication: SessionSurfaceNativeCustody.Ticket, endReason: String,
                     preservePlayback: @MainActor (String) -> Bool,
                     nativePushChanged: (@MainActor (DJConnectActivityPushToken?, String) -> Void)? = nil) async -> String? {
        guard publication.isCurrent, !publication.privateFieldsSuppressed else { return nil }
        self.nativePushChanged = nativePushChanged
        let defaults = UserDefaults.standard
        // Retire the old fixed playback-only activity, including after upgrade.
        for old in Activity<TrackInsightLiveActivityAttributes>.activities {
            guard publication.isCurrent else { return nil }
            await old.end(nil, dismissalPolicy: .immediate)
        }
        guard publication.isCurrent else { return nil }
        var activities = Activity<DJConnectSessionLiveActivityAttributes>.activities
        for activity in activities { observe(activity) }
        guard let snapshot, snapshot.isCurrent(at: Date()), publication.canPublish(), let presentationID else {
            return await endCurrentActivities(publication: publication, reason: endReason, preservePlayback: preservePlayback)
        }
        // Existing pre-push instances cannot acquire an ActivityKit update token.
        // Migrate only a still-visible, admitted presentation in foreground;
        // dismissed instances retain the existing user-dismissal fence.
        for activity in activities where canStart && activity.attributes.presentationID == presentationID &&
            (activity.activityState == .active || activity.activityState == .stale) &&
            defaults.string(forKey: pushRequestedKey) != activity.id {
            guard publication.isCurrent else { return nil }
            DJConnectSessionSurfacePresentation.applicationEnded(presentationID,
                wasDismissed: false, activityID: activity.id, in: defaults)
            withdrawPush(activity)
            await activity.end(nil, dismissalPolicy: .immediate)
            guard publication.isCurrent else { return nil }
            activities.removeAll { $0.id == activity.id }
        }
        for activity in activities where activity.attributes.presentationID != presentationID {
            guard publication.isCurrent else { return nil }
            DJConnectSessionSurfacePresentation.applicationEnded(activity.attributes.presentationID,
                wasDismissed: activity.activityState == .dismissed, activityID: activity.id, in: defaults)
            withdrawPush(activity)
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        guard publication.canPublish() else { return await endCurrentActivities(publication: publication, reason: "snapshot_expired", preservePlayback: preservePlayback) }
        let content = ActivityContent(state: snapshot, staleDate: snapshot.expiresAt)
        let matching = activities.filter { $0.attributes.presentationID == presentationID && $0.activityState != .ended && $0.activityState != .dismissed }
        guard matching.count <= 1 else { return nil } // Ambiguous inventory is never first-match adoption.
        if let current = matching.first {
            if !canStart {
                // Background delivery may only update the SDK result retained
                // by this process for the original presentation. Inventory is
                // sufficient for cleanup, but cannot grant positive adoption.
                guard let target = nativeTargets[current.id], target.presentationID == presentationID else { return nil }
                await target.update(content, publication: publication)
                return nil
            }
            guard publication.canPublish() else { return await endCurrentActivities(publication: publication, reason: "snapshot_expired", preservePlayback: preservePlayback) }
            await current.update(content)
        } else if canStart, publication.canStart, ActivityAuthorizationInfo().areActivitiesEnabled,
                  DJConnectSessionSurfacePresentation.canRequest(presentationID,
                    build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown", in: defaults) {
            // Persist only a random local marker. Respect user/OS dismissal
            // across app resumes; do not create an activity on every live tick.
            do {
                let attributes = DJConnectSessionLiveActivityAttributes(presentationID: presentationID)
                let attributesBytes = try JSONEncoder().encode(attributes)
                guard publication.canPublish() else { return await endCurrentActivities(publication: publication, reason: "snapshot_expired", preservePlayback: preservePlayback) }
                guard nativeTargets.hasCapacity, publication.canStart, let capture = publication.dispatchCapture else { return nil }
                let activity = try Activity.request(attributes: attributes,
                                         content: content, pushType: .token)
                let target = NativeTarget(activity: activity, attributes: attributesBytes, custody: publication, capture: capture)
                guard nativeTargets.insert(target, id: activity.id) else { target.retire(); return nil }
                defaults.set(activity.id, forKey: pushRequestedKey)
                DJConnectSessionSurfacePresentation.requested(presentationID,
                    build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown", activityID: activity.id, in: defaults)
                // Establish exact native ownership before consuming an already
                // available token; its stream need not emit that token again.
                observe(activity)
                return "Session Live Activity started; state=\(activity.activityState); count=\(Activity<DJConnectSessionLiveActivityAttributes>.activities.count)"
            } catch {
                let error = error as NSError
                return "Session Live Activity request failed; domain=\(error.domain); code=\(error.code)"
            }
        }
        return nil
    }
}
#endif
