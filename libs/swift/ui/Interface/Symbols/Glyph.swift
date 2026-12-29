internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Glyph: View {
    @Init(.ignore) @Environment(\.font) private var font
    @Init(.ignore) @Environment(\.fontResolutionContext) private var fontContext
    @Init(.ignore) @Environment(\.theme.glyphSize) private var themeSize

    @Init(.public, label: "_") private let source: SymbolSource
    @Init(.public, default: nil) private let size: CGFloat?
    @Init(.public, default: nil) private let label: Text?

    public var body: some View {
        let size = size ?? themeSize
        let font = font ?? .body
        let symbolFont = size.map(font.pointSize) ?? font
        let side = size ?? font.resolve(in: fontContext).pointSize
        Group {
            switch source {
            case .artwork(let artwork): drawing(of: artwork, font: symbolFont, side: side)
            case .file, .contentType: LoadedArtwork(source: source, size: side) { artwork in drawing(of: artwork, font: symbolFont, side: side) }
            }
        }.frame(width: size, height: size).accessibilityElement(children: .ignore).accessibilityLabel(label ?? Text(verbatim: "")).accessibilityAddTraits(.isImage).accessibilityHidden(label == nil)
    }

    @ContentBuilder private func drawing(of artwork: Artwork, font: Font, side: CGFloat) -> some View {
        switch artwork {
        case .symbol(let symbol): symbol.resolved.font(font)
        case .image(let image): image.resizable().scaledToFit().frame(width: side, height: side)
        }
    }
}

private struct LoadedArtwork<Drawing: View>: View {
    private struct Request: Equatable {
        let source: SymbolSource
        let rules: FileIconRules
        let size: CGFloat
        let scale: CGFloat
    }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.fileIconRules) private var rules
    @State private var loaded: (request: Request, artwork: Artwork)?

    let source: SymbolSource
    let size: CGFloat
    @ContentBuilder let drawing: (Artwork) -> Drawing

    var body: some View {
        let request = Request(source: source, rules: rules, size: size, scale: displayScale)
        drawing(loaded.flatMap { $0.request == request ? $0.artwork : nil } ?? source.placeholder).task(id: request) {
            let artwork = await request.source.artwork(by: request.rules, size: request.size, scale: request.scale)
            loaded = Task.isCancelled ? loaded : (request, artwork)
        }
    }
}
