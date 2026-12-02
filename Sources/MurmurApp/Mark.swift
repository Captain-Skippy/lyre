import AppKit
import SwiftUI

/// The app's mark, the one on its icon: a lyre whose strings are the level bars of a voice.
/// The drawings are template images (Resources/Mark.png, MarkSmall.png), so they take whatever
/// colour they are given; `scripts/make-icon.swift` builds the icon from the same two files.
@MainActor
enum MarkImage {
    /// From the app bundle; when run from the repo (`--snapshot`, a bare `swift build`), from Resources/.
    private static func load(_ name: String) -> NSImage? {
        let image = Bundle.main.url(forResource: name, withExtension: "png").flatMap { NSImage(contentsOf: $0) }
            ?? NSImage(contentsOfFile: "Resources/\(name).png")
        image?.isTemplate = true
        return image
    }

    static let full = load("Mark")
    /// Three heavier strings: for sizes where five would blur together.
    static let small = load("MarkSmall")

    /// The menu bar's glyph. Dimmed while Murmur can't dictate (loading, or a permission missing).
    static func menuBar(ready: Bool) -> NSImage? {
        guard let small else { return NSImage(systemSymbolName: ready ? "waveform" : "waveform.slash", accessibilityDescription: "Murmur") }
        let side: CGFloat = 17
        let glyph = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            small.draw(in: rect, from: .zero, operation: .sourceOver, fraction: ready ? 1 : 0.4)
            return true
        }
        glyph.isTemplate = true
        glyph.accessibilityDescription = ready ? "Murmur" : "Murmur, not ready"
        return glyph
    }
}

/// The mark as a view: it fills its frame and takes the foreground style.
struct Mark: View {
    var small = false
    var body: some View {
        if let image = small ? MarkImage.small : MarkImage.full {
            Image(nsImage: image).renderingMode(.template).resizable().interpolation(.high).scaledToFit()
                .accessibilityHidden(true)
        }
    }
}
