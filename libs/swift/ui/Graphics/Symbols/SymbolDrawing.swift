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
