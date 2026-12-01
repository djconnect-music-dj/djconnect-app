import SwiftUI
import DJConnectCore

struct MusicOriginContentView: View {
    let origin: DJConnectMusicOrigin
    let title: String
    let story: String
    let language: String
    var discover: (() -> Void)? = nil
    func text(_ key: String) -> String { DJConnectLocalization.localized(key: "ui.music_origin." + key, language: language) }
    private var relationshipLabel: String {
        if origin.relation.kind == "cover",
           origin.subject.title.caseInsensitiveCompare(origin.relation.target.title) == .orderedSame {
            return text("cover.related_version")
        }
        return text(origin.relation.kind + "." + origin.relation.direction)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(text("label")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
            Text(origin.subject.title).font(.subheadline.weight(.semibold))
            Text(origin.subject.artist).font(.caption).foregroundStyle(.secondary)
            // Spell out direction; an unqualified arrow must not turn a
            // possible relationship into a definite sample claim.
            Text([origin.relation.uncertainty == "stated" ? "" : text(origin.relation.uncertainty),
                  relationshipLabel].filter { !$0.isEmpty }.joined(separator: " "))
                .font(.subheadline).fixedSize(horizontal: false, vertical: true)
            Text([origin.relation.target.title, origin.relation.target.artist].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            Text(story).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if origin.supportsOriginalDiscovery, let discover {
                Button(text("discover"), action: discover)
                    .buttonStyle(DJConnectButtonStyle(emphasis: .secondary))
                    .accessibilityIdentifier("music-origin-discover-original")
            }
        }.accessibilityElement(children: .contain).accessibilityIdentifier("music-origin-content")
    }
}
