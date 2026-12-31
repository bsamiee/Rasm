internal import Algorithms
public import Containers
public import CoreGraphics
internal import Encoding
public import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PASSES]

public enum InlinePass: Sendable {
    case color(Shader)
    case distortion(Shader, maxSampleOffset: CGSize, spread: CGSize? = nil)
    case layer(Shader, maxSampleOffset: CGSize, spread: CGSize? = nil)
    case gaussianBlur(radius: CGFloat)
    case disabled
    case awaitingField(String)
    case unsupported(RenderingError)

    var configuration: (shader: Shader, reach: CGSize, usage: Shader.UsageType)? {
        switch self {
        case .color(let shader): (shader, .zero, .colorEffect)
        case .distortion(let shader, let reach, _): (shader, reach, .distortionEffect)
        case .layer(let shader, let reach, _): (shader, reach, .layerEffect)
        case .gaussianBlur, .disabled, .awaitingField, .unsupported: nil
        }
    }

    var refusal: RenderingError? {
        switch self {
        case .unsupported(let refusal): refusal
        case .color, .distortion, .layer, .gaussianBlur, .disabled, .awaitingField: nil
        }
    }

    var isSettled: Bool {
        switch self {
        case .color, .distortion, .layer, .gaussianBlur, .disabled: true
        case .awaitingField, .unsupported: false
        }
    }

    var spread: CGSize {
        switch self {
        case .distortion(_, let reach, let spread), .layer(_, let reach, let spread): spread ?? reach
        case .gaussianBlur(let radius): .square(Float(radius) * 3)
        case .color, .disabled, .awaitingField, .unsupported: .zero
        }
    }

    func checked(within canvas: CGSize? = nil) -> Self {
        let stated: [CGSize] =
            switch self {
            case .distortion(_, let reach, let spread), .layer(_, let reach, let spread): [reach, spread ?? reach]
            case .gaussianBlur(let radius): [CGSize(width: radius, height: radius)]
            case .color, .disabled, .awaitingField, .unsupported: []
            }
        let held = stated.map { extent in canvas.map { canvas in CGSize(width: min(extent.width, canvas.width), height: min(extent.height, canvas.height)) } ?? extent }
        return switch self {
        case _ where !stated.allSatisfy { extent in extent.width >= 0 && extent.height >= 0 }: .unsupported(.unmet(.parameters))
        case _ where !held.allSatisfy { extent in extent.width.isFinite && extent.height.isFinite }: .unsupported(.samplingExtent)
        case .distortion(let shader, _, _): .distortion(shader, maxSampleOffset: held[0], spread: held[1])
        case .layer(let shader, _, _): .layer(shader, maxSampleOffset: held[0], spread: held[1])
        case .color, .gaussianBlur, .disabled, .awaitingField, .unsupported: self
        }
    }
}

public enum EffectPass: Sendable {
    public enum Placement: Hashable, Sendable {
        case background
        case overlay
    }

    public enum Cadence: Equatable, Hashable, Sendable {
        case display
        case demand
        case request(UUID?)

        func resolved(in budget: EffectBudget) -> Self { self == .display && budget.isPaused ? .demand : self }
    }

    case inline(@Sendable (EffectFrame) -> InlinePass)
    case draws([EffectDraw])
    case surface(
        Placement = .background, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: Cadence = .display, pipelines: Set<EffectLibrary.Pipeline> = [],
        within: EffectLimit? = nil, encode: @MainActor @Sendable (EffectTextures, EffectFrame, inout PassGraph) throws(RenderingError) -> Void)
}

extension EffectPass {
    static func drawn(by effect: some ComputeEffect) -> Self {
        .surface(.overlay, configuration: .init(drawableAccess: .shaderReadWrite)) { textures, frame, graph throws(RenderingError) in try graph.encode(effect, textures, in: frame) }
    }

    var isInline: Bool {
        switch self {
        case .inline, .draws: true
        case .surface: false
        }
    }

    var placement: Placement? {
        switch self {
        case .inline, .draws: nil
        case .surface(let placement, _, _, _, _, _): placement
        }
    }

    func mask(in frame: EffectFrame) -> InlinePass? {
        switch self {
        case .surface(_, _, _, _, let limit?, _) where limit.blend != .normal || limit.mix.follows?.field.readsContent == true: .unsupported(.dependentLimit)
        case .surface(_, _, _, _, let limit?, _): limit.mix.follows.map { mask in frame.isMeasured ? FieldPreview(mask).inlinePass(in: frame) : .disabled }
        case .inline, .draws, .surface: nil
        }
    }

    func lowered(in frame: EffectFrame) -> (steps: [InlinePass], canvas: CGRect) {
        let whole = frame.canvas ?? frame.bounds
        let steps: [(EffectFrame) -> InlinePass] =
            switch self {
            case .inline(let draw): [{ frame in draw(frame).checked(within: frame.readable) }]
            case .draws(let draws): draws.steps
            case .surface: []
            }
        let placed = steps.reductions((step: InlinePass.disabled, canvas: whole)) { last, step in
            let step = frame.isMeasured ? step(frame.over(last.canvas)) : .disabled
            let (dx, dy) = (-step.spread.width, -step.spread.height)
            return (step, last.canvas.union(last.canvas.insetBy(dx: dx, dy: dy).intersection(frame.bounds.insetBy(dx: dx, dy: dy))))
        }
        let shown = placed.dropFirst().map(\.step)
        return shown.allSatisfy(\.isSettled) ? (shown, placed.last?.canvas ?? whole) : (shown.map { step in step.isSettled ? .disabled : step }, whole)
    }
}

// --- [PROTOCOLS]

public protocol Effect: Ranged<EffectFrame>, Codable, Editable, Sendable {
    var drivers: EffectDriver { get }
    var authoredColors: [EffectColor] { get }
    var degradesOnReduceTransparency: Bool { get }
    var withoutFlashes: Self { get }
    var withoutTransparency: Self { get }
}

public protocol SurfaceEffect: Effect, Equatable {
    var resolvesOverTime: Bool { get }

    func passes(in frame: EffectFrame) -> [EffectPass]
}

public protocol InlineSurfaceEffect: SurfaceEffect { func inlinePass(in frame: EffectFrame) -> InlinePass }

public protocol ComputeEffect: Effect {
    var appliesLimit: Bool { get }

    func sourceTime(at time: Double) -> Double
    func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach
    func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError)
}

protocol LayerEffect: ComputeEffect {}

public protocol EffectGroup: Effect { var parts: [any Effect] { get } }

protocol FiniteSurfaceEffect: SurfaceEffect { func animationWindows(in frame: EffectFrame) -> [Range<Double>]? }

extension Effect {
    public var drivers: EffectDriver { [] }
    public var authoredColors: [EffectColor] { [] }
    public var degradesOnReduceTransparency: Bool { false }
    public var withoutFlashes: Self { self }
    public var withoutTransparency: Self { self }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { [] }

    func settled(in context: EffectContext) -> Self { context.reduceTransparency ? withoutTransparency : self }

    func isEnabled(context: EffectContext, budget: EffectBudget) -> Bool {
        let parts = (self as? any EffectGroup)?.parts ?? []
        let isShown = parts.isEmpty ? !(context.reduceTransparency && degradesOnReduceTransparency) : parts.contains { part in part.isEnabled(context: context, budget: budget) }
        return isShown && budget.permitsShaders && !(self is UnreadEffect)
    }
}

extension SurfaceEffect {
    public var resolvesOverTime: Bool { false }

    func matches(_ other: any SurfaceEffect) -> Bool { self == other as? Self }

    func windows(in frame: EffectFrame) -> [Range<Double>]? { drivers.contains(.clock) ? (self as? any FiniteSurfaceEffect)?.animationWindows(in: frame) : [] }
}

extension InlineSurfaceEffect { public func passes(in _: EffectFrame) -> [EffectPass] { [.inline(inlinePass(in:))] } }

extension ComputeEffect {
    public var appliesLimit: Bool { false }

    public func sourceTime(at time: Double) -> Double { time }

    public func reach(in _: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { .whole }
}

extension EffectGroup {
    public var drivers: EffectDriver { EffectDriver(parts.map { part in part.drivers }) }
    public var authoredColors: [EffectColor] { parts.flatMap { part in part.authoredColors } }
    public var degradesOnReduceTransparency: Bool { parts.contains { part in part.degradesOnReduceTransparency } }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { parts.flatMap { part in part.refusals(in: frame) } }
}

extension EffectGroup where Self: SurfaceEffect { public var resolvesOverTime: Bool { parts.contains { part in (part as? any SurfaceEffect)?.resolvesOverTime == true } } }

extension EffectGroup where Self: ComputeEffect {
    public func sourceTime(at time: Double) -> Double { parts.reversed().reduce(time) { time, part in (part as? any ComputeEffect)?.sourceTime(at: time) ?? time } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    public mutating func encode(_ stated: some ComputeEffect, _ textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) {
        let effect = stated.settled(in: frame.context)
        try textures.admit(on: commandQueue.device)
        switch (effect.isEnabled(context: frame.context, budget: frame.budget), textures.source) {
        case (true, _): try looped(effect, textures, in: frame)
        case (false, let source?): try transferEffect(source, into: textures.destination, context: frame.context)
        case (false, nil): try clearEffect(textures.destination)
        }
    }
}

// --- [REFUSALS]

extension RenderingError {
    public static let samplingExtent = Self.refused(.init(.unsupported, stating: "This effect reads farther than a layer of a view reaches. A texture has no such limit"))
    public static let distinctImages = Self.refused(.init(.unsupported, stating: "A view hands an effect one image, and this effect states several"))
    public static let textureInputs = Self.refused(.init(.unsupported, stating: "A view hands an effect no textures. State the picture as an image, or draw this effect into a texture"))
    static let dependentLimit = Self.refused(.init(.unsupported, at: "limits", stating: "Several steps on a view keep no original to mix with. Limit one step, or draw this effect into a texture"))

    static func require(none refusal: Refusal?) throws(Self) { try refusal.map(Self.refused)?.raise() }

    static func require(count: Int, within limits: ClosedRange<Int>, at place: String, of rows: String? = nil) throws(Self) {
        try require(none: Refusal.count(count, within: limits, at: place, of: rows))
    }
}

extension RenderingError.Refusal {
    static func count(_ count: Int, within limits: ClosedRange<Int>, at place: String, of rows: String? = nil) -> Self? {
        limits.contains(count) ? nil : Self(Double(count), outside: Double(limits.lowerBound)...Double(limits.upperBound), at: place, titled: "The number of \(rows ?? place)")
    }
}
