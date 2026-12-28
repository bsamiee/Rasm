public import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal protocol EffectFunction: CaseIterable, Sendable {
    var name: String { get }
    var textureName: String? { get }
    var usage: Shader.UsageType { get }
    var dithersColor: Bool { get }
}

extension EffectFunction {
    internal var textureName: String? { "image_\(name)" }
    internal var dithersColor: Bool { false }
}

extension EffectFunction where Self: RawRepresentable<String> { internal var name: String { rawValue } }

public protocol DrawnEffect: InlineSurfaceEffect, ComputeEffect {
    func draw(in frame: EffectFrame) -> EffectDraw

    func draws(in frame: EffectFrame) -> [EffectDraw]
}

public protocol RenderedEffect: DrawnEffect {}

extension DrawnEffect {
    public var appliesLimit: Bool { true }

    public func draws(in frame: EffectFrame) -> [EffectDraw] { [draw(in: frame)] }

    internal func inlinePasses(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let count = draws(in: EffectFrame(size: CGSize(width: 1, height: 1), context: context, budget: budget)).count
        return (0..<count).map { index in
            .inline { frame in count == 1 ? inlinePass(in: frame) : (draws(in: frame).dropFirst(index).first ?? .unchanged).inline(in: frame, passes: count) }
        }
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { inlinePasses(context: context, budget: budget) }

    public func inlinePass(in frame: EffectFrame) -> InlinePass { draw(in: frame).inline(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let stated = draws(in: frame)
        let draws = stated.isEmpty ? [.unchanged] : stated
        let limit = try draws.count > 1 ? textures.settledLimit(in: frame, into: &graph) : textures.limit
        let targets = try draws.dropLast().map { _ throws(RenderingError) in try graph.effectTexture(like: textures.destination, label: "Effects.Step") } + [textures.destination]
        _ = try zip(draws, zip([source] + targets, targets)).map { draw, ends throws(RenderingError) in
            try draw.encode(textures.with { step in (step.source, step.destination, step.limit) = (ends.0, ends.1, limit) }, in: frame, passes: draws.count, into: &graph)
        }
    }
}

extension RenderedEffect { public var appliesLimit: Bool { false } }

public struct EffectDraw: Sendable {
    internal struct Function: Hashable, Sendable {
        let view: String
        let kernel: String?
        let bundle: ShaderBundle
        let usage: Shader.UsageType
        let dithers: Bool
    }

    internal static let unchanged = Self(effect_image())
    internal static let plain = Shader(function: ShaderFunction(library: .bundle(EffectLibrary.bundle.resources), name: unchanged.function.view), arguments: [])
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
    private let time: Double?
    private var limit: EffectLimit?
    private var refusal: InlinePass.Requirement?

    internal var record: Data { authored.bytes }
}

extension EffectDraw {
    public init<Record: BitwiseCopyable>(
        _ record: Record, in bundle: ShaderBundle = EffectLibrary.bundle, members: [FieldMember<Record>] = [], payload: Data = Data(), colors: [SIMD4<Float>] = [], picture: FieldPicture? = nil,
        reach: CGSize? = nil, spread: CGSize? = nil, reads: [any MTLTexture] = [], time: Double? = nil, dithers: Bool = false, refusal: InlinePass.Requirement? = nil
    ) {
        self.init(
            authored: AuthoredRecord(record, members).followed(by: payload), in: bundle, colors: colors, picture: picture, reach: reach, spread: spread, reads: reads, time: time, dithers: dithers,
            refusal: refusal ?? RecordLayout(of: Record.self).unnumbered(in: record).map(InlinePass.Requirement.refused))
    }

    internal init(
        authored: AuthoredRecord, in bundle: ShaderBundle = EffectLibrary.bundle, colors: [SIMD4<Float>] = [], picture: FieldPicture? = nil, reach: CGSize? = nil, spread: CGSize? = nil,
        reads: [any MTLTexture] = [], time: Double? = nil, dithers: Bool = false, refusal: InlinePass.Requirement? = nil
    ) {
        self.init(
            function: Function(view: "\(authored.name)_view", kernel: authored.name, bundle: bundle, usage: reach == nil ? .colorEffect : .layerEffect, dithers: dithers), authored: authored,
            colors: colors, picture: picture, reach: reach ?? .zero, spread: spread ?? reach ?? .zero, reads: reads, time: time, limit: nil, refusal: refusal)
    }

    internal init(
        _ function: some EffectFunction, authored: AuthoredRecord, colors: [SIMD4<Float>] = [], images: [Image?] = [], reach: CGSize = .zero, spread: CGSize? = nil, reads: [any MTLTexture] = [],
        time: Double? = nil, inlineFailure: InlinePass.Requirement? = nil
    ) {
        let shown = images.compactMap(\.self)
        self.init(
            function: Function(view: function.name, kernel: function.textureName, bundle: EffectLibrary.bundle, usage: function.usage, dithers: function.dithersColor), authored: authored, colors: colors,
            picture: shown.first.map(FieldPicture.image), reach: reach, spread: spread ?? reach, reads: reads, time: time, limit: nil,
            refusal: inlineFailure ?? (shown.allSatisfy { image in image == shown.first } ? nil : .distinctImages))
    }

    internal init<Record: BitwiseCopyable>(
        _ function: some EffectFunction, _ record: Record, members: [FieldMember<Record>] = [], payload: Data = Data(), colors: [SIMD4<Float>] = [], images: [Image?] = [], reach: CGSize = .zero,
        spread: CGSize? = nil, reads: [any MTLTexture] = [], time: Double? = nil, inlineFailure: InlinePass.Requirement? = nil
    ) {
        self.init(
            function, authored: AuthoredRecord(record, members).followed(by: payload), colors: colors, images: images, reach: reach, spread: spread, reads: reads, time: time,
            inlineFailure: inlineFailure ?? RecordLayout(of: Record.self).unnumbered(in: record).map(InlinePass.Requirement.refused))
    }

    internal func limited(by outer: EffectLimit) -> Self {
        var copy = self
        copy.limit = limit?.within(outer) ?? outer
        return copy.limit?.mix.value == 0 ? .unchanged : copy
    }

    internal func holds(_ record: String) -> Bool { authored.name == record }

    internal func driven(by control: FieldControl, of record: String) -> Self {
        var copy = self
        switch (holds(record), function == Self.unchanged.function) {
        case (true, _): copy.authored = authored.driven(by: control)
        case (false, true): ()
        case (false, false): copy.refusal = .refused(.refused(.init(.unknown, at: record, stating: "This effect draws \(authored.name) in place of the record named")))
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
        in frame: EffectFrame, passes: Int, encoding: shading_color_encoding = .init(), limit outer: EffectLimit? = nil,
        preparing prepare: (Field) throws(RenderingError) -> Field? = { _ throws(RenderingError) in nil }
    ) throws(RenderingError) -> Placed {
        let limit = limit?.within(outer) ?? outer ?? EffectLimit()
        let now = time ?? frame.context.time
        let stated = effect_placement(
            mix: Float(limit.mix.value), masked: limit.mix.control == nil ? 0 : 1, keeps_reach: limit.keepsReach ? 1 : 0, reads: UInt32(frame.reads(passes: passes)),
            blending: limit.space.blending(limit.blend), margin: frame.margin, spread: SIMD2(Float(spread.width), Float(spread.height)), time: Float(now), shutter: 0,
            pixel: Float(frame.context.pixelLength), encoding: encoding, image: 0, chain: 0)
        switch RecordLayout(of: effect_placement.self).unnumbered(in: stated) {
        case let refusal?: throw refusal
        case nil: ()
        }
        let lowered = try lowered(
            behind: AuthoredRecord(stated, limit.mix.members(at: \.mix)), under: FieldConditions(extent: frame.bounds.size.extent, time: now), preparing: prepare)
        let pictures = lowered.pictures + [picture].compactMap(\.self).filter { picture in !lowered.pictures.contains(picture) }
        var placement = lowered.heading(as: effect_placement.self)
        placement.image = picture.flatMap { picture in pictures.firstIndex(of: picture) }.map { index in UInt32(index + 1) } ?? 0
        return Placed(placement: placement, record: lowered.bytes, chain: lowered.chain, pictures: pictures, reach: CGFloat(lowered.reach))
    }

    private func lowered(
        behind heading: AuthoredRecord, under conditions: FieldConditions, preparing prepare: (Field) throws(RenderingError) -> Field?
    ) throws(RenderingError) -> LoweredRecord {
        switch Result(catching: { () throws(FieldRefusal) in try authored.lowered(behind: heading, under: conditions, types: .keys) }) {
        case .success(let lowered): return lowered
        case .failure(let refusal):
            let long = refusal.overflowing.flatMap { field in conditions.prepared[field] == nil ? field : nil }
            switch try long.flatMap({ field throws(RenderingError) in try prepare(field).map { picture in (field: field, picture: picture) } }) {
            case let prepared?:
                var eased = conditions
                eased.prepared[prepared.field] = prepared.picture
                return try lowered(behind: heading, under: eased, preparing: prepare)
            case nil: throw RenderingError(refusal)
            }
        }
    }

    // --- [DRAWING]

    private func placed(viewing frame: EffectFrame, passes: Int) throws(InlinePass.Requirement) -> Placed {
        switch (refusal, reads.isEmpty) {
        case (let requirement?, _): throw requirement
        case (nil, false): throw .textureInputs
        case (nil, true): return try Result { () throws(RenderingError) in try placed(in: frame, passes: passes) }.mapError(InlinePass.Requirement.refused).get()
        }
    }

    private func shader(_ placed: Placed, in frame: EffectFrame, within bounds: Shader.Argument) throws(InlinePass.Requirement) -> Shader {
        let packed = try PackedPictures(placed.pictures, in: frame.bounds.size)
        let palette = Self.destinationColorProbes + colors.map(EffectContext.color(inLinearDisplayP3:))
        var shader = Shader(
            function: ShaderFunction(library: .bundle(function.bundle.resources), name: placed.function(function.view)),
            arguments: [bounds, .data(placed.record), .colorArray(palette), .image(packed.image ?? Self.blank), .data(placed.placement.laid(packed.parts, chain: placed.chain))])
        shader.dithersColor = function.dithers
        return shader
    }

    private func shown(in frame: EffectFrame, passes: Int) throws(InlinePass.Requirement) -> InlinePass {
        let placed = try placed(viewing: frame, passes: passes)
        let extent = CGSize(width: max(reach.width, spread.width) + placed.reach, height: max(reach.height, spread.height) + placed.reach)
        let shader = try shader(placed, in: frame, within: .boundingRect)
        return switch function.usage {
        case _ where !extent.width.isFinite || !extent.height.isFinite: throw .samplingExtent
        case .layerEffect: .layer(shader, maxSampleOffset: extent, spread: spread)
        case _ where placed.reach > 0: throw .samplingExtent
        default: .color(shader)
        }
    }

    public func inline(in frame: EffectFrame = EffectFrame(size: .zero), passes: Int = 1) -> InlinePass {
        switch Result(catching: { () throws(InlinePass.Requirement) in try shown(in: frame, passes: passes) }) {
        case .success(let pass): pass
        case .failure(let requirement): .unsupported(requirement)
        }
    }

    internal func image(in frame: EffectFrame) throws(InlinePass.Requirement) -> Image {
        let size = frame.bounds.size
        let bounds = Shader.Argument.float4(0, 0, size.width, size.height)
        let shader = try shader(placed(viewing: frame, passes: 1), in: frame, within: bounds)
        return Image(size: size, colorMode: .extendedLinear) { context in
            context.addFilter(.colorShader(shader))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
        }
    }

    // --- [ENCODING]

    internal static func stored(_ color: SIMD4<Float>, in context: EffectContext, for format: MTLPixelFormat) -> SIMD4<Float> {
        let converted = EffectContext.convertLinearDisplayP3(color, to: context.destination.stored(in: format))
        return converted * SIMD4(converted.w, converted.w, converted.w, 1)
    }

    internal func encode(
        _ textures: EffectTextures, in frame: EffectFrame, passes: Int = 1, into graph: inout PassGraph, levels: (any MTLTexture)? = nil, constants: FunctionConstants = [:]
    ) throws(RenderingError) {
        let (source, destination) = (textures.source, textures.destination)
        try destination.requireExtent(of: [source].compactMap(\.self))
        switch refusal {
        case .refused(let error)?: throw error
        case .textureInputs?, .distinctImages?: throw .unmet(.parameters)
        case .samplingExtent?, nil: ()
        }
        let encoding = frame.context.destination.stored(in: destination.pixelFormat).displayEncoding
        let placed = try placed(in: frame, passes: passes, encoding: encoding, limit: textures.limit) { field throws(RenderingError) in
            frame.laid(try graph.picture(of: field, over: textures, format: .rgba16Float, in: frame))
        }
        let held = try placed.pictures.map { picture throws(RenderingError) in try picture.texture(on: destination.device, made: textures.standingIn) }
        let parts = zip(held, placed.pictures).map { texture, picture in PicturePart(of: texture, in: picture.region) }
        let palette = (colors.isEmpty ? [.zero] : colors).map { color in SIMD4<Float16>(Self.stored(color, in: frame.context, for: destination.pixelFormat)) }
        let read = { (textures: [any MTLTexture]) in textures.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) } }
        let bindings = Pass.bindings(
            [destination, source, levels],
            buffers: [
                .bytes(Array(placed.placement.laid(parts, chain: placed.chain))), .bytes(Array(placed.record), accesses: read([source].compactMap(\.self) + reads)), .array(palette),
                .array(held.isEmpty ? [MTLResourceID()] : held.map(\.gpuResourceID), accesses: read(held))
            ])
        switch function.kernel {
        case let kernel?:
            try EffectLibrary.encode([Pass(placed.function(kernel), bindings: bindings, library: .bundle(function.bundle), constants: constants)], into: &graph, label: "Effects.\(kernel)")
        case nil: throw .unmet(.effectCase)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { withUnsafeBytes(of: left) { lhs in withUnsafeBytes(of: right) { rhs in unsafe lhs.elementsEqual(rhs) } } }

extension Angle { internal var direction: SIMD2<Float> { SIMD2(Float(cos(radians)), Float(sin(radians))) } }

extension CGSize { internal static func square(_ points: Float) -> Self { Self(width: CGFloat(points), height: CGFloat(points)) } }

extension Set<Color> { internal static func stated(_ colors: Color?...) -> Self { Self(colors.compactMap(\.self)) } }

extension Data { internal init(elements: [some BitwiseCopyable]) { self = elements.withUnsafeBytes { bytes in unsafe Data(bytes) } } }
