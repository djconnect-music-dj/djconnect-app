import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
import DJConnectCore
import DJConnectUI

/// Actual shipping Smart Stack component only; no Activity request, enrollment,
/// token operation, mirrored OS presentation or APNs delivery is performed.
@Suite @MainActor struct WatchSessionActivityPresentationTests {
    @Test(arguments: ["playing", "paused", "stopped", "unknown"])
    func originalObservationRendersAtWatchSizes(_ state: String) throws {
        let originalMS: Int64 = 1793500000123
        let bytes = Data("{\"playback_state\":\"\(state)\",\"observed_at_ms\":\(originalMS)}".utf8)
        let value = try JSONDecoder().decode(DJConnectSessionPlaybackObservation.self, from: bytes)
        for language in ["nl", "en", "de", "fr", "es"] {
            for width in [156, 172, 184] {
                let view = DJConnectSessionWatchObservationView(observation: value, language: language)
                let renderer = ImageRenderer(content: view.padding(8).frame(width: CGFloat(width), height: 84)
                    .background(Color(red: 0.08, green: 0.08, blue: 0.16)))
                renderer.scale = 2
                let image = try #require(renderer.cgImage)
                #expect(image.width == width * 2 && image.height == 168)
                #expect(value.observedAtMilliseconds == originalMS)
                if state == "playing", language == "nl", width == 172,
                   let path = ProcessInfo.processInfo.environment["DJCONNECT_WATCH_ACTIVITY_RENDER_PATH"] {
                    let destination = try #require(CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                        UTType.png.identifier as CFString, 1, nil))
                    CGImageDestinationAddImage(destination, image, nil)
                    #expect(CGImageDestinationFinalize(destination))
                }
            }
        }
    }
}

@Test(.isolatedClientResources)
func watchVisiblePushChoiceDoesNotFollowAReplacementPairing() throws {
    let name = "watch-visible-push-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    var original = DJConnectWatchVisiblePushChoice(scope: "pair-a")
    original.choose(askDJ: true, moments: true)
    original.save(in: defaults)
    #expect(DJConnectWatchVisiblePushChoice.load(from: defaults, scope: "pair-a") == original)
    let replacement = DJConnectWatchVisiblePushChoice.load(from: defaults, scope: "pair-b")
    #expect(!replacement.askDJ && !replacement.moments)
    DJConnectWatchVisiblePushChoice.clear(in: defaults)
    #expect(!DJConnectWatchVisiblePushChoice.load(from: defaults, scope: "pair-a").askDJ)
}

@Test(.isolatedClientResources)
func watchVisiblePushRequiresExplicitScopedReplacementAndPositiveRegistration() {
    var choice = DJConnectWatchVisiblePushChoice(scope: "pair-a")
    choice.choose(askDJ: true, moments: true)
    let missingConfirmation = choice.confirmRegistration(nil, id: "registration-a")
    #expect(!missingConfirmation)
    let initialConfirmation = choice.confirmRegistration(true, id: "registration-a")
    #expect(initialConfirmation)
    let foreignRevocation = choice.observeRevocation(id: "other-recipient", categories: ["ask_dj"])
    #expect(!foreignRevocation)
    let widgetRevocation = choice.observeRevocation(id: "registration-a", categories: ["widgetkit"])
    #expect(!widgetRevocation)
    let askDJRevocation = choice.observeRevocation(id: "registration-a", categories: ["ask_dj"])
    #expect(askDJRevocation)
    #expect(!choice.askDJ && choice.moments)
    #expect(!choice.allowsRegistration)
    let unexpectedReplacement = choice.confirmRegistration(true, id: "registration-b")
    #expect(!unexpectedReplacement)

    choice.choose(askDJ: true, moments: true)
    #expect(choice.replacingRevokedID == "registration-a")
    let replacementWithoutID = choice.confirmRegistration(true, id: nil)
    #expect(!replacementWithoutID)
    let oldRegistration = choice.confirmRegistration(true, id: "registration-a")
    #expect(!oldRegistration)
    let replacement = choice.confirmRegistration(true, id: "registration-b")
    #expect(replacement)
    #expect(choice.replacingRevokedID == nil)
    let lateRevocation = choice.observeRevocation(id: "registration-a", categories: ["ask_dj"])
    #expect(!lateRevocation)
}
