import SwiftUI
import WidgetKit
import ImageIO
import DJConnectCore
#if os(macOS)
import Security
#endif
#if os(iOS) && canImport(ActivityKit)
import ActivityKit
#endif

private let sessionURL = URL(string: "djconnect://dj-session")!
private func text(_ key: String) -> String { DJConnectLocalization.localized(key: key) }
private var privateSurfaceFieldsSuppressed: Bool {
    UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier)
        .map { DJConnectSessionSurfaceSnapshot.privateCacheFallbackSuppressed(in: $0) } ?? false
}
#if os(iOS) && canImport(ActivityKit)
private func activityTheme(_ snapshot: DJConnectSessionSurfaceSnapshot, stale: Bool,
                           presentationID: String) -> DJConnectSessionMoodTheme {
    let now = Date()
    if snapshot.directActivityPlayback != nil {
        return permittedDirectActivityPlayback(snapshot, presentationID: presentationID,
                                                stale: stale, at: now)?.1.mood ?? .brand
    }
    return privateSurfaceFieldsSuppressed || snapshot.playbackObservation != nil || stale ? .brand : snapshot.renderingTheme(at: now)
}
#endif

private extension DJConnectSessionMoodTheme {
    var colors: [Color] {
        colorValues.map { value in
            Color(red: Double((value >> 16) & 255) / 255,
                  green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
        }
    }
    var accent: Color { colors[1] }
    var darkTint: Color {
        let value = colorValues[0]
        return Color(red: Double((value >> 16) & 255) / 255 * 0.22,
                     green: Double((value >> 8) & 255) / 255 * 0.22,
                     blue: Double(value & 255) / 255 * 0.22)
    }
}
/// The same vector identity as the app, using only the admitted surface palette.
/// No capture, pending-request or speech activity is inferred in an extension.
private struct SessionSurfaceAvatar: View {
    let theme: DJConnectSessionMoodTheme
    let side: CGFloat
    var body: some View {
        DJPersonaAvatarView(confirmedMood: theme.rawValue,
                            language: DJConnectLocalization.defaultDisplayLanguageCode())
            .frame(width: side, height: side)
    }
}

private struct SessionMoodBackground: View {
    let theme: DJConnectSessionMoodTheme
    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.04, blue: 0.12)
            LinearGradient(colors: theme.colors.map { $0.opacity(0.34) },
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

/// One short transition on a real track/palette update. No timeline, timer or
/// repeated animation; stale/Always-On/Reduce Motion remain immediately static.
private struct SessionSurfaceBackground: View {
    let theme: DJConnectSessionMoodTheme
    let trackID: String?
    var artworkOpacity = 1.0
    var permitsTransition = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var luminanceReduced
    private struct Update: Hashable { let theme: DJConnectSessionMoodTheme; let trackID: String? }
    private var animates: Bool { permitsTransition && !reduceMotion && !luminanceReduced }
    var body: some View {
        ZStack {
            SessionMoodBackground(theme: theme)
                .overlay { SessionWidgetVibeScapeArtwork(colors: theme.colors).opacity(artworkOpacity) }
                .id(Update(theme: theme, trackID: trackID))
                .transition(animates ? .opacity.combined(with: .scale(scale: 0.985)) : .identity)
        }
        .animation(animates ? .easeInOut(duration: 0.75) : nil, value: Update(theme: theme, trackID: trackID))
    }
}

struct DJConnectSessionWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: DJConnectSessionSurfaceSnapshot?
    var isActive: Bool { snapshot?.isCurrent(at: date) == true }
    var palette: DJConnectWidgetPaletteSnapshot? = nil
    var rich: DJConnectPassiveSurfaceCache? = nil
    var demoMode = false
    var demo: DJConnectDemoWidgetSnapshot? = nil
    var isRefreshing = false
    var theme: DJConnectSessionMoodTheme { isActive ? (snapshot?.renderingTheme(at: date) ?? .brand) : (palette?.renderingTheme(at: date) ?? .brand) }
}

struct DJConnectSessionWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> DJConnectSessionWidgetEntry {
        .init(date: Date(), snapshot: nil)
    }
    func getSnapshot(in context: Context, completion: @escaping (DJConnectSessionWidgetEntry) -> Void) {
        completion(current())
    }
    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<DJConnectSessionWidgetEntry>) -> Void) {
        guard !context.isPreview else { completion(timeline(current())); return }
        Task { @MainActor in
            let online = await DJConnectWidgetOnlineRead.read()
            let entry: DJConnectSessionWidgetEntry
            switch online {
            case .unavailable: entry = current()
            case .widget(let cache): entry = .init(date: Date(), snapshot: nil, rich: cache)
            case .temporarilyUnavailable: entry = .init(date: Date(), snapshot: nil, isRefreshing: true)
            case .unconfirmed, .watch: entry = .init(date: Date(), snapshot: nil)
            }
            completion(timeline(entry, refresh: online.refreshDate(at: entry.date)))
        }
    }
    private func timeline(_ entry: DJConnectSessionWidgetEntry, refresh: Date? = nil) -> Timeline<DJConnectSessionWidgetEntry> {
        var entries = [entry]
        let deadlines: [Date] = entry.snapshot?.playbackObservation != nil ? [] :
            Set([entry.snapshot?.expiresAt, entry.palette?.expiresAt, entry.demo?.expiresAt].compactMap { $0 } + (entry.rich?.projection.deadlines ?? [])).sorted()
        for expiry in deadlines where expiry > entry.date {
            entries.append(.init(date: expiry, snapshot: entry.snapshot, palette: entry.palette, rich: entry.rich,
                                 demoMode: entry.demoMode, demo: entry.demo, isRefreshing: entry.isRefreshing))
        }
        return Timeline(entries: entries, policy: .after(refresh ?? deadlines.first ?? Date().addingTimeInterval(15 * 60)))
    }
    private func current() -> DJConnectSessionWidgetEntry {
        let now = Date()
        let shared = UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier)
        if let shared, shared.bool(forKey: DJConnectDemoWidgetSnapshot.enabledKey) {
            return .init(date: now, snapshot: nil, demoMode: true,
                         demo: DJConnectDemoWidgetSnapshot.load(from: shared, at: now))
        }
        let snapshot = shared.flatMap { DJConnectSessionSurfaceSnapshot.load(from: $0, at: now) }
        if snapshot?.playbackObservation != nil || shared.map({ DJConnectSessionSurfaceSnapshot.privateCacheFallbackSuppressed(in: $0) }) == true {
            return .init(date: now, snapshot: snapshot) // Never read old private caches/palette as fallback.
        }
        let palette = shared.flatMap { DJConnectWidgetPaletteSnapshot.load(from: $0, at: now) }
        let rich = shared.flatMap { DJConnectPassiveSurfaceCache.load(surface: .widget, from: $0, at: now) }
            .flatMap { $0.projection.schema_version == 4 ? $0 : nil }
        return .init(date: now, snapshot: snapshot, palette: palette, rich: rich)
    }
}

/// One rendering model for every configured size and all migrated kinds.
/// Rich content is intentionally absent until passive-surface grants exist.
struct DJConnectSessionSurfaceView: View {
    let isActive: Bool
    var compact = false
    var theme: DJConnectSessionMoodTheme = .brand
    var body: some View {
        let status = text(isActive ? "surface.session.active" : "surface.session.open")
        Group {
            if compact {
                VStack(alignment: .leading, spacing: 8) {
                    SessionSurfaceAvatar(theme: theme, side: 40)
                    Text(status).font(.headline).lineLimit(3).minimumScaleFactor(0.8)
                }
            } else {
                HStack(spacing: 10) {
                    SessionSurfaceAvatar(theme: theme, side: 48)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("DJConnect").font(.caption.weight(.semibold))
                        Text(status)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(2).minimumScaleFactor(0.8)
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct SessionWidgetBrandFallback: View {
    let theme: DJConnectSessionMoodTheme
    let compact: Bool
    var isRefreshing = false

    private var brandText: some View {
        VStack(alignment: compact ? .center : .leading, spacing: 3) {
            Text("DJConnect").font(.headline)
            Text(text(isRefreshing ? "ui.refresh.loading" : "brand.tagline"))
                .font(.caption)
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(2)
                .minimumScaleFactor(0.8)
        }
        .multilineTextAlignment(compact ? .center : .leading)
    }

    var body: some View {
        Group {
            if compact {
                VStack(spacing: 5) {
                    SessionSurfaceAvatar(theme: theme, side: 44).accessibilityHidden(true)
                    brandText
                }
            } else {
                HStack(spacing: 12) {
                    SessionSurfaceAvatar(theme: theme, side: 52).accessibilityHidden(true)
                    brandText
                }
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: compact ? .center : .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct DJConnectSessionWidgetView: View {
    let entry: DJConnectSessionWidgetEntry
    @Environment(\.widgetFamily) private var family
    var body: some View {
        let now = max(entry.date, Date())
        let privateSuppressed = privateSurfaceFieldsSuppressed || entry.snapshot?.playbackObservation != nil
        let rich = !privateSuppressed ? entry.rich.flatMap { $0.isCurrent(at: now) ? $0 : nil } : nil
        let demo = entry.demo.flatMap { $0.isCurrent(at: now) ? $0 : nil }
        let theme = entry.demoMode ? (demo?.theme ?? .brand) : privateSuppressed ? DJConnectSessionMoodTheme.brand : DJConnectSessionSurfaceSnapshot.widgetTheme(confirmedSession: entry.snapshot,
            passiveMood: rich?.projection.mood.value, fallback: entry.theme, at: now)
        Group {
            if entry.demoMode {
                if let demo, let track = demo.track {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            SessionSurfaceAvatar(theme: theme, side: 28)
                            Text("DJConnect").font(.caption.weight(.semibold))
                            Spacer(minLength: 0)
                            Image(systemName: demo.isPlaying ? "play.fill" : "pause.fill").font(.caption)
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 12) {
                            ZStack {
                                Circle().fill(.black.opacity(0.8))
                                Circle().stroke(.white.opacity(0.15), lineWidth: 1).padding(5)
                                Circle().fill(theme.accent).padding(16)
                                Circle().fill(.black).frame(width: 5, height: 5)
                            }.frame(width: family == .systemSmall ? 38 : 64, height: family == .systemSmall ? 38 : 64)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(track).font(.headline).lineLimit(2)
                                if let artist = demo.artist { Text(artist).font(.subheadline).foregroundStyle(.white.opacity(0.8)).lineLimit(2) }
                                if family != .systemSmall, let album = demo.album { Text(album).font(.caption).foregroundStyle(.white.opacity(0.65)).lineLimit(1) }
                            }
                        }
                        Spacer(minLength: 0)
                    }.foregroundStyle(.white)
                } else {
                    SessionWidgetBrandFallback(theme: theme, compact: family == .systemSmall)
                }
            } else if let observation = entry.snapshot?.playbackObservation {
                DJConnectSessionPlaybackObservationView(observation: observation, compact: family == .systemSmall)
            } else if let rich {
                PassiveSessionContentView(contribution: rich.projection.currentWidgetContribution(at: now),
                    playback: rich.projection.currentPlayback(at: now), cache: rich,
                    compact: family == .systemSmall, large: family == .systemLarge,
                    showsWidgetBrandFallback: true, theme: theme, date: now)
            } else {
                SessionWidgetBrandFallback(theme: theme, compact: family == .systemSmall, isRefreshing: entry.isRefreshing)
            }
        }
        .containerBackground(for: .widget) {
            SessionSurfaceBackground(theme: theme, trackID: rich?.projection.currentPlayback(at: now)?.item_id,
                                     permitsTransition: !privateSuppressed && (entry.snapshot?.isCurrent(at: now) == true || rich != nil))
        }
        .widgetURL(sessionURL)
    }
}

@MainActor
private func sessionConfiguration(kind: String) -> some WidgetConfiguration {
    let configuration = StaticConfiguration(kind: kind, provider: DJConnectSessionWidgetProvider()) {
        DJConnectSessionWidgetView(entry: $0)
    }
    .configurationDisplayName(text("ui.session.title"))
    .description(text("surface.session.description"))
    .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    return configuration.pushHandler(DJConnectSessionWidgetPushHandler.self)
}

struct DJConnectSessionWidgetPushHandler: WidgetPushHandler {
    func pushTokenDidChange(_ pushInfo: WidgetPushInfo, widgets: [WidgetInfo]) {
        guard !DJConnectLocalization.isQualificationProcess,
              let bundleID = Bundle.main.bundleIdentifier,
              let shared = UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier) else { return }
        let value = DJConnectWidgetPushToken(token: pushInfo.token, extensionBundleID: bundleID,
                                            widgetKinds: widgets.map(\.kind), signedEnvironment: Self.signedEnvironment)
        // Never send this token through ordinary app/Ask DJ registration.
        // Core must negotiate its widget delivery/background-read contract first.
        try? DJConnectWidgetPushToken.replace(value, in: shared)
    }

    private static var signedEnvironment: DJConnectPushEnvironment? {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return nil }
        let entitlement = SecTaskCopyValueForEntitlement(task, "com.apple.developer.aps-environment" as CFString, nil) as? String
        return DJConnectPushEnvironment(signedAppleEnvironment: entitlement)
        #elseif os(iOS)
        return DJConnectPushEnvironment(signedAppleEnvironment: DJConnectPushEnvironment.internalSigningEnvironment)
        #else
        return nil
        #endif
    }
}

struct DJConnectSessionWidget: Widget {
    var body: some WidgetConfiguration { sessionConfiguration(kind: DJConnectSessionSurfaceSnapshot.widgetKind) }
}
private struct ActivityPlaybackTimeRow: View {
    let elapsed: Text
    let duration: String

    var body: some View {
        HStack(spacing: 8) {
            elapsed.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text("/ " + duration).lineLimit(1).fixedSize(horizontal: true, vertical: false)
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.white.opacity(0.7))
    }
}

private struct ActivityScrollingTrackTitle: View {
    let title: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isLuminanceReduced) private var luminanceReduced
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var availableWidth: CGFloat = 0
    @State private var textWidth: CGFloat = 0
    @State private var startedAt = Date.now

    private var overflow: CGFloat { max(0, textWidth - availableWidth) }
    private var canScroll: Bool {
        !reduceMotion && !voiceOver && !dynamicTypeSize.isAccessibilitySize && !luminanceReduced
    }

    var body: some View {
        Group {
            if canScroll && availableWidth > 0 && overflow > 1 {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    let elapsed = timeline.date.timeIntervalSince(startedAt)
                    if timeline.cadence == .live && elapsed > 0.1 {
                        Text(title)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .offset(x: scrollOffset(at: elapsed))
                            .frame(width: availableWidth, alignment: .leading)
                            .clipped()
                    } else {
                        wrappedTitle
                    }
                }
            } else {
                wrappedTitle
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .background(alignment: .leading) {
            if canScroll {
                Text(title)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .onChange(of: title) { startedAt = .now }
        .onChange(of: overflow) { startedAt = .now }
        .onChange(of: canScroll) { startedAt = .now }
    }

    private var wrappedTitle: some View {
        Text(title)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func scrollOffset(at elapsed: TimeInterval) -> CGFloat {
        let speed: CGFloat = 24
        let pause: TimeInterval = 1.4
        let leg = pause + TimeInterval(overflow / speed)
        let phase = elapsed.truncatingRemainder(dividingBy: 2 * leg)
        let distance = phase < leg
            ? CGFloat(max(0, phase - pause)) * speed
            : overflow - CGFloat(max(0, phase - leg - pause)) * speed
        return layoutDirection == .leftToRight ? -distance : distance
    }
}

#if os(iOS) && canImport(ActivityKit)
struct DJConnectSessionActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DJConnectSessionLiveActivityAttributes.self) { context in
            SessionActivityPresentation(snapshot: context.state, stale: context.isStale, presentationID: context.attributes.presentationID)
                .activityBackgroundTint(activityTheme(context.state, stale: context.isStale, presentationID: context.attributes.presentationID).darkTint)
                .activitySystemActionForegroundColor(.white)
                .widgetURL(sessionURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        SessionSurfaceAvatar(theme: activityTheme(context.state, stale: context.isStale, presentationID: context.attributes.presentationID), side: 28)
                        Text("DJConnect")
                            .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(alignment: .bottom, spacing: 12) {
                        let updated = context.state.neutralActivityFreshness(at: Date(), systemStale: context.isStale)
                        if let updated {
                            NeutralActivityFreshnessView(updated: updated)
                        } else {
                            PassiveActivityBody(snapshot: context.state, stale: context.isStale,
                                                presentationID: context.attributes.presentationID, showsSpotifyCredit: false,
                                                showsHeader: false, scrollsTrackTitle: true)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !privateSurfaceFieldsSuppressed, context.state.playbackObservation == nil, context.state.directActivityPlayback == nil, updated == nil,
                           !context.isStale, context.state.isCurrent(at: Date()) {
                            Button(intent: DJConnectSessionNextTrackIntent(presentationID: context.attributes.presentationID)) {
                                Image(systemName: "forward.end.fill")
                                    .font(.title3.weight(.semibold)).foregroundStyle(.white)
                                    .frame(width: 44, height: 44)
                                    .background(.white.opacity(0.14), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(text("ui.next.track"))
                            .accessibilityIdentifier("session-island-next-track")
                        }
                    }
                    .padding(.horizontal, 12).padding(.bottom, 8)
                }
            } compactLeading: {
                ActivityArtworkIdentity(snapshot: context.state, stale: context.isStale, side: 22, presentationID: context.attributes.presentationID)
            } compactTrailing: {
                if context.state.neutralActivityFreshness(at: Date(), systemStale: context.isStale) != nil {
                    Image(systemName: "clock").foregroundStyle(.white)
                        .accessibilityLabel(text("ui.surface.push.activity_status_updated"))
                } else if let (_, playback) = permittedDirectActivityPlayback(context.state,
                    presentationID: context.attributes.presentationID, stale: context.isStale, at: Date()) {
                    Image(systemName: playback.isPlaying ? "play.fill" : "pause.fill")
                        .foregroundStyle(.white).privacySensitive()
                } else {
                    Image(systemName: context.state.playbackObservation?.playbackState.symbolName ??
                          (context.isStale ? "arrow.up.forward" : "music.note")).foregroundStyle(.white)
                }
            } minimal: {
                ActivityArtworkIdentity(snapshot: context.state, stale: context.isStale, side: 20, presentationID: context.attributes.presentationID)
            }
            .widgetURL(sessionURL)
            .keylineTint(activityTheme(context.state, stale: context.isStale, presentationID: context.attributes.presentationID).accent)
        }
        .supplementalActivityFamilies([.small, .medium])
    }
}

/// Reuse only the exact live-activity observation and its own admitted pixels.
private func currentActivityCache(_ snapshot: DJConnectSessionSurfaceSnapshot, at now: Date) -> DJConnectPassiveSurfaceCache? {
    guard !privateSurfaceFieldsSuppressed, snapshot.isCurrent(at: now), let rich = snapshot.rich,
          rich.directFrameID == nil, rich.isCurrent(at: now) else { return nil }
    return UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier)
        .flatMap { DJConnectPassiveSurfaceCache.load(surface: .liveActivity, from: $0, at: now) }
        .flatMap { cache in activityCacheMatches(cache, observation: rich) ? cache : nil }
}
private func currentDirectActivityArtwork(_ snapshot: DJConnectSessionSurfaceSnapshot, at now: Date)
    -> (DJConnectDirectActivityArtworkCache, DJConnectPassiveActivityContent)? {
    guard !privateSurfaceFieldsSuppressed, snapshot.isCurrent(at: now), let rich = snapshot.rich,
          rich.directFrameID != nil, rich.isCurrent(at: now),
          let cache = DJConnectDirectActivityArtworkCache.load(for: rich) else { return nil }
    return (cache, rich)
}
private func activityCacheMatches(_ cache: DJConnectPassiveSurfaceCache, observation rich: DJConnectPassiveActivityContent) -> Bool {
    cache.projection.binding_id == rich.bindingID && cache.projection.generation == rich.generation &&
        cache.projection.delivery_sequence == rich.sequence &&
        (cache.projection.contribution == rich.contribution ||
            (rich.foregroundProjectionVersion == 3 && cache.projection.schema_version == 3 &&
             rich.nowPlaying != nil && rich.contribution == nil)) &&
        cache.projection.now_playing == rich.nowPlaying
}
private func localPlaybackImage(_ frame: DJConnectDirectActivityPlayback, presentationID: String,
                                at now: Date, stale: Bool, side: CGFloat) -> CGImage? {
    guard !privateSurfaceFieldsSuppressed, !stale,
          let shared = UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier),
          frame.presentationID == presentationID else { return nil }
    if let image = DJConnectActivityPlaybackCover.image(for: frame, in: shared, at: now) {
        return decodeSurfaceCover(image, side: side)
    }
    guard let cache = DJConnectPassiveSurfaceCache.load(surface: .liveActivity, from: shared, at: now),
          let bytes = cache.playbackCover(for: frame, presentationID: presentationID,
              permission: DJConnectDirectActivityPlaybackPermission.load(from: shared, at: now),
              snapshot: DJConnectSessionSurfaceSnapshot.load(from: shared, at: now), at: now, stale: stale)
    else { return nil }
    return decodeSurfaceCover(bytes, side: side)
}

private struct ActivityArtworkIdentity: View {
    let snapshot: DJConnectSessionSurfaceSnapshot
    let stale: Bool
    let side: CGFloat
    let presentationID: String
    var body: some View {
        let now = Date()
        if let frame = snapshot.directActivityPlayback,
           let image = localPlaybackImage(frame, presentationID: presentationID, at: now, stale: stale, side: side) {
            Image(decorative: image, scale: 3).resizable().scaledToFit()
                .frame(width: side, height: side).privacySensitive()
        } else if !stale, let (cache, content) = currentDirectActivityArtwork(snapshot, at: now),
           let pixels = cache.cover(slot: "now_playing", for: content,
                                   language: DJConnectLocalization.defaultDisplayLanguageCode(), at: now),
           let image = decodeSurfaceCover(pixels.bytes, side: side) {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
                .frame(width: side, height: side).accessibilityLabel(Text(pixels.label))
        } else if !stale, let cache = currentActivityCache(snapshot, at: now),
           let playback = cache.projection.currentPlayback(at: now),
           cache.projection.currentArtwork(slot: "now_playing", at: now) != nil,
           cache.pixels["now_playing"] != nil {
            PassiveSessionContentView(contribution: nil, playback: playback, cache: cache,
                compact: true, theme: snapshot.renderingTheme(at: now), date: now)
                .frame(width: side, height: side)
        } else {
            SessionSurfaceAvatar(theme: activityTheme(snapshot, stale: stale, presentationID: presentationID), side: side)
        }
    }
}

/// The existing Activity chooses its OS-supplied presentation size. This adds
/// no Activity type, native registration, cache admission or playback command.
private struct NeutralActivityFreshnessView: View {
    let updated: Date
    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(text("ui.surface.push.activity_status_updated")).font(.caption.weight(.semibold))
                Text(updated, style: .time).font(.caption2).monospacedDigit()
            }
        } icon: { Image(systemName: "clock") }
        .foregroundStyle(.white)
        .accessibilityElement(children: .combine)
    }
}

private struct DirectActivityPlaybackView: View {
    @Environment(\.isLuminanceReduced) private var luminanceReduced
    let frame: DJConnectDirectActivityPlayback
    let playback: DJConnectDirectActivityPlayback.Playback
    let now: Date
    var scrollsTrackTitle = false
    var body: some View {
        HStack(spacing: 10) {
            if let image = localPlaybackImage(frame, presentationID: frame.presentationID, at: now, stale: false, side: 40) {
                Image(decorative: image, scale: 3).resizable().scaledToFit()
                    .frame(width: 40, height: 40).privacySensitive()
            } else {
                SessionSurfaceAvatar(theme: .brand, side: 40).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if scrollsTrackTitle {
                        ActivityScrollingTrackTitle(title: playback.title)
                    } else {
                        Text(playback.title).lineLimit(2)
                    }
                }.font(.headline)
                Text(playback.artist).font(.caption).lineLimit(1).foregroundStyle(.white.opacity(0.7))
                if !luminanceReduced, let timer = frame.trackTimer, timer.upperBound > now {
                    ProgressView(timerInterval: timer, countsDown: false).labelsHidden().tint(.white)
                    ActivityPlaybackTimeRow(
                        elapsed: Text(timerInterval: timer, countsDown: false, showsHours: false),
                        duration: elapsed(playback.durationMS)
                    )
                } else {
                    // In reduced luminance the system can render timers at a projected
                    // date. Show the authoritative sample until it allows live updates again.
                    let position = !luminanceReduced && playback.isPlaying ? playback.durationMS : playback.positionMS
                    ProgressView(value: Double(position) / Double(playback.durationMS)).labelsHidden().tint(.white)
                    ActivityPlaybackTimeRow(elapsed: Text(elapsed(position)), duration: elapsed(playback.durationMS))
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(.white)
        .privacySensitive()
    }
    private func elapsed(_ milliseconds: Int64) -> String {
        let seconds = milliseconds / 1000
        return "\(seconds / 60):" + String(format: "%02lld", seconds % 60)
    }
}

private func permittedDirectActivityPlayback(_ snapshot: DJConnectSessionSurfaceSnapshot,
    presentationID: String, stale: Bool, at now: Date)
    -> (DJConnectDirectActivityPlayback, DJConnectDirectActivityPlayback.Playback)? {
    guard !privateSurfaceFieldsSuppressed, let frame = snapshot.directActivityPlayback,
          let shared = UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier),
          let posted = frame.render(for: presentationID,
              permission: DJConnectDirectActivityPlaybackPermission.load(from: shared, at: now),
              at: now, systemStale: stale) else { return nil }
    return (frame, posted)
}

private struct SessionActivityPresentation: View {
    let snapshot: DJConnectSessionSurfaceSnapshot
    let stale: Bool
    let presentationID: String
    @Environment(\.activityFamily) private var family
    var body: some View {
        let now = Date()
        let playback = !privateSurfaceFieldsSuppressed && !stale && snapshot.isCurrent(at: now)
            ? snapshot.rich.flatMap { $0.isCurrent(at: now) ? $0.currentPlayback(at: now) : nil } : nil
        Group {
            if let updated = snapshot.neutralActivityFreshness(at: now, systemStale: stale) {
                NeutralActivityFreshnessView(updated: updated)
            } else if family == .small {
                if snapshot.directActivityPlayback != nil {
                    DJConnectSessionSurfaceView(isActive: false, compact: true, theme: .brand)
                } else if let observation = snapshot.playbackObservation {
                    DJConnectSessionWatchObservationView(observation: observation)
                } else if let playback {
                    HStack(spacing: 8) {
                        ActivityArtworkIdentity(snapshot: snapshot, stale: stale, side: 44, presentationID: presentationID)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(playback.track).font(.headline).foregroundStyle(.white)
                                .lineLimit(2).minimumScaleFactor(0.8)
                            if playback.attribution["mark"] == "spotify",
                               let source = playback.attribution["url"], let url = URL(string: source) {
                                Link(destination: url) {
                                    Image("SpotifyAttribution").resizable().scaledToFit()
                                        .frame(width: 42, height: 13)
                                        .accessibilityLabel("Spotify")
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                } else {
                    HStack(spacing: 8) {
                        SessionSurfaceAvatar(theme: .brand, side: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("DJConnect").font(.caption.weight(.semibold))
                            Text(text("surface.session.open")).font(.caption2).foregroundStyle(.white.opacity(0.8))
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.white)
                }
            } else {
                PassiveActivityBody(snapshot: snapshot, stale: stale, presentationID: presentationID)
            }
        }
        .padding(12)
        .background {
            if family != .small || snapshot.playbackObservation != nil || playback != nil {
                SessionSurfaceBackground(theme: activityTheme(snapshot, stale: stale, presentationID: presentationID),
                    trackID: privateSurfaceFieldsSuppressed ? nil : snapshot.rich?.currentPlayback(at: now)?.item_id,
                    artworkOpacity: 0.75,
                    permitsTransition: !privateSurfaceFieldsSuppressed && !stale && snapshot.isCurrent(at: now))
            }
        }
    }
}
#endif

// Rich content comes only from the separate passive grant, never the foreground
// owner Moment cache. Contribution and current music retain independent slots.
/// Geometry resolves each independent presentation flag once. In particular,
/// compact spacing still applies when a large/activity presentation also exists.
private struct PassiveContentGeometry {
    let spacing: CGFloat
    let headerSide: CGFloat
    let playbackSpacing: CGFloat
    let coverSide: CGFloat

    init(compact: Bool, large: Bool, activity: Bool) {
        spacing = activity || compact ? 6 : 8
        headerSide = activity || compact ? 24 : 36
        playbackSpacing = compact ? 6 : 12
        if activity { coverSide = 64 }
        else if large { coverSide = 104 }
        else if compact { coverSide = 32 }
        else { coverSide = 56 }
    }
}

/// Shared track/album typography preserves the original flag precedence without
/// repeating it for each Text modifier or deriving content from local facts.
private struct PassivePlaybackTypography {
    let titleFont: Font
    let titleLines: Int
    let artistFont: Font
    let artistLines: Int
    let albumLines: Int

    init(compact: Bool, large: Bool, activity: Bool) {
        if activity {
            titleFont = .headline
            titleLines = 1
            artistFont = .subheadline
            albumLines = 1
        } else if large {
            titleFont = .title3
            titleLines = 3
            artistFont = .callout
            albumLines = 2
        } else {
            titleFont = .subheadline
            titleLines = compact ? 1 : 2
            artistFont = .caption
            albumLines = 2
        }
        artistLines = large ? 2 : 1
    }
}

private struct PassiveSessionContentView: View {
    @Environment(\.isLuminanceReduced) private var luminanceReduced
    let contribution: DJConnectPassiveSession.Contribution?
    let playback: DJConnectPassiveSession.NowPlaying?
    let cache: DJConnectPassiveSurfaceCache?
    var compact = false
    var large = false
    var activity = false
    var playbackState: String? = nil
    var showsSpotifyCredit = true
    var showsHeader = true
    var showsWidgetBrandFallback = false
    var theme: DJConnectSessionMoodTheme = .brand
    var researchAttribution: DJConnectDirectResearchAttribution? = nil
    var directArtwork: (DJConnectDirectActivityArtworkCache, DJConnectPassiveActivityContent)? = nil
    var showsDirectContribution = false
    var watchActivity = false
    var scrollsTrackTitle = false
    let date: Date
    private var hasResearchCredit: Bool {
        researchAttribution != nil || contribution?.usage_basis == "public_artist_narration_v1"
    }
    var body: some View {
        Group {
            if activity && hasResearchCredit {
                // All required research credit is visible together or this
                // story is omitted. Never clip a factual sentence/reference
                // to preserve a partial attribution in a small native region.
                ViewThatFits(in: .vertical) {
                    content(artworkSide: nil).fixedSize(horizontal: false, vertical: true)
                    content(artworkSide: nil, suppressContribution: true)
                }
            } else if !activity {
                GeometryReader { geometry in
                    widgetContent(size: geometry.size)
                }
            } else { content(artworkSide: nil) }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: activity ? nil : .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
    }
    /// Reserve the top row for music, then let the contribution use the rest.
    /// Neither a missing cover nor an absent contribution changes the row layout.
    @ViewBuilder private func widgetContent(size: CGSize) -> some View {
        if compact {
            let side = min(size.width, size.height)
            if let cover = decodedCover(slot: "now_playing", side: side - 8) {
                widgetCover(side: side, cover: cover)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let playback {
                // Online WidgetKit reads can authorize track details without artwork pixels.
                VStack(alignment: .leading, spacing: 6) {
                    playbackDetails(playback)
                    credit(playback.attribution)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else if showsWidgetBrandFallback {
                SessionWidgetBrandFallback(theme: theme, compact: true)
            } else {
                SessionSurfaceAvatar(theme: theme, side: side)
            }
        } else if large {
            let half = max(0, (size.height - 12) / 2)
            VStack(alignment: .leading, spacing: 12) {
                widgetTrackRow(size: CGSize(width: size.width, height: half))
                    .frame(height: half)
                if let contribution {
                    widgetContribution(contribution, lines: max(1, Int((half - 24) / 17)))
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let contribution, size.height >= 115 {
            let trackHeight = max(68, size.height * 0.62)
            VStack(alignment: .leading, spacing: 6) {
                widgetTrackRow(size: CGSize(width: size.width, height: trackHeight))
                    .frame(height: trackHeight)
                widgetContribution(contribution, lines: 2)
            }
        } else {
            widgetTrackRow(size: size)
        }
    }
    @ViewBuilder private func widgetContribution(_ contribution: DJConnectPassiveSession.Contribution, lines: Int) -> some View {
        if contribution.usage_basis == "public_artist_narration_v1" {
            ViewThatFits(in: .vertical) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(contribution.text).font(.subheadline)
                    passiveResearchCredit(contribution)
                }.fixedSize(horizontal: false, vertical: true)
                Color.clear
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(contribution.text).font(.subheadline)
                    .lineLimit(lines).truncationMode(.tail)
                    .accessibilityLabel(contribution.text)
                credit(contribution.source_attribution)
            }
        }
    }
    @ViewBuilder private func widgetTrackRow(size: CGSize) -> some View {
        if let playback {
            let side = min(size.height, size.width * 0.36)
            HStack(alignment: .center, spacing: 12) {
                widgetCover(side: side, cover: decodedCover(slot: "now_playing", side: side - 8))
                VStack(alignment: .leading, spacing: 4) {
                    Text(playback.track).font(.headline).lineLimit(2)
                    Text(playback.artist).font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                    if !playback.album.isEmpty {
                        Text(playback.album).font(.caption).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                    }
                    playbackProgress(playback)
                    credit(playback.attribution)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            SessionWidgetBrandFallback(theme: theme, compact: false)
        }
    }
    @ViewBuilder private func playbackProgress(_ playback: DJConnectPassiveSession.NowPlaying) -> some View {
        if let cache, cache.isCurrent(at: date), let progress = playback.progress,
           let fraction = progress.fraction(at: date, playback: playback, state: cache.projection.playback_state),
           let observed = DJConnectHistoryEntry.date(progress.observed_at) {
            let start = observed.addingTimeInterval(-Double(progress.position_ms) / 1000)
            let end = start.addingTimeInterval(Double(progress.duration_ms) / 1000)
            let showsTimer = !luminanceReduced && progress.playback_state == "playing"
            let displayedFraction = luminanceReduced
                ? Double(progress.position_ms) / Double(progress.duration_ms)
                : fraction
            VStack(alignment: .leading, spacing: 2) {
                if showsTimer {
                    ProgressView(timerInterval: start...end, countsDown: false).labelsHidden().tint(.white)
                } else {
                    ProgressView(value: displayedFraction).labelsHidden().tint(.white)
                }
                ActivityPlaybackTimeRow(
                    elapsed: showsTimer
                        ? Text(timerInterval: start...end, countsDown: false, showsHours: false)
                        : Text(progressTime(progress.position_ms)),
                    duration: progressTime(progress.duration_ms)
                )
            }
        }
    }
    private func progressTime(_ milliseconds: Int) -> String {
        let seconds = max(0, milliseconds / 1000)
        return "\(seconds / 60):" + String(format: "%02d", seconds % 60)
    }

    private func widgetCover(side: CGFloat, cover: (image: CGImage, label: String)?) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.ultraThinMaterial)
            if let cover {
                // Fit the entire image inside the rounded card: no source crop.
                Image(cover.image, scale: 3, label: Text(cover.label)).resizable()
                    .widgetAccentedRenderingMode(.fullColor).scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(4)
            } else {
                SessionSurfaceAvatar(theme: theme, side: side * 0.65).accessibilityHidden(true)
            }
        }
        .frame(width: side, height: side)
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.28), lineWidth: 0.7) }
    }

    private func content(artworkSide: CGFloat?, suppressContribution: Bool = false) -> some View {
        let geometry = PassiveContentGeometry(compact: compact, large: large, activity: activity)
        return VStack(alignment: .leading, spacing: geometry.spacing) {
            if showsHeader { sessionHeader(geometry: geometry) }
            if let playback {
                playbackContent(playback, artworkSide: artworkSide, geometry: geometry)
                if !activity || watchActivity || artworkSide != nil || playback.attribution["mark"] != "spotify" {
                    credit(playback.attribution)
                }
            }
            if let contribution, !suppressContribution && (!activity || playback == nil || hasResearchCredit || showsDirectContribution) {
                contributionContent(contribution)
            }
            if (contribution == nil || suppressContribution) && playback == nil {
                Text(text("surface.session.active")).font(.headline)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sessionHeader(geometry: PassiveContentGeometry) -> some View {
        HStack(spacing: 8) {
            SessionSurfaceAvatar(theme: theme, side: geometry.headerSide)
            Text(text("ui.session.title"))
                .font((large ? Font.subheadline : .caption).weight(.semibold)).foregroundStyle(.white.opacity(0.85))
        }
    }

    @ViewBuilder private func playbackContent(_ playback: DJConnectPassiveSession.NowPlaying,
                                              artworkSide: CGFloat?, geometry: PassiveContentGeometry) -> some View {
        if let artworkSide {
            spaciousPlayback(playback, artworkSide: artworkSide)
        } else {
            HStack(alignment: .top, spacing: geometry.playbackSpacing) {
                if directArtwork != nil, let pixels = decodedCover(slot: "now_playing", side: geometry.coverSide) {
                    cover(pixels).frame(width: geometry.coverSide, height: geometry.coverSide)
                } else if cache?.projection.currentArtwork(slot: "now_playing", at: date) != nil {
                    cover(slot: "now_playing").frame(width: geometry.coverSide, height: geometry.coverSide)
                }
                playbackDetails(playback)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func playbackDetails(_ playback: DJConnectPassiveSession.NowPlaying) -> some View {
        let typography = PassivePlaybackTypography(compact: compact, large: large, activity: activity)
        return VStack(alignment: .leading, spacing: 3) {
            if !compact && activity && playbackState != "playing" {
                // This branch is an activity that is not playing; the old
                // now-playing arm was unreachable under these same conditions.
                Text(text(playbackState == "paused" ? "ui.paused" : "ui.playback"))
                    .font(.caption2).foregroundStyle(.white.opacity(0.7))
            }
            if watchActivity {
                ViewThatFits(in: .vertical) {
                    watchTrackText(playback, titleFont: .subheadline, artistFont: .subheadline, lines: 2)
                        .fixedSize(horizontal: false, vertical: true)
                    watchTrackText(playback, titleFont: .caption, artistFont: .caption2, lines: 2)
                        .fixedSize(horizontal: false, vertical: true)
                    watchTrackText(playback, titleFont: .caption, artistFont: .caption2, lines: 1)
                        .minimumScaleFactor(0.75)
                }
            } else {
                Group {
                    if scrollsTrackTitle {
                        ActivityScrollingTrackTitle(title: playback.track)
                    } else {
                        Text(playback.track).lineLimit(typography.titleLines)
                    }
                }.font(typography.titleFont.weight(.semibold))
                Text(playback.artist).font(typography.artistFont).foregroundStyle(.white.opacity(0.85)).lineLimit(typography.artistLines)
            }
            if (large || activity) && !playback.album.isEmpty {
                Text(playback.album).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(typography.albumLines)
            }
            if activity { playbackProgress(playback) }
            if activity, !watchActivity, playback.attribution["mark"] == "spotify" { credit(playback.attribution) }
        }
    }

    @ViewBuilder private func contributionContent(_ contribution: DJConnectPassiveSession.Contribution) -> some View {
        if playback != nil { Divider().overlay(.white.opacity(0.15)) }
        HStack(alignment: .top, spacing: 10) {
            if !compact, directArtwork != nil, let pixels = decodedCover(slot: "contribution", side: 56) {
                cover(pixels).frame(width: 56, height: 56)
            } else if !compact, cache?.projection.currentArtwork(slot: "contribution", at: date) != nil {
                cover(slot: "contribution").frame(width: 56, height: 56)
            }
            Text(contribution.text).font(compact ? .caption : .subheadline.weight(.medium))
                .lineLimit(hasResearchCredit ? nil : large ? 6 : compact && playback != nil ? 2 : 3)
                .accessibilityLabel(contribution.text)
        }
        if let researchAttribution { researchCredit(researchAttribution) }
        else if contribution.usage_basis == "public_artist_narration_v1" { passiveResearchCredit(contribution) }
        else { credit(contribution.source_attribution) }
    }
    private func watchTrackText(_ playback: DJConnectPassiveSession.NowPlaying, titleFont: Font,
                                artistFont: Font, lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(playback.track).font(titleFont.weight(.semibold))
            Text(playback.artist).font(artistFont).foregroundStyle(.white.opacity(0.85))
        }
        .lineLimit(lines)
    }

    private func passiveResearchCredit(_ contribution: DJConnectPassiveSession.Contribution) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array((contribution.sources ?? []).enumerated()), id: \.offset) { _, source in
                Text((source["provider"] ?? "") + " · " + (source["license"] ?? ""))
                if let url = URL(string: source["revision_url"].flatMap { $0.isEmpty ? nil : $0 } ?? source["url"] ?? "") {
                    Link(source["title"] ?? "", destination: url)
                }
            }
            if let license = contribution.expression_license, let url = URL(string: license.url) {
                Link(license.id, destination: url)
            }
            Text(text("surface.research.adapted"))
        }.font(.caption2).foregroundStyle(.white.opacity(0.85))
            .fixedSize(horizontal: false, vertical: true)
    }
    private func researchCredit(_ attribution: DJConnectDirectResearchAttribution) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(attribution.sources.enumerated()), id: \.offset) { _, source in
                VStack(alignment: .leading, spacing: 1) {
                    if let url = URL(string: source.url) {
                        Link(source.provider + " · " + source.license, destination: url)
                    }
                    if let revision = URL(string: source.revision_url.isEmpty ? source.url : source.revision_url) {
                        Link(source.title, destination: revision)
                    }
                }
            }
            if let url = URL(string: attribution.expressionLicense.url) {
                Link(attribution.expressionLicense.id, destination: url)
            }
            Text(text("surface.research.adapted"))
        }
        .font(.caption2).foregroundStyle(.white.opacity(0.85))
        .fixedSize(horizontal: false, vertical: true)
    }
    private func spaciousPlayback(_ playback: DJConnectPassiveSession.NowPlaying, artworkSide: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let cover = decodedCover(slot: "now_playing", side: artworkSide) {
                    Image(cover.image, scale: 3, label: Text(cover.label))
                        .resizable().scaledToFit()
                } else {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(.white.opacity(0.05))
                        .overlay {
                            Image(systemName: "music.note")
                                .font(.system(size: artworkSide * 0.36, weight: .light))
                                .foregroundStyle(.white.opacity(0.30))
                        }
                        .accessibilityHidden(true)
                }
            }
            .frame(width: artworkSide, height: artworkSide)
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 3) {
                Text(playback.track).font(.title2.bold()).lineLimit(2).minimumScaleFactor(0.8)
                Text(playback.artist).font(.body).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                if !playback.album.isEmpty {
                    Text(playback.album).font(.caption).foregroundStyle(.white.opacity(0.70)).lineLimit(1)
                }
            }
        }
    }
    @ViewBuilder private func credit(_ attribution: [String: String]) -> some View {
        if attribution["mark"] == "spotify" {
            if showsSpotifyCredit, let source = attribution["url"], let url = URL(string: source) {
                Link(destination: url) {
                    Image("SpotifyAttribution").resizable().scaledToFit().frame(width: 70, height: 21)
                        .accessibilityLabel("Spotify")
                }
            }
        } else if let provider = attribution["provider"], !provider.isEmpty {
            if let source = attribution["url"], let url = URL(string: source) {
                Link(provider, destination: url).font(.caption2).foregroundStyle(.white.opacity(0.85))
            } else { Text(provider).font(.caption2).foregroundStyle(.white.opacity(0.85)) }
        }
    }
    @ViewBuilder private func cover(slot: String) -> some View {
        if let cover = decodedCover(slot: slot, side: activity ? 64 : large ? 104 : compact ? 32 : 56) {
            self.cover(cover)
        }
    }
    private func cover(_ artwork: (image: CGImage, label: String)) -> some View {
        Image(artwork.image, scale: 3, label: Text(artwork.label))
            .resizable().widgetAccentedRenderingMode(.fullColor).scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(4)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.28), lineWidth: 0.7) }
    }
    private func decodedCover(slot: String, side: CGFloat) -> (image: CGImage, label: String)? {
        if let (cache, content) = directArtwork {
            guard let cover = cache.cover(slot: slot, for: content,
                language: DJConnectLocalization.defaultDisplayLanguageCode(), at: date),
                let image = decodeSurfaceCover(cover.bytes, side: side) else { return nil }
            return (image, cover.label)
        }
        guard let cache, cache.isCurrent(at: date),
              let artwork = cache.projection.currentArtwork(slot: slot, at: date), let data = cache.pixels[slot],
              let image = decodeSurfaceCover(data, side: side) else { return nil }
        return (image, artwork.alt_text[DJConnectLocalization.defaultDisplayLanguageCode()] ?? artwork.alt_text["en"] ?? "")
    }
}

private func decodeSurfaceCover(_ data: Data, side: CGFloat) -> CGImage? {
    guard data.count <= DJConnectPassiveSurfaceCache.maximumImageBytes,
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          CGImageSourceGetCount(source) == 1 else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: Int(side * 3)
    ] as CFDictionary)
}

#if os(iOS) && canImport(ActivityKit)
private struct PassiveActivityBody: View {
    let snapshot: DJConnectSessionSurfaceSnapshot
    let stale: Bool
    let presentationID: String
    var showsSpotifyCredit = true
    var showsHeader = true
    var scrollsTrackTitle = false
    var body: some View {
        let now = Date()
        if snapshot.directActivityPlayback != nil {
            if let (frame, playback) = permittedDirectActivityPlayback(snapshot, presentationID: presentationID,
                                                                      stale: stale, at: now) {
                DirectActivityPlaybackView(frame: frame, playback: playback, now: now,
                                           scrollsTrackTitle: scrollsTrackTitle)
            } else {
                DJConnectSessionSurfaceView(isActive: false, compact: !showsHeader, theme: .brand)
            }
        } else if let observation = snapshot.playbackObservation {
            DJConnectSessionPlaybackObservationView(observation: observation, compact: !showsHeader, showsHeader: showsHeader)
        } else if privateSurfaceFieldsSuppressed {
            DJConnectSessionSurfaceView(isActive: false, compact: !showsHeader, theme: .brand)
        } else if !stale, snapshot.isCurrent(at: now), let rich = snapshot.rich, rich.isCurrent(at: now) {
            let contribution = rich.currentContribution(at: now)
            let playback = rich.currentPlayback(at: now)
            let cache = currentActivityCache(snapshot, at: now)
            PassiveSessionContentView(contribution: contribution, playback: playback, cache: cache,
                                      activity: true, playbackState: playback == nil ? nil : rich.playbackState,
                                      showsSpotifyCredit: showsSpotifyCredit, showsHeader: showsHeader && playback == nil,
                                      theme: snapshot.renderingTheme(at: now), researchAttribution: rich.currentResearchAttribution(at: now),
                                      directArtwork: currentDirectActivityArtwork(snapshot, at: now), showsDirectContribution: rich.directFrameID != nil,
                                      scrollsTrackTitle: scrollsTrackTitle, date: now)
        } else if !showsHeader {
            // The expanded Island already supplies its small leading header.
            // Keep the fallback within its bottom region instead of inserting
            // the full Lock Screen layout (duplicate avatar/title, clipped text).
            Text(text(!stale && snapshot.isCurrent(at: now) ? "surface.session.active" : "surface.session.open.app"))
                .font(.subheadline).foregroundStyle(.white.opacity(0.85))
                .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            DJConnectSessionSurfaceView(isActive: !stale && snapshot.isCurrent(at: now), theme: stale ? .brand : snapshot.renderingTheme(at: now))
        }
    }
}
#endif

// MARK: - Rich presentation preparation
// Pure presentation only: not Codable, not a wire contract, no cache/network
// reads and no production caller. Connect only after Core qualifies passive
// content, artwork and locked-display lifetime/revocation rights.
enum SessionMomentLayoutSize { case small, medium, large, activity, island }

struct SessionMomentLayout<Artwork: View>: View {
    typealias Size = SessionMomentLayoutSize
    let size: Size
    let moment: String
    let track: String
    let artist: String
    let album: String
    let attribution: String
    @ViewBuilder let artwork: () -> Artwork

    private var isSmall: Bool { size == .small }
    private var isLarge: Bool { size == .large }

    var body: some View {
        VStack(alignment: .leading, spacing: isSmall ? 8 : 12) {
            if isSmall {
                artworkTile(side: 46)
                contribution(lines: 3)
            } else {
                HStack(alignment: .top, spacing: 14) {
                    artworkTile(side: isLarge ? 88 : (size == .island ? 40 : 64))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(text("ui.session.title"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        if isLarge {
                            Text(track).font(.headline).lineLimit(2)
                            Text(artist).font(.subheadline).lineLimit(1)
                            Text(album).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                        } else {
                            contribution(lines: size == .medium ? 2 : 3)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if isLarge { contribution(lines: 5) }
                if size == .medium {
                    Text([track, artist, album].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                }
            }
            if !attribution.isEmpty {
                Text(attribution)
                    .font(.caption2).foregroundStyle(.white.opacity(0.65))
                    .lineLimit(isLarge ? 2 : 1)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    private func contribution(lines: Int) -> some View {
        Text(moment).font(isSmall ? .subheadline.weight(.medium) : .headline)
            .lineLimit(lines).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func artworkTile(side: CGFloat) -> some View {
        artwork()
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: side * 0.22, style: .continuous))
            .accessibilityHidden(true)
    }
}

#if DEBUG
// Synthetic visual fixtures only. Never serialized into App Group/ActivityKit.
private struct SessionMomentLayoutPreview: View {
    let size: SessionMomentLayoutSize
    let theme: DJConnectSessionMoodTheme
    var body: some View {
        SessionMomentLayout(size: size, moment: "Een warme baslijn geeft dit nummer ruimte om te ademen.",
                            track: "Nachtlicht", artist: "Voorbeeldartiest", album: "Onderweg",
                            attribution: "Voorbeeldbijdrage · geen live sessie") {
            ZStack {
                LinearGradient(colors: theme.colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                SessionSurfaceAvatar(theme: theme, side: 46)
            }
        }
        .padding(16)
        .background { SessionMoodBackground(theme: theme) }
    }
}

#Preview("Small · Chill") {
    SessionMomentLayoutPreview(size: .small, theme: .chill).frame(width: 170, height: 170)
}
#Preview("Medium · Groove") {
    SessionMomentLayoutPreview(size: .medium, theme: .groove).frame(width: 360, height: 170)
}
#Preview("Large · Party") {
    SessionMomentLayoutPreview(size: .large, theme: .party).frame(width: 360, height: 360)
}
#Preview("Live Activity · Energy") {
    SessionMomentLayoutPreview(size: .activity, theme: .energy).frame(width: 380, height: 170)
}
#Preview("Expanded Island · Brand") {
    SessionMomentLayoutPreview(size: .island, theme: .brand).frame(width: 340, height: 150)
}
#endif

@main
struct DJConnectWidgetsBundle: WidgetBundle {
    var body: some Widget {
        DJConnectSessionWidget()
        #if os(iOS) && canImport(ActivityKit)
        DJConnectSessionActivityWidget()
        #endif
    }
}
