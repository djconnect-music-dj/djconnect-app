import SwiftUI
import DJConnectCore

/// A foreground presentation of Core-owned state. No local defaults or cadence.
@MainActor
struct MusicCanvasView: View {
    @ObservedObject var model: DJConnectAppModel
    let onSnapshot: (DJConnectCanvasSnapshot?, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var snapshot: DJConnectCanvasSnapshot?
    @State private var screenList: ScreenList?
    @State private var loadedScope: String?
    @State private var busy = false
    @State private var refreshing = false
    @State private var readID = UUID()
    @State private var operationID: UUID?
    @State private var artworkRequestTargetID: String?
    @State private var shownArtworkPreviewRevision: String?
    @State private var notice: String?
    @State private var selectedTargetID: String?
    @State private var presentationSettingsExpanded = false
    @State private var openSetting: String?
    @State private var cleanupRemote = false
    @State private var confirmingForget = false
    @State private var allowRemaining = false
    @State private var width = ""
    @State private var height = ""
    @State private var orientation = "portrait"
    @State private var preview: LoadedPreview?

    private struct LoadedPreview {
        let artwork: DJConnectSessionArtworkImage
        let lastConfirmedRevision: String?
    }

    private struct ScreenList {
        let scope: String
        let targets: [DJConnectCanvasTarget]
        let selectedIDs: Set<String>
        let canManageDevices: Bool

        init(_ snapshot: DJConnectCanvasSnapshot, scope: String) {
            self.scope = scope
            targets = snapshot.targets
            selectedIDs = snapshot.preferences.enabled ? Set(snapshot.preferences.selected_targets) : []
            canManageDevices = snapshot.can_manage_devices
        }
    }

    private struct PreviewRequest: Equatable {
        let targetID: String
        let revision: String?
        let artworkRevision: String?
        let lastConfirmedRevision: String?
        let scope: String
    }

    private var selected: DJConnectCanvasTarget? {
        guard loadedScope == scope, canDisplay(scope), let selectedTargetID else { return nil }
        return snapshot?.targets.first { $0.id == selectedTargetID }
    }

    private var previewRequest: PreviewRequest? {
        guard let selected, selected.preview_available, current(scope) else { return nil }
        return PreviewRequest(targetID: selected.id, revision: selected.preview_revision,
                              artworkRevision: selected.artwork_preview_revision,
                              lastConfirmedRevision: selected.last_confirmed_preview_revision, scope: scope)
    }

    private var scope: String {
        Self.scope(for: model, scenePhase: scenePhase)
    }

    static func scope(for model: DJConnectAppModel, scenePhase: ScenePhase) -> String {
        // A native sheet can briefly make its scene inactive. Suspend requests
        // and actions while inactive, preserving the current foreground card.
        [model.musicCanvasPairingScope, model.activeDJSession?.id ?? "",
         scenePhase == .background ? "background" : "foreground"].joined(separator: "|")
    }
    private func text(_ key: String) -> String {
        DJConnectLocalization.localized(key: "ui.canvas." + key, language: model.language)
    }
    private func canDisplay(_ captured: String) -> Bool {
        captured == scope && scenePhase != .background && model.pairingStatus == .paired &&
            model.activeDJSession != nil && !model.isDemoMode
    }

    private func current(_ captured: String) -> Bool {
        scenePhase == .active && canDisplay(captured)
    }

    var body: some View {
        let loadScope = scope
        let request = previewRequest
        let back: (label: String, action: () -> Void)? = if selectedTargetID != nil {
            (DJConnectLocalization.localized(key: "ui.session.intro.back", language: model.language), returnToScreens)
        } else {
            nil
        }
        DJConnectGlassDialogSurface(
            title: "Music Canvas",
            icon: DJConnectHeroGlyph(systemImage: "photo.artframe"),
            keepsCardMounted: true,
            back: back
        ) {
            VStack(alignment: .leading, spacing: 16) {
                if let selected, let snapshot {
                    targetSettings(selected, snapshot: snapshot).disabled(busy || !current(loadScope))
                } else if selectedTargetID == nil {
                    Text(text("description")).foregroundStyle(.secondary)
                    if let screenList, canDisplay(screenList.scope) {
                        screenChooser(screenList).disabled(busy || snapshot == nil || !current(loadScope))
                    }
                }
                if loadedScope == loadScope, let snapshot, !snapshot.image_generation_available {
                    Text(text("provider_required")).foregroundStyle(.secondary)
                }
                if let notice {
                    Text(notice).foregroundStyle(.secondary).accessibilityIdentifier("canvas-notice")
                    Button(DJConnectLocalization.localized(key: "ui.retry", language: model.language)) {
                        let captured = scope
                        Task { await refresh(captured) }
                    }
                    .djConnectButtonStyle(DJConnectButtonStyle())
                    .disabled(refreshing || busy || !current(loadScope))
                    .accessibilityIdentifier("music-canvas-retry")
                }
                if (selectedTargetID == nil && busy && artworkRequestTargetID == nil) || (refreshing && snapshot == nil && notice == nil) {
                    ProgressView()
                        .frame(maxWidth: .infinity, alignment: .center)
                        .accessibilityLabel(text("working"))
                }
            }
            VStack(spacing: 12) {
                if let selected, let snapshot, snapshot.manual_artwork_refresh == true {
                    let isRequestingArtwork = artworkRequestTargetID == selected.id
                        || selected.artwork_request_pending == true
                        || (selected.preview_available && selected.artwork_preview_revision != nil
                            && selected.artwork_preview_revision != shownArtworkPreviewRevision)
                    Button {
                        perform(snapshot, artworkTargetID: selected.id) { client, id in
                            try await client.requestNewMusicCanvasArtwork(snapshot, targetID: selected.id, operationID: id)
                        }
                    } label: {
                        Label(text("new_artwork"), systemImage: "photo.artframe")
                            .labelStyle(.titleAndIcon)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                            .frame(maxWidth: .infinity)
                            .overlay(alignment: .trailing) {
                                if isRequestingArtwork {
                                    ProgressView()
                                        .controlSize(.small)
                                        .accessibilityHidden(true)
                                }
                            }
                    }
                    .djConnectButtonStyle(DJConnectButtonStyle(expands: true))
                    .controlSize(.large)
                    .disabled(busy || !current(loadScope) || isRequestingArtwork || !snapshot.image_generation_available || selected.can_request_artwork != true)
                    .accessibilityValue(isRequestingArtwork ? text("working") : "")
                    .accessibilityIdentifier("music-canvas-new-artwork")
                }
                Button(text("done")) { dismiss() }
                    .djConnectButtonStyle(DJConnectButtonStyle(emphasis: .primary, expands: true))
                    .controlSize(.large)
                    .accessibilityIdentifier("music-canvas-done")
            }
        }
        .accessibilityIdentifier(selectedTargetID == nil ? "music-canvas-popup" : "music-canvas-settings-page")
        .task(id: request) { await loadPreview(request) }
        .task {
            // Keep one refresh loop for the sheet. Replacing a transport or
            // history projection must not turn its responses into new reads.
            while !Task.isCancelled {
                let captured = scope
                updateScope(captured)
                if current(captured) { await refresh(captured) }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onChange(of: loadScope) { _, value in updateScope(value) }
        .onChange(of: selectedTargetID) { _, _ in
            presentationSettingsExpanded = false
            openSetting = nil
        }
        .onChange(of: presentationSettingsExpanded) { _, expanded in
            if !expanded { openSetting = nil }
        }
    }

    private func updateScope(_ captured: String) {
        guard captured == scope, loadedScope != captured else { return }
        loadedScope = captured
        snapshot = nil; screenList = nil; selectedTargetID = nil; preview = nil
        notice = scenePhase == .active && !current(captured) ? text("not_offered") : nil
        readID = UUID(); operationID = nil; busy = false; refreshing = false
        artworkRequestTargetID = nil; shownArtworkPreviewRevision = nil
    }

    private func returnToScreens() {
        selectedTargetID = nil
        preview = nil
        shownArtworkPreviewRevision = nil
    }

    private func screenChooser(_ screens: ScreenList) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text("choose_screens")).font(.headline).accessibilityAddTraits(.isHeader)
            if screens.targets.isEmpty { Text(text("no_screens")).foregroundStyle(.secondary) }
            ForEach(screens.targets) { target in
                let isSelected = screens.selectedIDs.contains(target.id)
                HStack(spacing: 0) {
                    Button {
                        change {
                            if isSelected {
                                $0.selected_targets.removeAll { $0 == target.id }
                            } else if $0.enabled {
                                $0.selected_targets.append(target.id)
                            } else {
                                $0.selected_targets = [target.id]
                            }
                            $0.enabled = !$0.selected_targets.isEmpty
                        }
                    } label: {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.62))
                            .frame(width: 44)
                            .frame(minHeight: 44, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(text("enabled") + " — " + target.name)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("music-canvas-screen-" + target.id)
                    Button {
                        selectedTargetID = target.id
                        shownArtworkPreviewRevision = nil
                        cleanupRemote = false; allowRemaining = false
                        width = ""; height = ""; orientation = "portrait"; preview = nil
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(target.name).multilineTextAlignment(.leading)
                                Text(status(target.state)).font(.caption).foregroundStyle(.secondary)
                                if target.adapter == "switchbot", needsScreenGeometry(target), !screens.canManageDevices {
                                    Text(text("switchbot_ha_setup")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.forward")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.8))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(
                        DJConnectLocalization.localized(key: "ui.settings", language: model.language) + " — " + target.name
                    )
                    .accessibilityIdentifier("music-canvas-screen-settings-" + target.id)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: false, vertical: true)
                .background(.white.opacity(isSelected ? 0.15 : 0.06), in: RoundedRectangle(cornerRadius: 12))
                .disabled(busy)
            }
        }
    }

    private func settingRow<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            control()
        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
    }

    private func needsScreenGeometry(_ target: DJConnectCanvasTarget) -> Bool {
        target.screen.width == nil || target.screen.height == nil || target.screen.orientation == nil
    }

    private func settingChoice(
        _ key: String, selection: String, choices: [String], labelPrefix: String = "",
        identifier: String? = nil, update: @escaping (String) -> Void
    ) -> some View {
        let isOpen = openSetting == key
        let label = text(key)
        let selectedLabel = text(labelPrefix + selection)
        return VStack(alignment: .leading, spacing: 4) {
            settingRow(label) {
                Button {
                    openSetting = isOpen ? nil : key
                } label: {
                    HStack(spacing: 6) {
                        Text(selectedLabel)
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                        Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityValue(selectedLabel)
                .accessibilityIdentifier(identifier ?? "music-canvas-setting-" + key)
            }
            if isOpen {
                VStack(spacing: 0) {
                    ForEach(choices, id: \.self) { choice in
                        Button {
                            openSetting = nil
                            if choice != selection { update(choice) }
                        } label: {
                            HStack {
                                Text(text(labelPrefix + choice))
                                Spacer(minLength: 8)
                                if choice == selection { Image(systemName: "checkmark").accessibilityHidden(true) }
                            }
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(choice == selection ? .isSelected : [])
                    }
                }
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func matteSetting(_ matte: String, supportsFrameMatching: Bool, update: @escaping @MainActor @Sendable (String) -> Void) -> some View {
        let choices = supportsFrameMatching
            ? DJConnectCanvasPresentation.mattes + [DJConnectCanvasPresentation.frameMatte]
            : DJConnectCanvasPresentation.mattes
        return settingChoice("matte", selection: matte, choices: choices, update: update)
    }

    private func trackTitleSetting(
        _ enabled: Bool, identifier: String, update: @escaping @MainActor @Sendable (Bool) -> Void
    ) -> some View {
        settingRow(text("show_track_title")) {
            Toggle(text("show_track_title"), isOn: Binding(get: { enabled }, set: update))
                .toggleStyle(SwitchToggleStyle(tint: DJConnectGlassAppearance.toggleTint))
                .labelsHidden()
                .accessibilityIdentifier(identifier)
        }
    }

    @ViewBuilder
    private func screenPreview(_ target: DJConnectCanvasTarget, finish: String?) -> some View {
        if target.preview_available {
            let isSwitchBot = target.adapter == "switchbot"
            let screenRatio: CGFloat = if let width = target.screen.width, let height = target.screen.height,
                                 width > 0, height > 0 {
                CGFloat(width) / CGFloat(height)
            } else {
                isSwitchBot ? 3.0 / 4.0 : 16.0 / 9.0
            }
            // Keep the menu anchors steady while an updated preview is being fetched.
            Color.clear
                .aspectRatio(screenRatio, contentMode: .fit)
                .overlay {
                    if let preview, preview.lastConfirmedRevision == target.last_confirmed_preview_revision {
                        MusicCanvasFramedPreview(
                            artwork: preview.artwork,
                            isSwitchBot: isSwitchBot,
                            finish: finish
                        )
                    }
                }
                .accessibilityHidden(true)
            if let revision = target.last_confirmed_preview_revision, preview?.lastConfirmedRevision == revision {
                Text(text("last_confirmed_artwork"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("music-canvas-last-confirmed-artwork")
            }
        }
    }

    private func targetSettings(_ target: DJConnectCanvasTarget, snapshot: DJConnectCanvasSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 4) {
                Text(target.name).font(.headline)
                Text(status(target.state)).font(.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
            screenPreview(target, finish: snapshot.preferences.presentation(for: target).frame_finish)
            if snapshot.preferences.presentation_overrides != nil {
                Button {
                    withAnimation {
                        presentationSettingsExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text(DJConnectLocalization.localized(key: "ui.settings", language: model.language))
                            .font(.headline)
                        Spacer(minLength: 0)
                        Image(systemName: presentationSettingsExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("music-canvas-presentation-settings")

                if presentationSettingsExpanded {
                    presentationSettings(target, snapshot: snapshot)
                }
            }
            if snapshot.can_manage_devices,
               target.state == "canvas_manual_takeover" || target.state == "discovered" || needsScreenGeometry(target) {
                if target.adapter == "switchbot", target.screen.width == nil,
                   target.screen.height == nil, target.screen.orientation == nil {
                    Button(text("switchbot_13_portrait")) {
                        width = "1200"
                        height = "1600"
                        orientation = "portrait"
                    }
                    .djConnectButtonStyle(DJConnectButtonStyle())
                    .accessibilityIdentifier("music-canvas-switchbot-13-portrait")
                }
                if target.screen.width == nil {
                    settingRow(text("width")) {
                        TextField(text("width"), text: $width).labelsHidden().multilineTextAlignment(.trailing)
                            .frame(maxWidth: 110)
                    }
                }
                if target.screen.height == nil {
                    settingRow(text("height")) {
                        TextField(text("height"), text: $height).labelsHidden().multilineTextAlignment(.trailing)
                            .frame(maxWidth: 110)
                    }
                }
                if target.screen.orientation == nil {
                    settingChoice("orientation", selection: orientation, choices: ["portrait", "landscape"]) {
                        orientation = $0
                    }
                }
                Text(text(target.adapter == "samsung" ? "tv_permission" : "screen_setup"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(text("connect")) { setup(target) }
                    .djConnectButtonStyle(DJConnectButtonStyle())
            }
            if snapshot.can_manage_devices {
                if target.shared_profiles > 1 { Text(text("shared_warning")).foregroundStyle(.secondary) }
                if target.remote_cleanup {
                    settingRow(text("cleanup_remote")) {
                        Toggle(text("cleanup_remote"), isOn: $cleanupRemote).labelsHidden()
                    }
                }
                Button(text(allowRemaining || target.forgetting == true ? "forget_anyway" : "forget"), role: .destructive) {
                    confirmingForget = true
                }
            }
        }
        .confirmationDialog(text("forget") + " — " + target.name, isPresented: $confirmingForget, titleVisibility: .visible) {
            Button(text(allowRemaining || target.forgetting == true ? "forget_anyway" : "forget"), role: .destructive) { forget(target) }
            Button(text("cancel"), role: .cancel) {}
        } message: { Text(text("forget_detail")) }
    }

    private func presentationSettings(_ target: DJConnectCanvasTarget, snapshot: DJConnectCanvasSnapshot) -> some View {
        let style = snapshot.preferences.presentation(for: target)
        return VStack(alignment: .leading, spacing: 12) {
            if snapshot.per_screen_composition_and_cadence == true {
                let composition = style.composition ?? snapshot.preferences.composition
                settingChoice("composition", selection: composition, choices: DJConnectCanvasPreferences.compositions) { value in
                    change { $0.updatePresentation(for: target) { $0.composition = value } }
                }
                let cadence = style.cadence ?? snapshot.preferences.cadence_overrides[target.id] ?? snapshot.preferences.cadence
                settingChoice("cadence", selection: cadence, choices: DJConnectCanvasPreferences.cadences,
                              labelPrefix: "cadence.") { value in
                    change { $0.updatePresentation(for: target) { $0.cadence = value } }
                }
            }
            matteSetting(style.matteChoice, supportsFrameMatching: snapshot.frame_matching_matte == true) { value in
                change { $0.updatePresentation(for: target) { $0.selectMatte(value) } }
            }
            if snapshot.frame_matching_matte == true, style.match_frame == true {
                settingChoice("frame_finish", selection: style.frame_finish ?? DJConnectCanvasPresentation.defaultFrameFinish,
                              choices: DJConnectCanvasPresentation.frameFinishes, labelPrefix: "frame_finish.",
                              identifier: "music-canvas-frame-finish-" + target.id) { value in
                    change { $0.updatePresentation(for: target) { $0.frame_finish = value } }
                }
            }
            if snapshot.per_screen_matte_size == true, style.matte != "off" {
                settingChoice("matte_size", selection: style.matte_size ?? "medium",
                              choices: DJConnectCanvasPresentation.matteSizes, labelPrefix: "matte_size.",
                              identifier: "music-canvas-matte-size-" + target.id) { value in
                    change { $0.updatePresentation(for: target) { $0.matte_size = value } }
                }
            }
            trackTitleSetting(style.show_track_title, identifier: "music-canvas-show-track-title-" + target.id) { enabled in
                change { $0.updatePresentation(for: target) { $0.show_track_title = enabled } }
            }
        }
    }

    private func status(_ state: String) -> String {
        let known = ["disabled", "waiting_music", "preparing", "delivering", "displayed", "delivered_unknown",
                     "needs_setup", "discovered", "ready", "busy", "image_provider_required"]
        if known.contains(state) { return text("state." + state) }
        switch state {
        case "canvas_switchbot_album_full", "canvas_switchbot_offline", "canvas_switchbot_cloud_error",
            "canvas_switchbot_access_denied", "canvas_switchbot_rate_limited", "canvas_switchbot_timeout",
            "canvas_switchbot_uploading", "canvas_asset_lease_busy":
            return text("state." + state)
        case "canvas_switchbot_setup_required":
            return text("state.switchbot_setup_required")
        case "canvas_image_provider_required":
            return text("state.image_provider_required")
        default:
            break
        }
        if state == "canvas_image_provider_billing" { return text("provider.billing") }
        if state == "canvas_image_provider_failed" || state == "canvas_image_invalid" {
            return text("provider.unavailable")
        }
        if state == "canvas_alternative_unchanged" { return text("state.alternative_unchanged") }
        if state == "canvas_manual_takeover" { return text("state.waiting_screen") }
        if state == "canvas_public_asset_required" { return text("asset_required") }
        return text("state.unavailable")
    }

    private func refresh(_ captured: String) async {
        guard current(captured), !busy, !refreshing else { return }
        let requestID = UUID()
        readID = requestID; refreshing = true
        defer { if readID == requestID { refreshing = false } }
        do {
            let value = try await model.withHomeAssistantClient(notifiesTransportFailure: false) {
                try await $0.musicCanvas()
            }
            guard current(captured), !Task.isCancelled, readID == requestID else { return }
            if notice != nil { notice = nil }
            guard snapshot != value else { return }
            snapshot = value
            screenList = ScreenList(value, scope: captured)
            onSnapshot(value, captured)
            if let selectedTargetID, !value.targets.contains(where: { $0.id == selectedTargetID }) {
                returnToScreens()
            }
        } catch {
            guard current(captured), !Task.isCancelled, readID == requestID else { return }
            // Keep the chosen page on transient failures while dropping private data and the management grant.
            if (error as? DJConnectCanvasReadFailure) == .notOffered { returnToScreens() }
            snapshot = nil; preview = nil; shownArtworkPreviewRevision = nil
            if !Self.isTransientReadFailure(error) {
                screenList = nil
                onSnapshot(nil, captured)
            }
            notice = text((error as? DJConnectCanvasReadFailure) == .notOffered ? "not_offered" : "unavailable")
            model.recordCanvasReadFailure(error)
        }
    }

    private static func isTransientReadFailure(_ error: Error) -> Bool {
        switch error {
        case DJConnectError.network, DJConnectError.backendUnavailable,
             DJConnectHybridTransportError.unavailable, DJConnectHybridTransportError.capacity,
             DJConnectHybridTransportError.notSent, DJConnectHybridTransportError.deliveryUnknown:
            return true
        case let DJConnectError.server(statusCode, _):
            return statusCode == 429 || (500...599).contains(statusCode)
        default:
            return false
        }
    }

    private func change(_ patch: (inout DJConnectCanvasPreferences) -> Void) {
        guard let snapshot, !busy else { return }
        var prefs = snapshot.preferences
        patch(&prefs)
        prefs.cadence_overrides = prefs.cadence_overrides.filter { prefs.selected_targets.contains($0.key) }
        perform(snapshot) { client, id in try await client.updateMusicCanvas(snapshot, preferences: prefs, operationID: id) }
    }
    private func setup(_ target: DJConnectCanvasTarget) {
        guard let snapshot else { return }
        let screen = DJConnectCanvasScreen(width: target.screen.width == nil ? Int(width) : nil,
            height: target.screen.height == nil ? Int(height) : nil,
            orientation: target.screen.orientation == nil ? orientation : nil)
        perform(snapshot) { client, id in try await client.setupMusicCanvas(snapshot, targetID: target.id, screen: screen, operationID: id) }
    }
    private func forget(_ target: DJConnectCanvasTarget) {
        guard let snapshot else { return }
        let cleanup = cleanupRemote, remaining = allowRemaining || target.forgetting == true
        perform(snapshot) { client, id in try await client.forgetMusicCanvas(snapshot, targetID: target.id,
            cleanupRemote: cleanup, allowRemainingArt: remaining, operationID: id) }
    }
    private func perform(_ before: DJConnectCanvasSnapshot, artworkTargetID: String? = nil,
                         operation: @escaping (DJConnectClient, UUID) async throws -> DJConnectCanvasReceipt) {
        let captured = scope, id = UUID()
        guard current(captured), !busy else { return }
        busy = true; notice = nil
        artworkRequestTargetID = artworkTargetID
        operationID = id
        readID = UUID() // An older read cannot overwrite this pending choice.
        refreshing = false
        Task {
            defer {
                if operationID == id {
                    busy = false
                    operationID = nil
                    artworkRequestTargetID = nil
                }
            }
            guard current(captured), operationID == id else { return }
            var receipt: DJConnectCanvasReceipt?
            do {
                receipt = try await model.withHomeAssistantClient(allowsOperationReplay: false) { try await operation($0, id) }
            } catch {
                if current(captured), operationID == id {
                    receipt = try? await model.withHomeAssistantClient {
                        try await $0.musicCanvasOperation(binding: before.binding, operationID: id)
                    }
                }
            }
            guard canDisplay(captured), operationID == id else { return }
            if receipt?.state == "cleanup_failed" {
                allowRemaining = true; notice = text("cleanup_failed")
            } else if receipt?.state == "unknown" || receipt?.state == "pending" || receipt == nil {
                notice = text("uncertain")
            } else if receipt?.state == "rejected" || receipt?.success == false {
                notice = text("change_failed")
            } else if receipt?.state == "confirmed", receipt?.revision == nil {
                selectedTargetID = nil; preview = nil; shownArtworkPreviewRevision = nil
            }
            busy = false
            await refresh(captured)
        }
    }
    private func loadPreview(_ request: PreviewRequest?) async {
        guard !Task.isCancelled, previewRequest == request, scenePhase == .active else { return }
        guard let request else { preview = nil; return }
        let hasStableRevision = request.revision != nil || request.lastConfirmedRevision != nil
        while !Task.isCancelled, previewRequest == request {
            let expectedRevision = request.artworkRevision == shownArtworkPreviewRevision ? nil : request.artworkRevision
            do {
                let bytes = try await model.withHomeAssistantClient(notifiesTransportFailure: false) {
                    try await $0.musicCanvasPreview(targetID: request.targetID, artworkRevision: expectedRevision,
                                                    lastConfirmedRevision: request.lastConfirmedRevision)
                }
                guard !Task.isCancelled, previewRequest == request else { return }
                preview = LoadedPreview(artwork: bytes, lastConfirmedRevision: request.lastConfirmedRevision)
                if let expectedRevision {
                    shownArtworkPreviewRevision = expectedRevision
                    await refresh(request.scope)
                }
                if hasStableRevision { return }
            } catch {
                guard !Task.isCancelled, previewRequest == request else { return }
                if expectedRevision == nil && selected?.artwork_request_pending != true { preview = nil }
            }
            let pendingArtwork = selected?.artwork_request_pending == true || expectedRevision != nil
            try? await Task.sleep(for: .seconds(pendingArtwork || hasStableRevision ? 5 : 15))
        }
    }
}

/// Represents the physical bezel around the preview. The artwork already contains its passe-partout.
private struct MusicCanvasFramedPreview: View {
    let artwork: DJConnectSessionArtworkImage
    let isSwitchBot: Bool
    let finish: String?

    private var railWidth: CGFloat { isSwitchBot ? 10 : 7 }
    private var material: UInt32 {
        if isSwitchBot { return 0x362b23 }
        switch finish {
        case "white": return 0xf4f2ed
        case "walnut": return 0x584034
        case "sand_gold": return 0xc9af86
        case "terracotta": return 0xa8614d
        default: return 0xc0ac91
        }
    }

    var body: some View {
        Image(decorative: artwork.image, scale: 1)
            .resizable()
            .scaledToFit()
            .padding(railWidth)
            .background {
                Canvas { context, size in
                    drawFrame(context, size: size)
                }
            }
            .shadow(color: .black.opacity(0.35), radius: 5, x: 1, y: 3)
            .accessibilityHidden(true)
    }

    private func drawFrame(_ context: GraphicsContext, size: CGSize) {
        let edge = CGRect(origin: .zero, size: size)
        let opening = edge.insetBy(dx: railWidth, dy: railWidth)
        let outside = corners(of: edge)
        let inside = corners(of: opening)
        let light = [0.13, -0.05, -0.20, 0.04]

        for side in outside.indices {
            let next = (side + 1) % outside.count
            let rail = Path { path in
                path.move(to: outside[side])
                path.addLine(to: outside[next])
                path.addLine(to: inside[next])
                path.addLine(to: inside[side])
                path.closeSubpath()
            }
            let outer = midpoint(outside[side], outside[next])
            let inner = midpoint(inside[side], inside[next])
            let face = light[side]
            context.fill(rail, with: .linearGradient(
                Gradient(stops: [
                    .init(color: shade(face - 0.10), location: 0),
                    .init(color: shade(face + 0.10), location: 0.20),
                    .init(color: shade(face), location: 0.64),
                    .init(color: shade(face - 0.29), location: 1),
                ]), startPoint: outer, endPoint: inner
            ))
        }

        let seams = Path { path in
            for side in outside.indices {
                path.move(to: outside[side])
                path.addLine(to: inside[side])
            }
        }
        context.stroke(seams, with: .color(.black.opacity(0.24)), lineWidth: 0.5)
        context.stroke(Path(opening.insetBy(dx: -0.5, dy: -0.5)),
                       with: .color(.black.opacity(0.45)), lineWidth: 1)
    }

    private func corners(of rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
    }

    private func midpoint(_ first: CGPoint, _ second: CGPoint) -> CGPoint {
        CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
    }

    private func shade(_ amount: Double) -> Color {
        func channel(_ shift: Int) -> Double {
            let value = Double((material >> shift) & 0xff) / 255
            return amount < 0 ? value * (1 + amount) : value + (1 - value) * amount
        }
        return Color(red: channel(16), green: channel(8), blue: channel(0))
    }
}

/// Uses the feedback popup's glass surface for the heading, controls and actions.
@MainActor struct DJConnectGlassDialogSurface<Icon: View, Content: View>: View {
    let title: String
    let icon: Icon
    var keepsCardMounted = false
    var showsLaunchBanner = false
    var back: (label: String, action: () -> Void)? = nil
    @ViewBuilder var content: () -> Content

    private var card: some View {
        VStack(spacing: 16) {
            icon
            Text(title)
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .djSessionFrostedSurface()
        .overlay(alignment: .topLeading) {
            if let back {
                Button(action: back.action) {
                    Image(systemName: "chevron.backward")
                }
                .djConnectButtonStyle(DJConnectButtonStyle(shape: .icon))
                .accessibilityLabel(back.label)
                .accessibilityIdentifier("music-canvas-back")
                .padding(12)
            }
        }
    }

    private var dialogContent: some View {
        VStack(spacing: djConnectCardSpacing) {
            if showsLaunchBanner {
                DJConnectLaunchBanner()
            }
            card
        }
        .padding(28)
    }

    var body: some View {
        ZStack {
            DJConnectCanvasBackground()
            if keepsCardMounted {
                // Replacing the card when a preview changes its height also replaces an open menu.
                ScrollView { dialogContent }
                    .defaultScrollAnchor(.center, for: .alignment)
                    .scrollBounceBehavior(.basedOnSize)
            } else {
                ViewThatFits(in: .vertical) {
                    dialogContent.fixedSize(horizontal: false, vertical: true)
                    ScrollView { dialogContent }.scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .frame(minWidth: djConnectDialogMinimumWidth, idealWidth: 520, maxWidth: 620)
        .presentationBackground { DJConnectCanvasBackground() }
    }
}
