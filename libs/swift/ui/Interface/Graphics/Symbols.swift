public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public nonisolated struct SymbolDrawing: Sendable {
    // --- [LAYERS]

    public struct Layer: Sendable {
        public enum Paint: Sendable {
            case fill(FillStyle = FillStyle())
            case stroke(StrokeStyle)
        }

        public let path: Path
        public let paint: Paint
        public let color: Color?

        public init(_ path: Path, paint: Paint = .fill(), color: Color? = nil) {
            self.path = path
            self.paint = paint
            self.color = color
        }
    }

    // --- [GEOMETRY]

    public let bounds: CGRect
    public let layers: [Layer]

    public init(bounds: CGRect, layers: [Layer]) {
        self.bounds = bounds.standardized
        self.layers = layers
    }
}

public nonisolated enum SymbolSource: Sendable {
    case image(Image)
    case drawing(SymbolDrawing)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Glyph: View {
    private let source: SymbolSource
    private let label: Text?
    private let size: CGFloat?

    public init(_ source: SymbolSource, accessibilityLabel: Text? = nil) {
        self.init(source, size: nil, accessibilityLabel: accessibilityLabel)
    }

    init(_ source: SymbolSource, size: CGFloat?, accessibilityLabel: Text? = nil) {
        self.source = source
        label = accessibilityLabel
        self.size = size
    }

    public var body: some View {
        Group {
            switch source {
                case .image(let image):
                    if size != nil { image.resizable().scaledToFit() } else { image }
                case .drawing(let drawing):
                    Canvas { context, size in
                        let bounds = drawing.bounds
                        guard !bounds.isEmpty,
                            bounds.minX.isFinite, bounds.minY.isFinite, bounds.maxX.isFinite, bounds.maxY.isFinite,
                            size.width.isFinite, size.height.isFinite
                        else { return }
                        let scale = min(size.width / bounds.width, size.height / bounds.height)
                        guard scale > 0, scale.isFinite else { return }
                        let transform = CGAffineTransform(
                            translationX: (size.width - bounds.width * scale) / 2,
                            y: (size.height - bounds.height * scale) / 2,
                        )
                        .scaledBy(x: scale, y: scale)
                        .translatedBy(x: -bounds.minX, y: -bounds.minY)
                        guard transform.tx.isFinite, transform.ty.isFinite else { return }
                        context.concatenate(transform)
                        for layer in drawing.layers {
                            let shading = layer.color.map(GraphicsContext.Shading.color) ?? .foreground
                            switch layer.paint {
                                case .fill(let style): context.fill(layer.path, with: shading, style: style)
                                case .stroke(let style): context.stroke(layer.path, with: shading, style: style)
                            }
                        }
                    }
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? Text(verbatim: ""))
        .accessibilityAddTraits(.isImage)
        .accessibilityHidden(label == nil)
    }
}
