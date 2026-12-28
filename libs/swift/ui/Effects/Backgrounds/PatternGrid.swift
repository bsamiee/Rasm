public import CoreGraphics
internal import Imaging
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PatternGrid: DrawnEffect {
    public enum Pattern: Hashable, CaseIterable, Sendable {
        case grid
        case dots
        case checker
        case brick
        case hexagon
        case triangle

        fileprivate var record: ImagingLayout.Grid_pattern_code {
            switch self {
            case .grid: .grid_pattern_code_lines
            case .dots: .grid_pattern_code_dots
            case .checker: .grid_pattern_code_checker
            case .brick: .grid_pattern_code_brick
            case .hexagon: .grid_pattern_code_hexagon
            case .triangle: .grid_pattern_code_triangle
            }
        }
    }

    public var pattern: Pattern = .grid
    public var frame: CGAffineTransform? = nil
    public var spacing: CGFloat = 1.0 / 8
    public var strokeWidth: CGFloat = 1.5 / 1080
    public var dotRadius: CGFloat = 0.0025
    public var color: Color? = .white.opacity(0.48)
    public var opacity: CGFloat = 1
    public var cellColor: Color? = Color(red: 0.10, green: 0.14, blue: 0.18, opacity: 0.17)
    public var alternateColor: Color? = Color(red: 0.88, green: 0.83, blue: 0.72, opacity: 0.23)
    public var widthRatio: CGFloat = 1
    public var offset: CGFloat = 0
    public var offsetPeriod: Int32 = 2
    public var squash: CGFloat = 1
    public var squashPeriod: Int32 = 0
    public var colorSpread: CGFloat = 1
    public var seed: UInt32 = 0

    public var authoredColors: Set<Color> { Set([color, cellColor, alternateColor].compactMap(\.self)) }

    private func palette(in context: EffectContext) -> [SIMD4<Float>] {
        func resolved(_ color: Color?) -> SIMD4<Float> { context.resolveColor(color, fallback: \.border, opacity: opacity.unit) }
        let ink = resolved(color)
        let first = cellColor.map(resolved) ?? (pattern == .checker ? ink : .zero)
        let second = alternateColor.map(resolved) ?? first * SIMD4(1, 1, 1, 0.25)
        return [ink, first, second]
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        EffectDraw(ProceduralFunction.patternGrid, record(in: frame.bounds.size.extent / Float(frame.context.pixelLength), pixelLength: frame.context.pixelLength), colors: palette(in: frame.context))
    }

    private func record(in pixels: SIMD2<Float>, pixelLength: CGFloat) -> Grid_layer {
        let side = max(1, pixels.min())
        let row = Float(max(.ulpOfOne, spacing)) * side
        let lattice =
            frame.map { transform in
                metal_packed_float3x2(
                    rows: (SIMD2(Float(transform.a), Float(transform.b)), SIMD2(Float(transform.c), Float(transform.d)), SIMD2(Float(transform.tx / pixelLength), Float(transform.ty / pixelLength))))
            } ?? metal_packed_float3x2(rows: (SIMD2(1, 0), SIMD2(0, -1), SIMD2(-pixels.x, pixels.y) / 2))
        let band = max(Float.ulpOfOne, simd_length(lattice.rows.0), simd_length(lattice.rows.1))
        return Grid_layer(
            frame: lattice, seed: metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: Grid_layer.self), pattern: pattern.record, row_height: row,
            brick_width: row * Float(max(.ulpOfOne, widthRatio)), offset: Float(offset), offset_frequency: max(0, offsetPeriod), squash: Float(max(.ulpOfOne, squash)),
            squash_frequency: max(0, squashPeriod), mortar_size: Float(max(0, pattern == .dots ? dotRadius : strokeWidth)) * side, band: band, color_spread: Float(colorSpread.unit))
    }

    public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let palette = try GeneratedLayer.table(palette(in: frame.context), in: frame.context, for: source.pixelFormat, on: graph.commandQueue.device)
        let record = record(in: SIMD2(Float(textures.destination.width), Float(textures.destination.height)), pixelLength: frame.context.pixelLength)
        try GeneratedLayer.encode(Self.self, over: source, into: textures.destination, context: frame.context, session: textures.session, graph: &graph) { layer throws(RenderingError) in
            try record.passes(coloring: palette, into: layer)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == PatternGrid { public static var patternGrid: Self { Self() } }
