internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol DrawnEffect: InlineSurfaceEffect, ComputeEffect {
    func draw(in frame: EffectFrame) -> EffectDraw

    func draws(in frame: EffectFrame) -> [EffectDraw]
}

public protocol RenderedEffect: DrawnEffect {}

extension DrawnEffect {
    public var appliesLimit: Bool { true }

    public func draws(in frame: EffectFrame) -> [EffectDraw] { [draw(in: frame)] }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { refusals(of: draws(in: frame)) }

    internal func refusals(of draws: [EffectDraw]) -> [RenderingError.Refusal] { draws.flatMap(\.refusals).uniqued(on: \.place) }

    internal func inlinePasses(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let count = draws(in: EffectFrame(size: CGSize(width: 1, height: 1), context: context, budget: budget)).count
        return (0..<count).map { index in .inline { frame in count == 1 ? inlinePass(in: frame) : (draws(in: frame).dropFirst(index).first ?? .unchanged).inline(in: frame, passes: count) } }
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { inlinePasses(context: context, budget: budget) }

    public func inlinePass(in frame: EffectFrame) -> InlinePass { draw(in: frame).inline(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try encode(draws(in: frame), textures, in: frame, into: &graph)
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try reach(of: draws(in: frame), in: frame) }

    internal func reach(of draws: [EffectDraw], in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        try draws.map { draw throws(RenderingError) in try draw.reach(in: frame, passes: draws.count) }.reduce(PictureWindows.Reach.none, +)
    }

    internal func encode(_ stated: [EffectDraw], _ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let draws = stated.isEmpty ? [.unchanged] : stated
        let limit = try draws.count > 1 ? textures.settledLimit(in: frame, into: &graph) : textures.limit
        let targets = try draws.dropLast().map { _ throws(RenderingError) in try graph.effectTexture(like: textures.destination, label: "Effects.Step") } + [textures.destination]
        _ = try zip(draws, zip([source] + targets, targets)).map { draw, ends throws(RenderingError) in
            try draw.encode(textures.with { step in (step.source, step.destination, step.limit) = (ends.0, ends.1, limit) }, in: frame, passes: draws.count, into: &graph)
        }
    }
}

extension RenderedEffect {
    public var appliesLimit: Bool { false }

    public func reach(in _: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { .whole }
}

public struct EffectDraw: Sendable {
    internal struct Function: Hashable, Sendable {
        let view: String
        let kernel: String
        let bundle: ShaderBundle
        let usage: Shader.UsageType
        let dithers: Bool
    }

    internal static let unchanged = Self(effect_image())
    internal static let plain = Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: unchanged.function.view), arguments: [])
    internal static let blank =
        unsafe CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast))?.makeImage()
        .map { image in Image(decorative: image, scale: 1) } ?? Image(systemName: "square")
    internal static let destinationColorProbes = [Color(.sRGBLinear, white: 0.25), Color(.sRGBLinear, red: 1, green: 0, blue: 0)]

    internal let function: Function
    private var authored: AuthoredRecord
    private let colors: [SIMD4<Float>]
    private let picture: FieldPicture?
    private let reach: CGSize
    private let spread: CGSize
    private let reads: [any MTLTexture]
    internal let needsTextures: Bool
    private let time: Double?
    private var limit: EffectLimit?
    private var refusal: RenderingError?
    private var stated: [RenderingError.Refusal] = []
    internal var edges: (across: shading_texture_wrap, down: shading_texture_wrap) = (.clamp, .clamp)

    internal var record: Data { authored.bytes }
}

extension EffectDraw {
    public init<Record: BitwiseCopyable>(
        _ record: Record, in bundle: ShaderBundle = EffectLibrary.bundle, members: [FieldMember<Record>] = [], payload: RecordRows = RecordRows(), colors: [SIMD4<Float>] = [],
        picture: FieldPicture? = nil, reach: CGSize? = nil, spread: CGSize? = nil, reads: [any MTLTexture] = [], time: Double? = nil, dithers: Bool = false, refusal: RenderingError? = nil,
        refusals: [RenderingError.Refusal] = []
    ) {
        self.init(
            authored: AuthoredRecord(record, members).followed(by: payload), in: bundle, colors: colors, picture: picture, reach: reach, spread: spread, reads: reads, time: time,
            dithers: dithers, refusal: refusal)
        stated = refusals
    }

    internal init(
        authored: AuthoredRecord, in bundle: ShaderBundle = EffectLibrary.bundle, colors: [SIMD4<Float>] = [], picture: FieldPicture? = nil, reach: CGSize? = nil, spread: CGSize? = nil,
        reads: [any MTLTexture] = [], needsTextures: Bool = false, time: Double? = nil, dithers: Bool = false, refusal: RenderingError? = nil
    ) {
        self.init(
            function: Function(view: "\(authored.name)_view", kernel: authored.name, bundle: bundle, usage: reach == nil ? .colorEffect : .layerEffect, dithers: dithers), authored: authored,
            colors: colors, picture: picture, reach: reach ?? .zero, spread: spread ?? reach ?? .zero, reads: reads, needsTextures: needsTextures || !reads.isEmpty, time: time, limit: nil,
            refusal: refusal)
    }

    internal func limited(by outer: EffectLimit) -> Self {
        var copy = self
        copy.limit = limit?.within(outer) ?? outer
        return copy.limit?.mix.value == 0 ? .unchanged : copy
    }

    internal var refusals: [RenderingError.Refusal] { [refusal?.refusal].compactMap(\.self) + stated + authored.refusals }

    internal func holds(_ record: String) -> Bool { authored.name == record }

    internal func layout(of record: String) -> RecordLayout? { holds(record) ? authored.layout : nil }

    internal func driven(by member: AuthoredRecord.Member, of record: String) -> Self {
        var copy = self
        switch (holds(record), function == Self.unchanged.function) {
        case (true, _): copy.authored = authored.adding(member)
        case (false, true): ()
        case (false, false): copy.refusal = .refused(.init(.unknown, at: record, stating: "This effect draws \(authored.name) in place of the record named"))
        }
        return copy
    }

    // --- [LOWERING]

    private struct Placed {
        let placement: effect_placement
        let record: Data
        let chain: Data
        let pictures: [FieldPicture]
        let reach: CGFloat

        func function(_ name: String) -> String { chain.isEmpty ? name : "\(name)_varied" }
    }

    private func placed(
        in frame: EffectFrame, passes: Int, on isTexture: Bool = false, encoding: shading_color_encoding = .init(), limit outer: EffectLimit? = nil, isSketched: Bool = false,
        preparing prepare: (Field) throws(RenderingError) -> Field? = { _ throws(RenderingError) in nil }
    ) throws(RenderingError) -> Placed {
        let limit = limit?.within(outer) ?? outer ?? EffectLimit()
        let now = time ?? frame.context.time
        let placement = effect_placement(
            mix: Float(limit.mix.value), masked: limit.mix.control == nil ? 0 : 1, keeps_reach: limit.keepsReach ? 1 : 0, reads: UInt32(frame.reads(passes: passes)),
            blending: limit.space.blending(limit.blend), margin: frame.margin, spread: SIMD2(Float(spread.width), Float(spread.height)), time: Float(now), shutter: 0,
            pixel: Float(frame.context.pixelLength), encoding: encoding, image: 0, chain: 0, across: edges.across, down: edges.down, backing: .white, apart: 0)
        let heading = AuthoredRecord(placement, limit.mix.members(at: \.mix))
        switch (heading.refusals + refusals).first(where: { refusal in refusal.reason == .invalid }) {
        case let refusal?: throw .refused(refusal)
        case nil: ()
        }
        let lowered = try authored.lowered(behind: heading, under: FieldConditions(extent: frame.bounds.size.extent, time: now, isSketched: isSketched), types: .keys, preparing: prepare)
        let pictures = lowered.pictures + [picture].compactMap(\.self).filter { picture in isTexture || !lowered.pictures.contains(picture) }
        var settled = lowered.heading(as: effect_placement.self)
        settled.image = picture.flatMap { picture in pictures.lastIndex(of: picture) }.map { index in UInt32(index + 1) } ?? 0
        return Placed(placement: settled, record: lowered.bytes, chain: lowered.chain, pictures: pictures, reach: CGFloat(lowered.reach))
    }

    // --- [DRAWING]

    private func placed(viewing frame: EffectFrame, passes: Int) throws(RenderingError) -> Placed {
        switch (refusal, needsTextures) {
        case (let refusal?, _): throw refusal
        case (nil, true): throw .textureInputs
        case (nil, false): return try placed(in: frame, passes: passes)
        }
    }

    private func shader(_ placed: Placed, in frame: EffectFrame, from window: CGPoint?) throws(RenderingError) -> Shader {
        let layer = frame.bounds
        let bounds = window.map { window in Shader.Argument.float4(layer.minX - window.x, layer.minY - window.y, layer.width, layer.height) } ?? .boundingRect
        let packed = try PackedPictures(placed.pictures, in: frame)
        let palette = Self.destinationColorProbes + colors.map(EffectContext.color(inLinearDisplayP3:))
        var shader = Shader(
            function: ShaderFunction(library: .bundle(function.bundle.resources), name: placed.function(function.view)),
            arguments: [bounds, .data(placed.record), .colorArray(palette), .image(packed.image ?? Self.blank), .data(placed.placement.laid(packed.parts, chain: placed.chain))])
        shader.dithersColor = function.dithers
        return shader
    }

    private func shown(in frame: EffectFrame, passes: Int) throws(RenderingError) -> InlinePass {
        let placed = try placed(viewing: frame, passes: passes)
        let most = frame.window.flatMap { _ in frame.canvas?.size } ?? CGSize(width: CGFloat.infinity, height: CGFloat.infinity)
        let extent = CGSize(width: min(max(reach.width, spread.width) + placed.reach, most.width), height: min(max(reach.height, spread.height) + placed.reach, most.height))
        let shader = try shader(placed, in: frame, from: frame.window)
        return switch function.usage {
        case _ where !extent.width.isFinite || !extent.height.isFinite: throw .samplingExtent
        case .layerEffect: .layer(shader, maxSampleOffset: extent, spread: spread)
        case _ where placed.reach > 0 || spread != .zero: throw .samplingExtent
        default: .color(shader)
        }
    }

    public func inline(in frame: EffectFrame = EffectFrame(size: .zero), passes: Int = 1) -> InlinePass {
        let waits = SubmissionWaits(showsEarlier: true)
        defer { frame.grids?.refresh(after: waits) }
        return switch Result(catching: { () throws(RenderingError) in try waits.collecting { () throws(RenderingError) in try shown(in: frame, passes: passes) } }) {
        case .success(let pass): pass
        case .failure(.unmet(.measuredField)) where frame.grids != nil: .disabled
        case .failure(let refusal): .unsupported(refusal)
        }
    }

    internal func image(in frame: EffectFrame) throws(RenderingError) -> Image {
        let size = frame.bounds.size
        let shader = try shader(placed(viewing: frame, passes: 1), in: frame, from: frame.bounds.origin)
        return Image(size: size, colorMode: .extendedLinear) { context in
            context.addFilter(.colorShader(shader))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
        }
    }

    // --- [ENCODING]

    internal func reach(in frame: EffectFrame, passes: Int = 1) throws(RenderingError) -> PictureWindows.Reach {
        var isUnbounded = false
        let placed = try placed(in: frame, passes: passes, on: true, isSketched: true) { field throws(RenderingError) in
            isUnbounded = isUnbounded || field.readsContent
            return Field.value(0)
        }
        let texels = SIMD2(Double(reach.width + placed.reach), Double(reach.height + placed.reach)) / Double(frame.context.pixelLength)
        return isUnbounded || !(texels.max() < Double(Int32.max)) ? .whole : PictureWindows.Reach(margin: SIMD2<Int>(texels.rounded(.up)))
    }

    internal static func stored(_ color: SIMD4<Float>, in context: EffectContext, for format: MTLPixelFormat) -> SIMD4<Float> {
        let converted = EffectContext.convertLinearDisplayP3(color, to: context.destination.stored(in: format))
        return converted * SIMD4(converted.w, converted.w, converted.w, 1)
    }

    internal func encode(_ textures: EffectTextures, in frame: EffectFrame, passes: Int = 1, into graph: inout PassGraph) throws(RenderingError) {
        let (source, destination) = (textures.source, textures.destination)
        try destination.requireExtent(of: [source].compactMap(\.self))
        switch refusal {
        case let refusal? where refusal != .samplingExtent: throw refusal
        case .some, nil: ()
        }
        let encoding = frame.context.destination.stored(in: destination.pixelFormat).displayEncoding
        let placed = try placed(in: frame, passes: passes, on: true, encoding: encoding, limit: textures.limit) { field throws(RenderingError) in
            frame.laid(try graph.picture(of: field, over: textures, format: .rgba16Float, in: frame))
        }
        let space = shading_color_pixel(encoding: encoding, alpha: .premultiplied)
        let held = try placed.pictures.enumerated().map { index, picture throws(RenderingError) -> (texture: any MTLTexture, part: PicturePart) in
            switch try index + 1 == placed.placement.image ? graph.texture(of: picture, as: space, over: textures, in: frame) : nil {
            case let own?: return (own, PicturePart())
            case nil:
                let texture = try picture.texture(on: destination.device) { made throws(RenderingError) in try graph.standing(for: made, in: textures, of: frame) }
                return (texture, PicturePart(of: texture, in: picture.part))
            }
        }
        let palette = (colors.isEmpty ? [.zero] : colors).map { color in SIMD4<Float16>(Self.stored(color, in: frame.context, for: destination.pixelFormat)) }
        let read = { (textures: [any MTLTexture]) in textures.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) } }
        let bindings = Pass.bindings(
            [destination, source, nil],
            buffers: [
                .bytes(Array(placed.placement.laid(held.map(\.part), chain: placed.chain))), .bytes(Array(placed.record), accesses: read([source].compactMap(\.self) + reads)), .array(palette),
                .array(held.isEmpty ? [MTLResourceID()] : held.map(\.texture.gpuResourceID), accesses: read(held.map(\.texture)))
            ])
        try graph.encode(Pass(placed.function(function.kernel), bindings: bindings, library: .bundle(function.bundle)), label: "Effects.\(function.kernel)")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Angle { internal var direction: SIMD2<Float> { SIMD2(Float(cos(radians)), Float(sin(radians))) } }

extension CGSize { internal static func square(_ points: Float) -> Self { Self(width: CGFloat(points), height: CGFloat(points)) } }
