internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Glyph: View {
    private struct Request: Equatable {
        let source: SymbolSource
        let rules: FileIconRules
        let size: CGFloat
        let scale: CGFloat
    }

    @Init(.ignore) @Environment(\.font) private var font
    @Init(.ignore) @Environment(\.fontResolutionContext) private var fontContext
    @Init(.ignore) @Environment(\.displayScale) private var displayScale
    @Init(.ignore) @Environment(\.fileIconRules) private var rules
    @Init(.ignore) @Environment(\.theme.glyphSize) private var themeSize
    @Init(.ignore) @State private var loaded: (source: SymbolSource, artwork: Artwork)?

    @Init(.public, label: "_") private let source: SymbolSource
    @Init(.public, default: nil) private let size: CGFloat?
    @Init(.public, default: nil) private let label: Text?

    public var body: some View {
        let size = size ?? themeSize
        let font = font ?? .body
        let request = Request(source: source, rules: rules, size: size ?? font.resolve(in: fontContext).pointSize, scale: displayScale)
        Group {
            switch loaded.flatMap({ $0.source == source ? $0.artwork : nil }) ?? source.placeholder {
            case .symbol(let symbol): symbol.resolved.font(size.map(font.pointSize) ?? font)
            case .image(let image): image.resizable().scaledToFit().frame(width: request.size, height: request.size)
            }
        }.frame(width: size, height: size).task(id: request) {
            let artwork = await source.artwork(by: rules, size: request.size, scale: request.scale)
            loaded = Task.isCancelled ? loaded : (source, artwork)
        }.accessibilityElement(children: .ignore).accessibilityLabel(label ?? Text(verbatim: "")).accessibilityAddTraits(.isImage).accessibilityHidden(label == nil)
    }
}
