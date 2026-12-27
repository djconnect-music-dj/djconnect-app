import DJConnectCore
import SwiftUI
import WidgetKit
import ImageIO

private struct SessionEntry: TimelineEntry {
    let date: Date
    let destination: DJConnectWatchStackEntry.Destination?
    var playback: DJConnectWatchWidgetCache? = nil
    var isGalleryPreview = false
    var isRefreshing = false
}
private struct SessionProvider: TimelineProvider {
    func placeholder(in context: Context) -> SessionEntry {
        .init(date: Date(), destination: nil, isGalleryPreview: context.isPreview)
    }
    func getSnapshot(in context: Context, completion: @escaping (SessionEntry) -> Void) {
        completion(placeholder(in: context))
    }
    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<SessionEntry>) -> Void) {
        guard !context.isPreview else {
            completion(Timeline(entries: [placeholder(in: context)], policy: .never))
            return
        }
        let now = Date()
        guard context.family == .accessoryRectangular else {
            completion(timeline(at: now, confirmed: confirmedEntry(at: now), cache: nil))
            return
        }
        let store = DJConnectWatchWidgetTimelineStore()
        let snapshot = store?.snapshot(at: now)
        Task { @MainActor in
            let online = await DJConnectWidgetOnlineRead.read()
            let resolved = await Self.resolvePlayback(online: online, retained: DJConnectWatchWidgetRetainedRead.read) {
                guard let snapshot, snapshot.hasBootIdentity,
                      store?.isCurrent(snapshot, at: Date()) == true else { return nil }
                return snapshot.playback
            }
            let receivedAt = Date()
            completion(timeline(at: receivedAt, confirmed: confirmedEntry(at: receivedAt),
                cache: resolved.cache, refresh: resolved.refresh))
        }
    }

    /// A signed read outranks a bounded local projection. Unknown or invalid
    /// signed state must never fall back to older private content.
    @MainActor private static func resolvePlayback(
        online: DJConnectWidgetOnlineRead.Result,
        retained: () async -> DJConnectWatchWidgetRetainedRead.Result,
        local: () -> DJConnectWatchWidgetCache?) async -> (cache: DJConnectWatchWidgetCache?, refresh: DJConnectWidgetOnlineRead.Result) {
        switch online {
        case .watch(let playback) where playback.isCurrent(at: Date()): return (playback, online)
        case .temporarilyUnavailable: return (nil, online)
        case .watch, .unconfirmed, .widget: return (nil, .unconfirmed)
        case .unavailable: break
        }
        switch await retained() {
        case .confirmed(let value) where value.isCurrent: return (value.playback, .watch(value.playback))
        case .temporarilyUnavailable: return (nil, .temporarilyUnavailable)
        case .confirmed, .unconfirmed: return (nil, .unconfirmed)
        case .unavailable: return (local(), .unavailable)
        }
    }

    private func timeline(at now: Date, confirmed: DJConnectWatchStackEntry?,
                          cache: DJConnectWatchWidgetCache?, refresh: DJConnectWidgetOnlineRead.Result = .unavailable) -> Timeline<SessionEntry> {
        let isRefreshing = if case .temporarilyUnavailable = refresh { true } else { false }
        var entries = [SessionEntry(date: now, destination: confirmed?.destination, playback: cache, isRefreshing: isRefreshing)]
        let deadlines = ([confirmed?.expiresAt].compactMap { $0 } + (cache?.projection.deadlines ?? []))
            .filter { $0 > now }
        for deadline in Set(deadlines).sorted() {
            entries.append(.init(date: deadline,
                destination: confirmed.map { deadline < $0.expiresAt ? $0.destination : nil } ?? nil,
                playback: cache.flatMap { $0.isCurrent(at: deadline) ? $0 : nil }, isRefreshing: isRefreshing))
        }
        let nextRead = (deadlines + [refresh.refreshDate(at: now)].compactMap { $0 }).min() ?? now.addingTimeInterval(15 * 60)
        return Timeline(entries: entries, policy: .after(nextRead))
    }
    private func confirmedEntry(at now: Date) -> DJConnectWatchStackEntry? {
        UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier)
            .flatMap { DJConnectWatchStackEntry.load(from: $0, at: now) }
    }
}
private struct SessionComplicationView: View {
    let entry: SessionEntry
    @Environment(\.widgetFamily) private var family
    private var title: String {
        entry.destination == .askDJ ? DJConnectLocalization.localized(key: "watch.v2.widget.ask_dj") : "DJConnect"
    }
    private var subtitle: String {
        if entry.isRefreshing { return DJConnectLocalization.localized(key: "ui.refresh.loading") }
        let key = switch entry.destination {
        case .session: "watch.v2.widget.open_session"
        case .askDJ: "ui.askdj.help.catalogue.title"
        case nil: "widget.open.djconnect"
        }
        return DJConnectLocalization.localized(key: key)
    }
    private var icon: String {
        switch entry.destination {
        case .session: "opticaldisc"
        case .askDJ: "bubble.left"
        case nil: "waveform"
        }
    }
    var body: some View {
        // WidgetKit can evaluate an existing entry later than its nominal date.
        // On any such re-render, enforce the current source deadline as well.
        let renderDate = max(entry.date, Date())
        Group {
            if entry.isGalleryPreview {
                WatchWidgetGalleryBrandPreview(family: family)
            } else if family == .accessoryRectangular {
                if let cache = entry.playback, cache.isCurrent(at: renderDate),
                   let track = cache.projection.currentTrack(at: renderDate) {
                    HStack(spacing: 8) {
                        WatchWidgetCover(cache: cache, date: renderDate)
                            .frame(width: 46, height: 46)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.track).font(.headline).lineLimit(2)
                                .truncationMode(.tail)
                            Text("Spotify").font(.system(size: 8)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .accessibilityElement(children: .combine)
                } else {
                HStack(spacing: 6) {
                    Image("WatchWidgetBrandHeadset")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 26, height: 26)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title).font(.headline)
                        Text(subtitle).font(.caption2)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                }
            } else if family == .accessoryInline {
                Label(entry.destination == .session ? subtitle : title, systemImage: icon)
            } else {
                Image(systemName: icon).accessibilityLabel(entry.destination == .session ? subtitle : title)
            }
        }
        .containerBackground(for: .widget) {
            if entry.isGalleryPreview, family == .accessoryRectangular {
                WatchWidgetGalleryBackdrop()
            } else {
                let mood = entry.playback.flatMap { $0.isCurrent(at: renderDate) ? $0.projection.mood.value : nil }
                let colors = DJConnectSessionMoodTheme(sessionMood: mood).colorValues.map { value in
                    Color(red: Double((value >> 16) & 255) / 255,
                        green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255).opacity(0.35)
                }
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        // The app confirms the current destination again; this URL carries no Session authority.
        .widgetURL(entry.isGalleryPreview ? nil : (entry.destination?.url ?? URL(string: "djconnect://")))
    }
}
// Gallery card content is static, branded and independent of playback, pairing and consent.
private struct WatchWidgetGalleryBrandPreview: View {
    let family: WidgetFamily
    @Environment(\.widgetRenderingMode) private var renderingMode

    private var mark: some View {
        Image("WatchWidgetBrandHeadset")
            .renderingMode(renderingMode == .fullColor ? .original : .template)
            .resizable()
            .scaledToFit()
            .widgetAccentable()
    }

    var body: some View {
        switch family {
        case .accessoryRectangular:
            HStack(spacing: 5) {
                mark.frame(width: 23, height: 23).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("DJConnect").font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                    Text(DJConnectLocalization.localized(key: "brand.tagline"))
                        .font(.caption2).lineLimit(2).minimumScaleFactor(0.8)
                }
                .layoutPriority(1)
            }
            .foregroundStyle(renderingMode == .fullColor ? Color.white : Color.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        case .accessoryInline:
            Label("DJConnect", systemImage: "waveform")
        case .accessoryCircular, .accessoryCorner:
            mark
                .frame(width: 21, height: 21)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { AccessoryWidgetBackground() }
                .accessibilityLabel("DJConnect")
        @unknown default:
            Label("DJConnect", systemImage: "waveform")
        }
    }
}

private struct WatchWidgetGalleryBackdrop: View {
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        if renderingMode == .fullColor {
            ZStack {
                Color.black
                LinearGradient(colors: DJConnectSessionMoodTheme.brand.colorValues.map { value in
                    Color(red: Double((value >> 16) & 255) / 255,
                          green: Double((value >> 8) & 255) / 255,
                          blue: Double(value & 255) / 255).opacity(0.56)
                }, startPoint: .topLeading, endPoint: .bottomTrailing)
                Canvas { context, size in
                    for row in 0..<4 {
                        let y = size.height * (0.57 + Double(row) * 0.1)
                        let curve = size.height * 0.29
                        var wave = Path()
                        wave.move(to: CGPoint(x: 0, y: y))
                        wave.addCurve(to: CGPoint(x: size.width, y: y - curve / 2),
                                      control1: CGPoint(x: size.width * 0.35, y: y + curve),
                                      control2: CGPoint(x: size.width * 0.63, y: y - curve * 1.8))
                        context.stroke(wave, with: .color(.white.opacity(0.14)), lineWidth: 0.65)
                    }
                }
            }
            .accessibilityHidden(true)
        }
    }
}

private struct WatchWidgetCover: View {
    let cache: DJConnectWatchWidgetCache
    let date: Date
    private var cover: CGImage? {
        guard cache.projection.currentArtwork(at: date) != nil, let bytes = cache.image,
              bytes.count <= 24_000, let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0,
            [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 160] as CFDictionary)
    }
    var body: some View {
        Group {
            if let cover {
                Image(decorative: cover, scale: 1).resizable()
                    .widgetAccentedRenderingMode(.fullColor).scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else { Image(systemName: "music.note").foregroundStyle(.secondary) }
        }
        .padding(3)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(0.35), lineWidth: 1) }
        .accessibilityHidden(true)
    }
}
@MainActor
private func configuration(_ kind: String) -> some WidgetConfiguration {
    let configuration = StaticConfiguration(kind: kind, provider: SessionProvider()) { SessionComplicationView(entry: $0) }
        .configurationDisplayName("DJConnect")
        .description(DJConnectLocalization.localized(key: "surface.session.description"))
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
    return configuration.pushHandler(DJConnectWatchWidgetPushHandler.self)
}
struct DJConnectWatchWidgetPushHandler: WidgetPushHandler {
    func pushTokenDidChange(_ pushInfo: WidgetPushInfo, widgets: [WidgetInfo]) {
        guard !DJConnectLocalization.isQualificationProcess,
              let bundle = Bundle.main.bundleIdentifier,
              let shared = UserDefaults(suiteName: DJConnectLocalization.appGroupIdentifier) else { return }
        let signedEnvironment = DJConnectPushEnvironment(
            signedAppleEnvironment: DJConnectPushEnvironment.internalSigningEnvironment)
        let candidate = signedEnvironment.flatMap { environment in
            DJConnectWatchWidgetPushToken(token: pushInfo.token, extensionBundleID: bundle,
                widgetKinds: widgets.map(\.kind), signedEnvironment: environment)
        }
        try? DJConnectWatchWidgetPushToken.replace(candidate, in: shared)
    }
}
// Legacy identifiers are migration aliases, all backed by one Session provider.
struct DJConnectComplicationWidget: Widget {
    var body: some WidgetConfiguration { configuration("DJConnectComplication") }
}
struct DJConnectNowPlayingComplicationWidget: Widget {
    var body: some WidgetConfiguration { configuration("DJConnectNowPlayingComplication") }
}
struct DJConnectQueueComplicationWidget: Widget {
    var body: some WidgetConfiguration { configuration("DJConnectQueueComplication") }
}
struct DJConnectPlaylistsComplicationWidget: Widget {
    var body: some WidgetConfiguration { configuration("DJConnectPlaylistsComplication") }
}
struct DJConnectTrackInsightComplicationWidget: Widget {
    var body: some WidgetConfiguration { configuration("DJConnectTrackInsightComplication") }
}
struct DJConnectAskDJComplicationWidget: Widget {
    var body: some WidgetConfiguration { configuration("DJConnectAskDJComplication") }
}
@main
struct DJConnectWatchComplicationsBundle: WidgetBundle {
    var body: some Widget {
        DJConnectComplicationWidget()
        DJConnectNowPlayingComplicationWidget()
        DJConnectQueueComplicationWidget()
        DJConnectPlaylistsComplicationWidget()
        DJConnectTrackInsightComplicationWidget()
        DJConnectAskDJComplicationWidget()
    }
}
