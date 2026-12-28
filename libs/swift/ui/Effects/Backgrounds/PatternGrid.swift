public import CoreGraphics
internal import Foundation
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

@MemberwiseInit(.public) public struct PatternGrid: RenderedEffect {
    public enum Pattern: Hashable, CaseIterable, Sendable {
        case grid
        case dots
        case checker
        case brick
        case hexagon
        case triangle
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
        return pattern == .grid || pattern == .dots ? [ink, .zero, .zero] : [ink, first, second]
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (record, rows) = drawing(in: frame.bounds.size.extent / Float(frame.context.pixelLength), pixelLength: frame.context.pixelLength)
        return EffectDraw(ProceduralFunction.patternGrid, record, payload: rows, colors: palette(in: frame.context))
    }

    private func drawing(in pixels: SIMD2<Float>, pixelLength: CGFloat) -> (record: imaging_ornament_picture, rows: Data) {
        let row = Float(max(.ulpOfOne, spacing))
        let scale = 1 / (row * max(1, pixels.min()))
        let placed: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) =
            frame.map { transform in
                (
                    SIMD2(Float(transform.a), Float(transform.b)), SIMD2(Float(transform.c), Float(transform.d)),
                    SIMD2(Float(transform.tx / pixelLength), Float(transform.ty / pixelLength))
                )
            } ?? (SIMD2(1, 0), SIMD2(0, -1), SIMD2(-pixels.x, pixels.y) / 2)
        let strap = shading_ornament_strap.joint.with { strap in
            (strap.width, strap.seed) = (Float(max(0, pattern == .dots ? 2 * dotRadius : strokeWidth)) / row, seed)
        }
        let record = imaging_ornament_picture(
            frame: metal_packed_float3x2(rows: (placed.0 * scale, placed.1 * scale, placed.2 * scale)), strap: strap, kinds: pattern == .checker ? 1 : 0,
            spread: [.brick, .hexagon, .triangle].contains(pattern) ? Float(colorSpread.unit) : 0)
        return (record, rows(for: strap))
    }

    private func rows(for strap: shading_ornament_strap) -> Data {
        switch pattern {
        case .hexagon: return OrnamentDesign.cells(.hexagonal).rows(for: strap)
        case .triangle: return OrnamentDesign.cells(.triangular).rows(for: strap)
        case .grid, .dots, .checker, .brick:
            let courses = imaging_courses(
                width: Float(max(.ulpOfOne, widthRatio)), offset: Float(offset), offset_every: UInt32(max(0, offsetPeriod)), squash: Float(max(.ulpOfOne, squash)),
                squash_every: UInt32(max(0, squashPeriod)), alternating: pattern == .checker ? 1 : 0, dotted: pattern == .dots ? 1 : 0)
            return unsafe withUnsafePointer(to: courses) { courses in
                unsafe withUnsafePointer(to: strap) { strap in unsafe Data(ornament: { block in unsafe imaging_courses_build(courses, strap, block) }) }
            }
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let palette = try GeneratedLayer.table(palette(in: frame.context), in: frame.context, for: source.pixelFormat, on: graph.commandQueue.device)
        let (record, rows) = drawing(in: SIMD2(Float(textures.destination.width), Float(textures.destination.height)), pixelLength: frame.context.pixelLength)
        try GeneratedLayer.encode(Self.self, over: source, into: textures.destination, context: frame.context, session: textures.session, graph: &graph) { layer throws(RenderingError) in
            try record.passes(coloring: palette, laying: rows, into: layer)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == PatternGrid { public static var patternGrid: Self { Self() } }
