public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct SymbolDrawing: Equatable, Sendable {
    // --- [LAYERS]

    public struct Layer: Equatable, Sendable {
        public enum Paint: Equatable, Sendable {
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

public enum SymbolSource: Equatable, Sendable {
    case image(Image)
    case drawing(SymbolDrawing)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Glyph: View {
    private let source: SymbolSource
    private let label: Text?
    private let size: CGFloat?

    public init(_ source: SymbolSource, size: CGFloat? = nil, accessibilityLabel: Text? = nil) {
        self.source = source
        self.size = size
        label = accessibilityLabel
    }

    public var body: some View {
        renderedSource
            .frame(width: size, height: size)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label ?? Text(verbatim: ""))
            .accessibilityAddTraits(.isImage)
            .accessibilityHidden(label == nil)
    }

    @ViewBuilder
    private var renderedSource: some View {
        switch source {
            case .image(let image):
                if size != nil {
                    image.resizable().scaledToFit()
                } else {
                    image
                }
            case .drawing(let drawing):
                Canvas { context, canvasSize in
                    draw(drawing, in: canvasSize, context: &context)
                }
        }
    }

    private func draw(_ drawing: SymbolDrawing, in canvasSize: CGSize, context: inout GraphicsContext) {
        let bounds = drawing.bounds
        guard !bounds.isEmpty,
            bounds.minX.isFinite, bounds.minY.isFinite, bounds.maxX.isFinite, bounds.maxY.isFinite,
            canvasSize.width.isFinite, canvasSize.height.isFinite
        else { return }
        let scale = min(canvasSize.width / bounds.width, canvasSize.height / bounds.height)
        guard scale > 0, scale.isFinite else { return }
        let transform = CGAffineTransform(
            translationX: (canvasSize.width - bounds.width * scale) / 2,
            y: (canvasSize.height - bounds.height * scale) / 2,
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
