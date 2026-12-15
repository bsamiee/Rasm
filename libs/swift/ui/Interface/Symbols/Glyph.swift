internal import AppKit
public import CoreGraphics
internal import Desktop
public import DeveloperToolsSupport
public import Foundation
public import SwiftUI
public import UniformTypeIdentifiers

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

public struct SystemSymbol: Hashable, Sendable {
    enum Resolution {
        case symbol(Image)
        case resource(Image)

        var image: Image {
            switch self {
            case .symbol(let image), .resource(let image): image
            }
        }
    }

    public let name: String
    public let variableValue: Double?
    public let fallback: ImageResource?

    public init(_ name: String, variableValue: Double? = nil, fallback: ImageResource? = nil) {
        self.name = name
        self.variableValue = variableValue.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        self.fallback = fallback
    }

    var image: NSImage? {
        variableValue.flatMap { NSImage(systemSymbolName: name, variableValue: $0, accessibilityDescription: nil) } ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    var resolved: Resolution {
        switch (image, fallback) {
        case (.some, _): .symbol(Image(systemName: name, variableValue: variableValue))
        case (nil, let asset?): .resource(Image(asset))
        case (nil, nil): .symbol(Image(systemName: "questionmark.square.dashed"))
        }
    }
}

public enum SymbolSource: Equatable, Sendable {
    case system(SystemSymbol)
    case resource(ImageResource)
    case image(Image)
    case drawing(SymbolDrawing)
    indirect case file(URL, rules: FileIconRules = FileIconRules(), folderState: FileIconRules.FolderState? = nil)
    indirect case contentType(UTType, rules: FileIconRules = FileIconRules(), folderState: FileIconRules.FolderState? = nil)
}

public struct GlyphMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var defaultSize: CGFloat?

    public init(defaultSize: CGFloat? = nil) { self.defaultSize = defaultSize.flatMap { value in value.isFinite && value >= 0 ? value : nil } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SymbolSource {
    var image: Image? {
        switch self {
        case .system(let symbol): symbol.resolved.image
        case .resource(let resource): Image(resource)
        case .image(let image): image
        case .drawing, .file, .contentType: nil
        }
    }
}

extension EnvironmentValues { @Entry public var glyphMetrics: GlyphMetrics = .standard }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Glyph: View {
    private let source: SymbolSource
    private let label: Text?
    private let size: CGFloat?
    @Environment(\.font) private var font
    @Environment(\.glyphMetrics) private var metrics
    @State private var resolvedFile: (source: SymbolSource, icon: SymbolSource)?

    public init(_ source: SymbolSource, size: CGFloat? = nil, accessibilityLabel: Text? = nil) {
        self.source = source
        self.size = size.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        label = accessibilityLabel
    }

    private var resolvedSize: CGFloat? { size ?? metrics.defaultSize }

    public var body: some View {
        Group {
            switch source {
            case .file, .contentType: renderedSource.task(id: source) { await resolveFileIcon() }
            case .system, .resource, .image, .drawing: renderedSource
            }
        }.frame(width: resolvedSize, height: resolvedSize).accessibilityElement(children: .ignore).accessibilityLabel(label ?? Text(verbatim: "")).accessibilityAddTraits(.isImage).accessibilityHidden(
            label == nil)
    }

    @ViewBuilder private var renderedSource: some View {
        let icon = resolvedFile.flatMap { $0.source == source ? $0.icon : nil }
        switch icon ?? source {
        case .system(let symbol):
            switch symbol.resolved {
            case .symbol(let image): image.font(symbolFont).accessibilityHidden(true)
            case .resource(let image): renderedImage(image)
            }
        case .resource(let resource): renderedImage(Image(resource)).accessibilityHidden(true)
        case .image(let image): renderedImage(image)
        case .drawing(let drawing): Canvas { context, canvasSize in draw(drawing, in: canvasSize, context: &context) }
        case .file(_, _, let state), .contentType(_, _, let state):
            switch icon {
            case let alternate?: Self(alternate, size: resolvedSize)
            case nil:
                let name =
                    switch state {
                    case .collapsed: "folder"
                    case .expanded: "folder.fill"
                    case nil: "doc"
                    }
                Image(systemName: name).font(symbolFont).accessibilityHidden(true)
            }
        }
    }

    private var symbolFont: Font? { resolvedSize.map { .system(size: $0) } ?? font }

    @ViewBuilder private func renderedImage(_ image: Image) -> some View {
        switch resolvedSize {
        case .some: image.resizable().scaledToFit()
        case nil: image
        }
    }

    private func resolveFileIcon() async {
        let icon: SymbolSource? =
            switch source {
            case .file(let url, let rules, let state): await FileIconCache.shared.icon(for: url, folderState: state, rules: rules)
            case .contentType(let type, let rules, let state): await FileIconCache.shared.icon(for: type, folderState: state, rules: rules)
            case .system, .resource, .image, .drawing: nil
            }
        switch (icon, Task.isCancelled) {
        case (let resolved?, false): resolvedFile = (source, resolved)
        default: break
        }
    }

    private func draw(_ drawing: SymbolDrawing, in canvasSize: CGSize, context: inout GraphicsContext) {
        let bounds = drawing.bounds
        let scale = min(canvasSize.width / bounds.width, canvasSize.height / bounds.height)
        switch scale {
        case let scale where !bounds.isEmpty && canvasSize.isPositiveFinite && scale > 0 && scale.isFinite:
            let transform = CGAffineTransform(translationX: (canvasSize.width - bounds.width * scale) / 2, y: (canvasSize.height - bounds.height * scale) / 2).scaledBy(x: scale, y: scale)
                .translatedBy(x: -bounds.minX, y: -bounds.minY)
            switch transform {
            case let transform where transform.tx.isFinite && transform.ty.isFinite:
                context.concatenate(transform)
                drawing.layers.forEach { layer in
                    let shading = layer.color.map(GraphicsContext.Shading.color) ?? .foreground
                    switch layer.paint {
                    case .fill(let style): context.fill(layer.path, with: shading, style: style)
                    case .stroke(let style): context.stroke(layer.path, with: shading, style: style)
                    }
                }
            default: break
            }
        default: break
        }
    }
}
