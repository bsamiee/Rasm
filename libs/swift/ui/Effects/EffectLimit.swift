internal import EffectsLayout
public import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum PictureFunction: String, EffectFunction {
    case picture = "effect_image"

    var textureName: String? { rawValue }
    var usage: Shader.UsageType { .colorEffect }
}

internal enum EffectAmount: Equatable, Sendable {
    case even(Double)
    case following(Following)
}

public struct EffectLimit: Equatable, Sendable {
    internal struct Stated: Sendable {
        let limit: EffectLimit
        var raster: Coverage.Raster? = nil

        func amount(in frame: EffectFrame) throws(RenderingError) -> EffectAmount {
            let drawn = try raster.map { raster throws(RenderingError) in try raster.amount(for: limit.coverage) }
            return Varying(limit.mix, follows: limit.coverage, least: limit.least).amount(in: frame, drawn: drawn)
        }
    }

    public let coverage: Coverage
    public let least: Double
    public let mix: Double
    public let blend: Blending_mode_code
    public let space: BlendingSpace
    public let keepsReach: Bool

    public init(coverage: Coverage = .whole, least: Double = 0, mix: Double = 1, blend: Blending_mode_code = .blending_mode_code_normal, space: BlendingSpace = .display(), keepsReach: Bool = false) {
        self.coverage = coverage
        self.least = least.isFinite ? min(max(least, 0), 1) : 0
        self.mix = mix.isFinite ? min(max(mix, 0), 1) : 0
        self.blend = blend
        self.space = space
        self.keepsReach = keepsReach
    }
}

public struct Limited<Base: Effect>: Effect {
    public let base: Base
    public let limit: EffectLimit

    public var drivers: EffectDriver { base.drivers.union(limit.coverage.drivers) }
    public var authoredColors: Set<Color> { base.authoredColors }
    public var degradesOnReduceTransparency: Bool { base.degradesOnReduceTransparency }
    public var withoutFlashes: Self { Self(base: base.withoutFlashes, limit: limit) }
    public var withoutTransparency: Self { Self(base: base.withoutTransparency, limit: limit) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Effect {
    public func limited(
        to coverage: Coverage = .whole, least: Double = 0, mix: Double = 1, blend: Blending_mode_code = .blending_mode_code_normal, space: BlendingSpace = .display(), keepsReach: Bool = false
    ) -> Limited<Self> { Limited(base: self, limit: EffectLimit(coverage: coverage, least: least, mix: mix, blend: blend, space: space, keepsReach: keepsReach)) }
}

// --- [AMOUNTS]

extension EffectAmount {
    internal var control: (value: Double, following: Following?) {
        switch self {
        case .even(let value): (value, nil)
        case .following(let following): (1, following)
        }
    }

    internal var field: Field {
        switch self {
        case .even(let value): .value(Float(value))
        case .following(let following): following.answered
        }
    }

    internal func scaled(from start: Double, to end: Double) -> Self {
        switch self {
        case .even(let share): .even(start + (end - start) * share)
        case .following(let following): .following(following.scaled(from: start, to: end))
        }
    }
}

// --- [SHARES]

extension EffectTextures {
    public func share(of value: Varying = 1, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> EffectShare {
        let read = value.follows?.readsPicture == true ? picture : nil
        let drawn = try read.map { picture throws(RenderingError) in try Coverage.Raster(picture).amount(for: value.follows) }
        let own = Varying(1, follows: value.follows, least: value.least).amount(in: frame, drawn: drawn)
        let whole = value.value.isFinite ? value.value : 0
        return switch (own, try limit?.whole(in: frame, into: &graph).amount(in: frame) ?? .even(1)) {
        case (.even(let own), .even(let limit)): EffectShare(value: whole * own * limit)
        case (let own, let limit): EffectShare(value: whole, picture: try written(own.field.combined(.product, with: limit.field), in: frame, into: &graph))
        }
    }

    private func written(_ field: Field, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let share = try graph.effectTexture(like: destination, format: .r16Float, label: "Effects.Share")
        let content = try field.readsContent ? FieldPicture.texture(lightened(in: frame.context, into: &graph), holds: .color) : nil
        let margin = frame.margin
        let box = FieldBox(frame.bounds.size.extent + margin.lowHalf + margin.highHalf, at: -margin.lowHalf)
        let passes = try Pass.fields([FieldTarget(field, into: share)], over: box, extent: frame.bounds.size.extent, time: frame.context.time, content: content).passes
        try EffectLibrary.encode(passes, into: &graph, label: "Effects.Share")
        return share
    }

    private func lightened(in context: EffectContext, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let source = try content()
        let light = try graph.effectTexture(like: source, format: .rgba16Float, label: "Effects.Share.Light")
        let mapping = ImagePresentation.ColorMapping(
            from: metal_pixel_encoding(space: context.destination.stored(in: source.pixelFormat)), to: metal_pixel_encoding(space: .extendedLinearSRGB, alpha: .straight))
        try graph.encode(ImagePresentation.copy(source, into: light, color: mapping))
        return light
    }

    internal func settledLimit(in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> EffectLimit.Stated? {
        switch try (limit, limit?.amount(in: frame)) {
        case (let stated?, .following(let following)?) where following.field.readsContent:
            let raster = try Coverage.Raster(written(following.answered, in: frame, into: &graph))
            return EffectLimit.Stated(limit: EffectLimit(blend: stated.limit.blend, space: stated.limit.space, keepsReach: stated.limit.keepsReach), raster: raster)
        case (let stated, _): return stated
        }
    }

    internal func mixed(in frame: EffectFrame, into graph: inout PassGraph, _ draw: (Self, EffectFrame, inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) {
        switch limit {
        case nil: try draw(self, frame, &graph)
        case let limit?:
            let source = try content()
            let (space, form) = (frame.context.destination, frame.context.destination.stored(in: source.pixelFormat))
            let altered = try graph.effectTexture(like: destination, format: destination.pixelFormat.working, label: "Effects.Limited", usage: [.shaderRead, .shaderWrite, .renderTarget])
            let working = frame.with(context: frame.context.withTime(frame.context.time, destination: form))
            try draw(Self(source: source, picture: picture, destination: altered, session: session), working, &graph)
            let isAlike = form == space.stored(in: destination.pixelFormat)
            let under = try isAlike ? source : graph.effectTexture(like: destination, label: "Effects.Limited.Source")
            try graph.transferEffect(source, into: under, context: frame.context)
            try EffectDraw(PictureFunction.picture, effect_image(encoding: form.displayEncoding)).encode(
                source: under, destination: destination, in: frame, into: &graph, image: .texture(altered), limit: limit)
        }
    }
}

extension EffectLimit.Stated {
    fileprivate func whole(in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Self {
        try Self(limit: limit, raster: raster.map { raster throws(RenderingError) in try raster.whole(in: frame.context, into: &graph) })
    }
}

// --- [LIMITED_VIEWS]

extension Limited: Equatable where Base: Equatable {}

extension Limited: SurfaceEffect where Base: DrawnEffect {
    public var resolvesOverTime: Bool { base.resolvesOverTime }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let passes = base.passes(context: context, budget: budget)
        let surfaces = passes.compactMap { pass -> EffectPass? in
            switch pass {
            case .inline: nil
            case .surface(let placement, let configuration, let cadence, let pipelines, _, let encode):
                .surface(placement, configuration: configuration, cadence: cadence, pipelines: pipelines, within: limit, encode: encode)
            }
        }
        let steps = limit.coverage.needsLight ? 1 : base.count(context: context, budget: budget)
        let inline: [EffectPass] = (0..<(passes.count > surfaces.count ? steps : 0)).map { index in
            .inline { frame in
                let draw = steps == 1 ? base.draw(in: frame) : base.draws(in: frame)[index]
                return draw.limited(by: limit).inline(in: frame, passes: steps)
            }
        }
        return inline + surfaces
    }
}

extension Limited: InlineSurfaceEffect where Base: DrawnEffect { public func inlinePass(in frame: EffectFrame) -> InlinePass { base.draw(in: frame).limited(by: limit).inline(in: frame) } }

extension Limited: FiniteSurfaceEffect where Base: DrawnEffect {
    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { limit.coverage.drivers.contains(.clock) ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
}

// --- [LIMITED_TEXTURES]

extension Limited: ComputeEffect, MaskedEffect where Base: ComputeEffect {
    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.unmasked.content()
        try textures.destination.requireExtent(of: [source])
        let reads = [source, textures.picture, textures.mask?.texture].compactMap(\.self)
        try RenderingError.require(([textures.destination] + reads).allSatisfy { $0.device === textures.session.device } && textures.session.device === graph.commandQueue.device, .sameDevice)
        func rendered() throws(RenderingError) -> any MTLTexture {
            let overlaps = reads.contains { StorageIdentity.overlaps($0, textures.destination) }
            let target = try overlaps ? graph.effectTexture(like: textures.destination, label: "Effects.Limited.Destination") : textures.destination
            let limited = textures.limited(by: EffectLimit.Stated(limit: limit, raster: textures.mask), into: target)
            switch base.appliesLimit && !(limit.keepsReach && base is any RenderedEffect) {
            case true: try base.encode(limited, in: frame, into: &graph)
            case false: try limited.mixed(in: frame, into: &graph) { textures, frame, graph throws(RenderingError) in try base.encode(textures, in: frame, into: &graph) }
            }
            return target
        }
        let result = try limit.mix > 0 ? rendered() : source
        try graph.transferEffect(result, into: textures.destination, context: frame.context)
    }
}
