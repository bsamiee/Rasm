public import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import Imaging
internal import Interface
internal import MemberwiseInit
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public nonisolated protocol PairedTransition: Transition, RenderedTransition, Equatable {
    associatedtype Geometry: LayerGeometry

    var drivers: EffectDriver { get }
    var authoredColors: [EffectColor] { get }
    var duration: TimeInterval? { get }

    func duration(in size: CGSize) -> TimeInterval?
    func picture(in stage: TransitionStage) -> PictureTransition<Geometry>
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

    public func share(of rect: CGRect) -> SIMD4<Float> {
        let origin = SIMD2(Double(rect.minX - frame.bounds.minX), Double(rect.minY - frame.bounds.minY)) / extent
        let size = SIMD2(Double(rect.width), Double(rect.height)) / extent
        return SIMD4(lowHalf: SIMD2<Float>(origin), highHalf: SIMD2<Float>(size))
    }

    var changes: Bool { progress > 0 && progress < 1 }
    var extent: SIMD2<Double> { SIMD2(Double(max(1, frame.bounds.width)), Double(max(1, frame.bounds.height))) }

    var frameNumber: UInt32 { frame.context.period(1 / (frame.context.frameTiming?.nominalInterval ?? 1.0 / 60)) }
}

@MemberwiseInit(.public) public struct TransitionFrame<Base: PairedTransition>: InlineSurfaceEffect, ComputeEffect, UnkeptEffect {
    public var transition: Base
    public var progress: Double
    public var rate: Double? = nil
    public var destination: FieldPicture? = nil

    public var drivers: EffectDriver { transition.drivers.union(destination?.drivers ?? []) }
    public var authoredColors: [EffectColor] { transition.authoredColors }

    private func stage(in frame: EffectFrame) -> TransitionStage { TransitionStage(progress: progress, rate: rate, frame: frame) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { transition.refusals(in: stage(in: frame)) }

    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        switch Result(catching: { () throws(RenderingError) in try destination.flatMap { picture throws(RenderingError) in try PackedPictures([picture.holding(.color)], in: frame).image } }) {
        case .success(let image): transition.layer(in: stage(in: frame), to: image)
        case .failure(let refusal): .unsupported(refusal)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let pixels = shading_color_pixel(space: frame.context.destination)
        let arriving = try graph.texture(of: destination, as: pixels, over: textures, in: frame)
        try transition.encode(
            from: textures.content(), progress: progress, rate: rate, into: textures.destination, graph: &graph, to: arriving, pixels: (source: pixels, destination: pixels, output: pixels), in: frame)
    }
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
        stage.frame.budget.prefersTransitionCrossfade
            ? PictureTransition<FlatGeometry>.crossfade.drawn(in: stage, to: destination, separation: separation, share: share)
            : picture(in: stage).drawn(in: stage, to: destination, separation: separation, share: share)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PictureTransition: PairedTransition, Transition where Geometry: LayerGeometry { public func picture(in _: TransitionStage) -> Self { self } }

func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

extension ClosedRange<Float> { var ends: SIMD2<Float> { SIMD2(lowerBound, upperBound) } }

// --- [DRAWING]

extension PictureTransition {
    func posed(in stage: TransitionStage) -> (record: effect_transition, field: Image?) {
        let guided: Result<Image?, RenderingError> = Result { () throws(RenderingError) in try stage.changes ? guide?.field?.image(in: stage.frame) : nil }
        var record = held(in: stage)
        switch guided {
        case .success(let image): return (record, image)
        case .failure:
            record.scene.wipe.influence = 0
            return (record, nil)
        }
    }
}

extension PictureTransition where Geometry: LayerGeometry {
    fileprivate func drawn(in stage: TransitionStage, to destination: Image?, separation: CGFloat, share: TransitionStage.Share) -> InlinePass {
        let extent = SIMD2<Float>(stage.extent)
        let (record, field) = posed(in: stage)
        let sheet = Geometry(of: record).bytes
        let records: [Shader.Argument] = [record.scene.data] + (sheet.isEmpty ? [] : [.data(sheet)])
        let whole = CGSize(width: CGFloat(extent.x.rounded(.up)), height: CGFloat(extent.y.rounded(.up)))
        let image = field.map { field in field.packed(above: destination, in: whole) } ?? destination ?? EffectDraw.blank
        let pictured: Float =
            switch (destination, share) {
            case (.some, _): 1
            case (nil, .arriving): -1
            case (nil, .whole), (nil, .leaving): 0
            }
        let fields: [Shader.Argument] = TransitionFieldGrid.arguments(motion) + TransitionFieldGrid.arguments(guide?.grid)
        let shader = Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: Geometry.view),
            arguments: [.boundingRect] + records + fields + EffectDraw.destinationColorProbes.map(Shader.Argument.color) + [
                .image(image), .float3(pictured, Float(separation), Float(field == nil ? 0 : whole.height))
            ])
        let reach = withUnsafePointer(to: record) { transition in unsafe effect_transition_reach(transition, extent) }
        return .layer(shader, maxSampleOffset: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y) + abs(separation)))
    }
}

extension TransitionFieldGrid {
    static func arguments(_ grid: Self?) -> [Shader.Argument] {
        [.floatArray((grid?.samples ?? []).flatMap { value in [value.x, value.y, value.z, value.w] }), .float2(Float(grid?.columns ?? 0), Float(grid?.rows ?? 0))]
    }
}

extension effect_transition_scene { var data: Shader.Argument { .data(RecordRows([self]).bytes) } }

extension Image {
    fileprivate func packed(above destination: Image?, in size: CGSize) -> Image {
        Image(size: CGSize(width: size.width, height: size.height * (destination == nil ? 1 : 2)), colorMode: .extendedLinear) { context in
            context.draw(self, in: CGRect(origin: .zero, size: size))
            switch destination {
            case let image?: context.draw(image, in: CGRect(origin: CGPoint(x: 0, y: size.height), size: size))
            case nil: ()
            }
        }
    }
}
