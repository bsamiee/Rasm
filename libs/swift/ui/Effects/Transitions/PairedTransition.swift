public import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import Imaging
internal import Interface
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public nonisolated protocol PairedTransition: Transition, RenderedTransition, Equatable {
    associatedtype Geometry: LayerGeometry

    var drivers: EffectDriver { get }
    var authoredColors: [EffectColor] { get }
    var duration: TimeInterval? { get }

    func duration(in size: CGSize) -> TimeInterval?
    func picture(in stage: TransitionStage) -> PictureTransition<Geometry>
}

extension PairedTransition {
    public var drivers: EffectDriver { [] }
    public var authoredColors: [EffectColor] { [] }
    public var duration: TimeInterval? { nil }

    public func duration(in _: CGSize) -> TimeInterval? { duration }

    public func frame(at progress: Double, rate: Double? = nil, to destination: FieldPicture? = nil) -> TransitionFrame<Self> {
        TransitionFrame(transition: self, progress: progress, rate: rate, destination: destination)
    }

    public func refusals(in stage: TransitionStage) -> [RenderingError.Refusal] { picture(in: stage).refusals(in: stage) }
    public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) { try picture(in: pair.stage).encode(pair, into: &graph) }

    func layer(in stage: TransitionStage, to destination: Image? = nil, separation: CGFloat = 0, share: TransitionStage.Share = .whole) -> InlinePass {
        do throws(RenderingError) {
            return try stage.frame.budget.prefersTransitionCrossfade
                ? PictureTransition<FlatGeometry>.crossfade.drawn(in: stage, to: destination, separation: separation, share: share)
                : picture(in: stage).drawn(in: stage, to: destination, separation: separation, share: share)
        } catch { return .unsupported(error) }
    }
}

public struct TransitionStage: Sendable {
    enum Share: Sendable {
        case whole
        case leaving
        case arriving
    }

    public let progress: Double
    public let rate: Double?
    public let frame: EffectFrame

    public init(progress: Double, rate: Double? = nil, frame: EffectFrame) {
        self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
        self.rate = rate.flatMap { value in value.isFinite ? value : nil }
        self.frame = frame
    }

    var changes: Bool { progress > 0 && progress < 1 }
    var extent: SIMD2<Double> { SIMD2(Double(max(1, frame.bounds.width)), Double(max(1, frame.bounds.height))) }
    var frameNumber: UInt32 { frame.context.period(1 / (frame.context.frameTiming?.nominalInterval ?? 1.0 / 60)) }

    public func share(of rect: CGRect) -> SIMD4<Float> {
        let origin = SIMD2(Double(rect.minX - frame.bounds.minX), Double(rect.minY - frame.bounds.minY)) / extent
        let size = SIMD2(Double(rect.width), Double(rect.height)) / extent
        return SIMD4(lowHalf: SIMD2<Float>(origin), highHalf: SIMD2<Float>(size))
    }
}

@MemberwiseInit(.public) public struct TransitionFrame<Base: PairedTransition>: InlineSurfaceEffect, ComputeEffect, UnkeptEffect {
    public var transition: Base
    public var progress: Double
    public var rate: Double? = nil
    public var destination: FieldPicture? = nil

    public var drivers: EffectDriver { transition.drivers.union(destination?.drivers ?? []) }
    public var authoredColors: [EffectColor] { transition.authoredColors + (destination?.authoredColors ?? []) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { transition.refusals(in: stage(in: frame)) }

    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        do throws(RenderingError) {
            let image: Image? =
                switch destination?.source {
                case .made(is FieldReading): try destination.flatMap { picture throws(RenderingError) in try [picture].packed(in: frame).image }
                default: try destination?.drawn().image(in: frame.bounds.size)
                }
            return transition.layer(in: stage(in: frame), to: image)
        } catch { return .unsupported(error) }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let pixels = shading_color_pixel(space: frame.context.destination)
        let arriving = try graph.texture(of: destination, as: pixels, over: textures, in: frame)
        try transition.encode(
            from: textures.content(), progress: progress, rate: rate, into: textures.destination, graph: &graph, to: arriving, pixels: (source: pixels, destination: pixels, output: pixels), in: frame,
            session: textures.session)
    }

    private func stage(in frame: EffectFrame) -> TransitionStage { TransitionStage(progress: progress, rate: rate, frame: frame) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PictureTransition: PairedTransition, Transition where Geometry: LayerGeometry { public func picture(in _: TransitionStage) -> Self { self } }

extension PictureTransition {
    func posed(in stage: TransitionStage) throws(RenderingError) -> (record: effect_transition, field: Image?) {
        (record: held(in: stage), field: try stage.changes ? guide?.input.field?.image(in: stage.frame) : nil)
    }
}

extension PictureTransition where Geometry: LayerGeometry {
    fileprivate func drawn(in stage: TransitionStage, to destination: Image?, separation: CGFloat, share: TransitionStage.Share) throws(RenderingError) -> InlinePass {
        let extent = SIMD2<Float>(stage.extent)
        let (record, field) = try posed(in: stage)
        let geometry = Geometry(of: record).bytes
        let capacity = Int(Int32.max) - MemoryLayout<effect_transition_scene>.stride
        try RenderingError.require(geometry.count <= capacity, .capacity(geometry.count, limit: capacity))
        let data = RecordRows([record.scene]).bytes + geometry
        let whole = CGSize(width: CGFloat(extent.x.rounded(.up)), height: CGFloat(extent.y.rounded(.up)))
        let image: Image =
            switch (field, destination) {
            case (nil, _): destination ?? EffectDraw.blank
            case (let field?, nil): Image(size: whole, colorMode: .extendedLinear) { context in context.draw(field, in: CGRect(origin: .zero, size: whole)) }
            case (let field?, let destination?):
                Image(size: CGSize(width: whole.width, height: 2 * whole.height), colorMode: .extendedLinear) { [fit = record.scene.frame.fit, surround = record.scene.frame.surround] context in
                    let cell = CGRect(origin: CGPoint(x: 0, y: whole.height), size: whole)
                    context.draw(field, in: CGRect(origin: .zero, size: whole))
                    context.clip(to: Path(cell))
                    let resolved = context.resolve(destination)
                    let source = resolved.size.width > 0 && resolved.size.height > 0 ? resolved.size : whole
                    let scale = shading_picture_fitted_scale(fit, packed_float2(whole), packed_float2(source))
                    let rect = cell.insetBy(dx: cell.width * (1 - 1 / CGFloat(scale.x)) / 2, dy: cell.height * (1 - 1 / CGFloat(scale.y)) / 2)
                    let straight = surround.w > 0 ? surround / surround.w : .zero
                    let outside = Color(.sRGBLinear, red: Double(straight.x), green: Double(straight.y), blue: Double(straight.z), opacity: Double(surround.w))
                    context.fill(Path(cell).subtracting(Path(rect)), with: .color(outside))
                    context.draw(resolved, in: rect)
                }
            }
        let pictured: Float =
            switch (destination, share) {
            case (.some, _): 1
            case (nil, .arriving): -1
            case (nil, .whole), (nil, .leaving): 0
            }
        let fields = TransitionFieldGrid.arguments(motion, guide?.input.grid, image: image, layout: .float3(pictured, Float(separation), Float(field == nil ? 0 : whole.height)))
        let shader = Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: Geometry.view), arguments: [.boundingRect, .data(data)] + fields)
        let reach = withUnsafePointer(to: record) { transition in unsafe effect_transition_reach(transition, extent) }
        return .layer(shader, maxSampleOffset: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y) + abs(separation)))
    }
}

extension TransitionFieldGrid {
    static func arguments(_ motion: Self?, _ guide: Self?, image: Image, layout: Shader.Argument) -> [Shader.Argument] {
        let grids = [motion, guide].flatMap { grid -> [Shader.Argument] in
            let values = grid?.samples.withUnsafeBufferPointer { samples in unsafe samples.withMemoryRebound(to: Float.self) { values in unsafe Array(values) } } ?? []
            return [.floatArray(values), .float2(Float(grid?.columns ?? 0), Float(grid?.rows ?? 0))]
        }
        return grids + EffectDraw.destinationColorProbes.map(Shader.Argument.color) + [.image(image), layout]
    }
}

extension ClosedRange<Float> { var ends: SIMD2<Float> { SIMD2(lowerBound, upperBound) } }
