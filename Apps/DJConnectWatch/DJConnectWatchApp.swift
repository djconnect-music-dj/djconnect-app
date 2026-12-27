import AVFoundation
import SwiftUI
import WatchKit
import UserNotifications
import DJConnectCore

@main
struct DJConnectWatchApp: App {
    @WKApplicationDelegateAdaptor(DJConnectWatchApplicationDelegate.self) private var applicationDelegate
    @StateObject private var model = DJConnectWatchApp.makeModel()

    var body: some Scene {
        WindowGroup {
            DJConnectWatchRootView()
                .environmentObject(model)
                .djConnectGlassPreferences()
                .onOpenURL { model.openWatchHome(from: $0) }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
                    guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                          type == AVAudioSession.InterruptionType.began.rawValue else { return }
                    model.interruptWatchQuestionRecording()
                }
                .onAppear {
                    applicationDelegate.model = model
                }
        }
    }

    private static func makeModel() -> DJConnectWatchModel {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--monkey-testing") || arguments.contains(where: { $0.hasPrefix("--screenshot-screen=") }) {
            return DJConnectWatchModel(monkeyTestingMode: true)
        }
        #endif
        return DJConnectWatchModel()
    }
}

struct DJConnectWatchAskDJNotice: Equatable, Sendable {
    let revision: Int
    let clientMessageID: UUID?

    nonisolated init?(_ payload: [AnyHashable: Any]) {
        guard let event = payload["event_type"] as? String,
              event == "ask_dj_response" || event == "ask_dj_confirm",
              payload["open_target"] as? String == "ask_dj",
              let rawRevision = payload["history_revision"] as? String,
              let revision = Int(rawRevision), revision > 0,
              rawRevision == String(revision) else { return nil }
        self.revision = revision
        clientMessageID = (payload["client_message_id"] as? String).flatMap(UUID.init(uuidString:))
    }
}

final class DJConnectWatchApplicationDelegate: NSObject, WKApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: DJConnectWatchModel? {
        didSet {
            guard let model else { return }
            switch pendingRegistration.take() {
            case .token(let token): model.handleRemoteNotificationDeviceToken(token)
            case .failure(let error): model.handleRemoteNotificationRegistrationError(error)
            case nil: break
            }
            if let pendingOpen { model.openWatchMoment(pendingOpen); self.pendingOpen = nil }
            if let pendingAskDJOpen { model.openAskDJFromPush(pendingAskDJOpen); self.pendingAskDJOpen = nil }
            if let pendingPrivateAskDJOpen {
                model.openPrivateAskDJFromPush(pendingPrivateAskDJOpen)
                self.pendingPrivateAskDJOpen = nil
            }
        }
    }
    private var pendingRegistration = DJConnectAPNsStartupRegistration()
    private var pendingOpen: DJConnectWatchMomentOpenIntent?
    private var pendingAskDJOpen: DJConnectWatchAskDJNotice?
    private var pendingPrivateAskDJOpen: DJConnectPrivateAskDJNotice?
    func applicationDidFinishLaunching() { UNUserNotificationCenter.current().delegate = self }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let payload = response.notification.request.content.userInfo
        if let notice = DJConnectPrivateAskDJNotice(notification: payload) {
            await MainActor.run {
                if let model { model.openPrivateAskDJFromPush(notice) }
                else {
                    pendingOpen = nil
                    pendingAskDJOpen = nil
                    pendingPrivateAskDJOpen = notice
                }
            }
            return
        }
        if let notice = DJConnectWatchAskDJNotice(payload) {
            await MainActor.run {
                if let model { model.openAskDJFromPush(notice) }
                else { pendingOpen = nil; pendingPrivateAskDJOpen = nil; pendingAskDJOpen = notice }
            }
            return
        }
        guard let intent = try? DJConnectWatchMomentOpenIntent(notification: payload, retainedHistoryTap: true) else { return }
        await MainActor.run {
            if let model { model.openWatchMoment(intent) }
            else { pendingAskDJOpen = nil; pendingPrivateAskDJOpen = nil; pendingOpen = intent }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let payload = notification.request.content.userInfo
        if payload["event_type"] as? String == "test_push" {
            let settings = await center.notificationSettings()
            return settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
                ? [.banner, .list, .sound] : []
        }
        let settings = await center.notificationSettings()
        let alertsAuthorized = settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
        if let notice = DJConnectPrivateAskDJNotice(notification: payload) {
            let optedIn = await MainActor.run { model?.canPresentForegroundWatchAskDJ == true }
            return alertsAuthorized && optedIn && notice.isPending() ? [.banner, .list] : []
        }
        if let notice = DJConnectWatchAskDJNotice(payload) {
            let optedIn = await MainActor.run { model?.canPresentForegroundWatchAskDJ == true }
            Task { @MainActor [weak self] in await self?.model?.syncAskDJHistoryFromPush(notice) }
            return alertsAuthorized && optedIn ? [.banner, .list] : []
        }
        guard let intent = try? DJConnectWatchMomentOpenIntent(notification: payload)
        else { return [] }
        return await MainActor.run {
            guard let model, model.shouldRefreshForForegroundWatchMoment(intent) else { return [] }
            Task { await model.refreshForegroundSession(force: true) }
            return alertsAuthorized && model.shouldPresentForegroundNativeWatchMoment(intent) ? [.banner, .list] : []
        }
    }

    func didRegisterForRemoteNotifications(withDeviceToken deviceToken: Data) {
        if let model { model.handleRemoteNotificationDeviceToken(deviceToken) }
        else { pendingRegistration.received(deviceToken) }
    }

    func didFailToRegisterForRemoteNotificationsWithError(_ error: Error) {
        if let model { model.handleRemoteNotificationRegistrationError(error) }
        else { pendingRegistration.failed(error) }
    }

    func didReceiveRemoteNotification(
        _ userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (WKBackgroundFetchResult) -> Void
    ) {
        guard let notice = DJConnectWatchAskDJNotice(userInfo) else { completionHandler(.noData); return }
        Task { @MainActor in
            let synced = await model?.syncAskDJHistoryFromPush(notice) ?? false
            completionHandler(synced ? .newData : .noData)
        }
    }
}
