import SwiftUI
import DJConnectCore

extension DJConnectSessionMoodTheme {
    var swiftUIColors: [Color] {
        colorValues.map { value in
            Color(red: Double((value >> 16) & 255) / 255,
                  green: Double((value >> 8) & 255) / 255,
                  blue: Double(value & 255) / 255)
        }
    }
}

/// Hardware/UI preference only. Never sent to or stored on a DJConnect Profile.
enum DJConnectGlassAppearance {
    static let storageKey = "DJConnectGlassEffectsEnabled"
    static let composerTint = Color(red: 0.40, green: 0.16, blue: 0.66)
    static let primaryFill = Color(.displayP3, red: 93.0 / 255, green: 47.0 / 255, blue: 124.0 / 255)
    static let toggleTint = primaryFill
    static let opaqueSurface = Color(red: 0.09, green: 0.11, blue: 0.19)
}

#if os(iOS) || os(macOS)
/// One opaque, reference-matched surface for every primary action and default
/// selected DJ choice. Live glass must not recolor it from the surrounding page.
struct DJConnectPrimaryButtonSurface: View {
    var shape: AnyShape = AnyShape(Capsule())

    private static let edgeFill = Color(.displayP3, red: 102.0 / 255, green: 53.0 / 255, blue: 135.0 / 255)
    private static let border = Color(.displayP3, red: 190.0 / 255, green: 87.0 / 255, blue: 231.0 / 255)

    var body: some View {
        shape.fill(LinearGradient(stops: [
            .init(color: Self.edgeFill, location: 0),
            .init(color: DJConnectGlassAppearance.primaryFill, location: 0.20),
            .init(color: DJConnectGlassAppearance.primaryFill, location: 0.80),
            .init(color: Self.edgeFill, location: 1)
        ], startPoint: .top, endPoint: .bottom))
        .overlay { shape.stroke(Self.border, lineWidth: 1) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The welcome start action uses the shared mood palette for its glass gradient.
struct DJConnectSessionStartButtonSurface: View {
    var shape: AnyShape = AnyShape(Capsule())
    var mood: String? = nil
    @Environment(\.djConnectGlassEffectsEnabled) private var glassEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var isEnabled
    @State private var isVisible = false
    private var colors: [Color] {
        let theme = DJConnectSessionMoodTheme(sessionMood: mood)
        let values: [UInt32]
        switch theme {
        case .chill: values = [0x243A78, 0x422875, 0x5B2E86]
        case .groove: values = [0x214772, 0x23567D, 0x1B626B]
        default: values = theme.colorValues
        }
        return values.map { rgb in
            Color(red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
        }
    }
    private var gradient: LinearGradient {
        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
    }

    var body: some View {
        Group {
            if glassEnabled && !reduceTransparency {
                shape.fill(gradient)
                    .glassEffect(.clear.interactive(), in: shape)
            } else {
                shape.fill(gradient)
            }
        }
        .overlay {
            let animates = isVisible && scenePhase == .active && !reduceMotion && isEnabled
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animates)) { context in
                let phase = animates ? (1 - cos(context.date.timeIntervalSinceReferenceDate * .pi / 2)) / 2 : 0.4
                shape.stroke(.white.opacity(0.55 + 0.35 * phase), lineWidth: 1.25)
                    .shadow(color: .white.opacity(0.18 + 0.27 * phase), radius: 3 + 3 * phase)
            }
        }
        .shadow(color: (colors.first ?? .blue).opacity(0.28), radius: 12)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: mood)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
    }
}

#endif

private struct DJConnectGlassEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

private struct DJConnectScrollingSurfaceKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Stable frosted materials for moving page content. Toolbar/popover glass
    /// stays live; this does not change the user's glass-effects preference.
    var djConnectScrollingSurface: Bool {
        get { self[DJConnectScrollingSurfaceKey.self] }
        set { self[DJConnectScrollingSurfaceKey.self] = newValue }
    }

    var djConnectGlassEffectsEnabled: Bool {
        get { self[DJConnectGlassEnabledKey.self] }
        set { self[DJConnectGlassEnabledKey.self] = newValue }
    }
}

/// A disabled effect must resolve to color, never to another blur material.
struct DJConnectMaterial: ShapeStyle {
    let material: Material
    init(_ material: Material) { self.material = material }
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        if environment.djConnectGlassEffectsEnabled && !environment.accessibilityReduceTransparency {
            AnyShapeStyle(material)
        } else {
            AnyShapeStyle(DJConnectGlassAppearance.opaqueSurface)
        }
    }
}

private struct DJConnectGlassPreference: ViewModifier {
    @AppStorage(DJConnectGlassAppearance.storageKey) private var enabled = true
    func body(content: Content) -> some View {
        content.environment(\.djConnectGlassEffectsEnabled, enabled)
            .toggleStyle(SwitchToggleStyle(tint: DJConnectGlassAppearance.toggleTint))
    }
}

struct DJConnectOptionalGlassEffect: ViewModifier {
    @Environment(\.djConnectGlassEffectsEnabled) private var enabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, macOS 26, watchOS 26, *), enabled && !reduceTransparency {
            content.glassEffect()
        } else { content }
    }
}

private struct DJConnectPresentationSurface: ViewModifier {
    @Environment(\.djConnectGlassEffectsEnabled) private var enabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder func body(content: Content) -> some View {
        #if os(iOS) || os(macOS)
        if enabled && !reduceTransparency { content }
        else { content.presentationBackground(DJConnectGlassAppearance.opaqueSurface) }
        #else
        content
        #endif
    }
}

extension View {
    func djConnectGlassPreferences() -> some View { modifier(DJConnectGlassPreference()) }
    func djConnectPresentationSurface() -> some View { modifier(DJConnectPresentationSurface()) }
    func djConnectBreathingArtwork(enabled: Bool) -> some View {
        modifier(DJConnectBreathingArtwork(enabled: enabled))
    }
}

/// Transforms the already mounted cover; it never changes its identity or loader.
private struct DJConnectBreathingArtwork: ViewModifier {
    var enabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isVisible = false

    func body(content: Content) -> some View {
        let animates = enabled && isVisible && scenePhase == .active && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animates)) { context in
            let phase = (1 - cos(context.date.timeIntervalSinceReferenceDate * 2 * .pi / 4.2)) / 2
            content.scaleEffect(animates ? 0.97 + 0.03 * phase : 1)
        }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
    }
}

struct DJConnectGlassPreferenceToggle: View {
    let language: String
    @AppStorage(DJConnectGlassAppearance.storageKey) private var enabled = true
    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 4) {
                Text(DJConnectLocalization.localized(key: "ui.app.glass.effects", language: language))
                Text(DJConnectLocalization.localized(key: "ui.app.glass.effects.description", language: language))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(SwitchToggleStyle(tint: DJConnectGlassAppearance.toggleTint))
        .accessibilityIdentifier("settings-glass-effects")
    }
}

/// Samples already decoded pixels without fetching or retaining protected artwork.
func averageArtworkColor(from cgImage: CGImage) -> Color? {
    var pixel = [UInt8](repeating: 0, count: 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: &pixel,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return nil
    }
    context.interpolationQuality = .medium
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return Color(
        red: Double(pixel[0]) / 255.0,
        green: Double(pixel[1]) / 255.0,
        blue: Double(pixel[2]) / 255.0
    )
}

let djConnectIconGradient = LinearGradient(
    colors: [
        Color(red: 0.12, green: 0.45, blue: 1.00),
        Color(red: 0.84, green: 0.22, blue: 0.96)
    ],
    startPoint: .topLeading,
    endPoint: .bottomTrailing
)

struct DJConnectHeroGlyph: View {
    let systemImage: String
    var assetName: String? = nil
    var pausesOutsideScrollViewport = false
    @State private var artworkVisible = false

    var body: some View {
        DJConnectHeroShine(artwork: symbol.foregroundStyle(djConnectIconGradient),
                           animationEnabled: !pausesOutsideScrollViewport || artworkVisible)
            .frame(width: 72, height: 72)
            .onScrollVisibilityChange(threshold: 0.001) {
                if pausesOutsideScrollViewport { artworkVisible = $0 }
            }
            .onDisappear {
                if pausesOutsideScrollViewport { artworkVisible = false }
            }
    }

    @ViewBuilder private var symbol: some View {
        if let assetName {
            Image(assetName)
                .resizable()
                .scaledToFit()
                .frame(width: 50, height: 50)
        } else {
            Image(systemName: systemImage)
                .font(.system(size: 50, weight: .semibold))
        }
    }
}

struct DJConnectHeroShine<Artwork: View>: View {
    let artwork: Artwork
    var animationEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var startedAt = ProcessInfo.processInfo.systemUptime

    var body: some View {
        Group {
            if reduceMotion || scenePhase != .active || !animationEnabled {
                illuminatedArtwork(angle: nil)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in
                    let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
                    let turn = elapsed.truncatingRemainder(dividingBy: 12) / 12
                    illuminatedArtwork(angle: turn * 360)
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func illuminatedArtwork(angle: Double?) -> some View {
        artwork
            .overlay {
                if let angle {
                    let light = AngularGradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .clear, location: 0.70),
                        .init(color: .white.opacity(0.04), location: 0.78),
                        .init(color: .white.opacity(0.25), location: 0.90),
                        .init(color: .white.opacity(0.82), location: 0.96),
                        .init(color: .white.opacity(0.18), location: 0.985),
                        .init(color: .clear, location: 1)
                    ], center: .center, startAngle: .degrees(angle), endAngle: .degrees(angle + 360))
                    ZStack {
                        light.mask(artwork)
                            .blur(radius: 2).opacity(0.45)
                        light.mask(artwork)
                    }
                }
            }
    }
}

/// Desktop dialogs keep a useful minimum; iPhone dialogs must accept the viewport width.
var djConnectDialogMinimumWidth: CGFloat? {
    #if os(macOS)
    360
    #else
    nil
    #endif
}

/// App dialogs use native blocking sheets. Their explicit actions own dismissal;
/// the system retains the presenting page, surrounding edges and transitions.
/// Toolbar status remains a separate anchored native popover.
extension View {
    func djConnectPopup<Popup: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Popup) -> some View {
        sheet(isPresented: isPresented) {
            content().interactiveDismissDisabled()
        }
    }

    func djConnectPopup<Item: Identifiable, Popup: View>(item: Binding<Item?>, onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Popup) -> some View {
        sheet(item: item, onDismiss: onDismiss) { item in
            content(item).interactiveDismissDisabled()
        }
    }
}
