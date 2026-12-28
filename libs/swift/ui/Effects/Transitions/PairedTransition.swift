public import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import Imaging
internal import Interface
internal import MemberwiseInit
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public nonisolated protocol PairedTransition: Transition, RenderedTransition, Equatable {
    associatedtype Geometry: LayerGeometry

    var drivers: EffectDriver { get }
    var authoredColors: Set<Color> { get }
    var duration: TimeInterval? { get }

    func picture(in stage: TransitionStage) -> PictureTransition<Geometry>
}

public struct TransitionStage: Sendable {
    internal enum Share: Sendable {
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

    internal var changes: Bool { progress > 0 && progress < 1 }
    internal var extent: SIMD2<Double> { SIMD2(Double(max(1, frame.bounds.width)), Double(max(1, frame.bounds.height))) }

    internal var frameNumber: UInt32 {
        let shown = (frame.context.time / (frame.context.frameTiming?.nominalInterval ?? 1.0 / 60)).rounded(.down)
        return UInt32(max(0, shown.truncatingRemainder(dividingBy: Double(UInt32.max))))
    }
}

@MemberwiseInit(.public) public struct TransitionFrame<Base: PairedTransition>: InlineSurfaceEffect {
    public var transition: Base
    public var progress: Double
    public var rate: Double? = nil
    public var destination: Image? = nil

    public var drivers: EffectDriver { transition.drivers }
    public var authoredColors: Set<Color> { transition.authoredColors }

    public func inlinePass(in frame: EffectFrame) -> InlinePass { transition.layer(in: TransitionStage(progress: progress, rate: rate, frame: frame), to: destination) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PictureTransition: PairedTransition, Transition where Geometry: LayerGeometry { public func picture(in _: TransitionStage) -> Self { self } }

extension PairedTransition {
    public var drivers: EffectDriver { [] }
    public var authoredColors: Set<Color> { [] }
    public var duration: TimeInterval? { nil }

    public func frame(at progress: Double, rate: Double? = nil, to destination: Image? = nil) -> TransitionFrame<Self> {
        TransitionFrame(transition: self, progress: progress, rate: rate, destination: destination)
    }

    public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) { try picture(in: pair.stage).encode(pair, into: &graph) }

    internal func layer(in stage: TransitionStage, to destination: Image? = nil, separation: CGFloat = 0, share: TransitionStage.Share = .whole) -> InlinePass {
        stage.frame.budget.prefersTransitionCrossfade
            ? PictureTransition<FlatGeometry>.crossfade.drawn(in: stage, to: destination, separation: separation, share: share)
            : picture(in: stage).drawn(in: stage, to: destination, separation: separation, share: share)
    }
}

internal func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

extension ClosedRange<Float> { internal var ends: SIMD2<Float> { SIMD2(lowerBound, upperBound) } }

// --- [DRAWING]

extension PictureTransition where Geometry: LayerGeometry {
    fileprivate func drawn(in stage: TransitionStage, to destination: Image?, separation: CGFloat, share: TransitionStage.Share) -> InlinePass {
        let (frame, extent) = (stage.frame, SIMD2<Float>(stage.extent))
        let record = stated(in: stage)
        let sheet = Geometry(of: record).bytes
        let records: [Shader.Argument] = [record.scene.data] + (sheet.isEmpty ? [] : [.data(sheet)])
        let whole = CGSize(width: CGFloat(extent.x.rounded(.up)), height: CGFloat(extent.y.rounded(.up)))
        let mask = stage.changes ? guide?.coverage?.picture(in: frame.bounds.size)?.image : nil
        let seen: [Shader.Argument] = [.float3(extent.x, extent.y, Float(frame.context.pixelLength)), .image(mask ?? EffectDraw.blank)]
        let lane: (function: String, size: CGSize, arguments: [Shader.Argument])? =
            switch (stage.changes ? record.waiting(over: extent) : nil, destination, mask) {
            case (let prisms?, _, _): ("effect_prism_delays_view", prisms, records + TransitionFieldGrid.arguments(guide?.grid) + seen)
            case (nil, .some, .some): ("effect_transition_guide_view", whole, [record.scene.data] + seen)
            default: nil
            }
        let image = lane.map { lane in packedLane(lane.function, lane.arguments, size: lane.size, above: destination, in: whole) } ?? destination ?? mask ?? EffectDraw.blank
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
                .image(image), .float3(pictured, Float(separation), Float(lane?.size.height ?? 0))
            ])
        let reach = withUnsafePointer(to: record) { transition in unsafe effect_transition_reach(transition, extent) }
        return .layer(shader, maxSampleOffset: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y) + abs(separation)))
    }
}

extension TransitionFieldGrid {
    fileprivate static func arguments(_ grid: Self?) -> [Shader.Argument] {
        [.floatArray((grid?.vectors ?? []).flatMap { vector in [vector.x, vector.y] }), .float2(Float(grid?.columns ?? 0), Float(grid?.rows ?? 0))]
    }
}

extension effect_transition_scene { fileprivate var data: Shader.Argument { .data(Data(elements: [self])) } }

extension effect_transition {
    fileprivate func waiting(over extent: SIMD2<Float>) -> CGSize? {
        let readsLayer = scene.wipe.influence > 0 && scene.wipe.guide.kind == .light
        let count = effect_transition_counted(prisms.count, extent)
        return geometry == .prisms && scene.timing.stagger > 0 && !readsLayer ? CGSize(width: CGFloat(max(1, count.x)), height: CGFloat(max(1, count.y))) : nil
    }
}

private func packedLane(_ function: String, _ arguments: [Shader.Argument], size: CGSize, above destination: Image?, in whole: CGSize) -> Image {
    let picture = destination == nil ? .zero : whole
    var shader = Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: function), arguments: arguments)
    shader.dithersColor = false
    let shading = GraphicsContext.Shading.shader(shader)
    return Image(size: CGSize(width: max(size.width, picture.width), height: size.height + picture.height), colorMode: .extendedLinear) { context in
        context.fill(Path(CGRect(origin: .zero, size: size)), with: shading, style: FillStyle(antialiased: false))
        switch destination {
        case let image?: context.draw(image, in: CGRect(origin: CGPoint(x: 0, y: size.height), size: picture))
        case nil: ()
        }
    }
}
