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

    internal func count(context: EffectContext, budget: EffectBudget) -> Int { draws(in: EffectFrame(size: CGSize(width: 1, height: 1), context: context, budget: budget)).count }

    internal func draw(_ index: Int, of count: Int, in frame: EffectFrame) -> EffectDraw { count == 1 ? draw(in: frame) : draws(in: frame).dropFirst(index).first ?? .unchanged }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let count = count(context: context, budget: budget)
        return (0..<count).map { index in .inline { frame in count == 1 ? inlinePass(in: frame) : draw(index, of: count, in: frame).inline(in: frame, passes: count) } }
    }

    public func inlinePass(in frame: EffectFrame) -> InlinePass { draw(in: frame).inline(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let stated = draws(in: frame)
        let draws = stated.isEmpty ? [.unchanged] : stated
        let limit = try draws.count > 1 ? textures.settledLimit(in: frame, into: &graph) : textures.limit
        let targets = try draws.dropLast().map { _ throws(RenderingError) in try graph.effectTexture(like: textures.destination, label: "Effects.Step") } + [textures.destination]
        _ = try zip(draws, zip([source] + targets, targets)).map { draw, ends throws(RenderingError) in
            try draw.encode(source: ends.0, destination: ends.1, in: frame, passes: draws.count, into: &graph, image: textures.image, limit: limit)
        }
    }
}

extension RenderedEffect { public var appliesLimit: Bool { false } }

public struct EffectDraw: Sendable {
    public struct TextureFunction: Sendable {
        let name: String
        let library: Pass.Library

        public init(_ name: String, library: Pass.Library) { (self.name, self.library) = (name, library) }
    }

    private struct Stated: EffectFunction {
        static let allCases: [Self] = []

        let name: String
        let usage: Shader.UsageType
        let dithersColor: Bool
    }

    internal static let unchanged = Self(PictureFunction.picture, effect_image())
    internal static let plain = Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: PictureFunction.picture.name), arguments: [])
    internal static let blank =
        unsafe CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast))?.makeImage()
        .map { image in Image(decorative: image, scale: 1) } ?? Image(systemName: "square")
    internal static let destinationColorProbes = [Color(.sRGBLinear, white: 0.25), Color(.sRGBLinear, red: 1, green: 0, blue: 0)]

    private let library: ShaderLibrary
    private let textureFunction: TextureFunction?
    internal let function: any EffectFunction
    private var authored: AuthoredRecord
    private let colors: [SIMD4<Float>]
    private let images: [Image]
    private let reach: CGSize
    private let spread: CGSize
    private let reads: [any MTLTexture]
    private let time: Double?
    private var limit: EffectLimit.Stated?
    private var inlineFailure: InlinePass.Requirement?

    internal var record: Data { authored.bytes }
}

extension EffectDraw {
    public init<Record: BitwiseCopyable>(
        _ name: String, in library: ShaderLibrary, usage: Shader.UsageType, record: Record, members: [FieldMember<Record>] = [], payload: Data = Data(), colors: [SIMD4<Float>] = [],
        images: [Image] = [], reach: CGSize = .zero, spread: CGSize = .zero, dithersColor: Bool = false, textureFunction: TextureFunction? = nil, reads: [any MTLTexture] = [], time: Double? = nil
    ) {
        self.init(
            library: library, textureFunction: textureFunction, function: Stated(name: name, usage: usage, dithersColor: dithersColor), authored: AuthoredRecord(record, members).followed(by: payload),
            colors: colors, images: images, reach: reach, spread: spread, reads: reads, time: time, limit: nil, inlineFailure: nil)
    }

    internal init(
        _ function: some EffectFunction, authored: AuthoredRecord, colors: [SIMD4<Float>] = [], images: [Image?] = [], reach: CGSize = .zero, spread: CGSize? = nil, reads: [any MTLTexture] = [],
        time: Double? = nil, inlineFailure: InlinePass.Requirement? = nil
    ) {
        self.init(
            library: EffectLibrary.shaderLibrary, textureFunction: function.textureName.map { TextureFunction($0, library: .bundle(EffectLibrary.bundle)) }, function: function, authored: authored,
            colors: colors, images: images.compactMap(\.self), reach: reach, spread: spread ?? reach, reads: reads, time: time, limit: nil, inlineFailure: inlineFailure)
    }

    internal init<Record: BitwiseCopyable>(
        _ function: some EffectFunction, _ record: Record, members: [FieldMember<Record>] = [], payload: Data = Data(), colors: [SIMD4<Float>] = [], images: [Image?] = [], reach: CGSize = .zero,
        spread: CGSize? = nil, reads: [any MTLTexture] = [], time: Double? = nil, inlineFailure: InlinePass.Requirement? = nil
    ) {
        self.init(
            function, authored: AuthoredRecord(record, members).followed(by: payload), colors: colors, images: images, reach: reach, spread: spread, reads: reads, time: time,
            inlineFailure: inlineFailure)
    }

    internal init(showing amount: EffectAmount) {
        let (value, following) = amount.control
        let shown = field_value(value: SIMD4(repeating: Float(value)), least: 0, most: 1, unit: parameter_unit_one)
        self.init(CoverageFunction.shown, shown, members: following.map { following in [.varying(\.value, following: following)] } ?? [])
    }

    internal func limited(by stated: EffectLimit) -> Self {
        let mix = stated.mix * (limit?.limit.mix ?? 1)
        var copy = self
        copy.limit = EffectLimit.Stated(limit: EffectLimit(coverage: stated.coverage, least: stated.least, mix: mix, blend: stated.blend, space: stated.space, keepsReach: stated.keepsReach))
        return mix > 0 ? copy : .unchanged
    }

    internal func holds(_ record: String) -> Bool { authored.name == record }

    internal func driven(by control: FieldControl, of record: String) -> Self {
        var copy = self
        switch (holds(record), function.name == Self.unchanged.function.name) {
        case (true, _): copy.authored = authored.driven(by: control)
        case (false, true): ()
        case (false, false): copy.inlineFailure = .refused(.refused(.init(.unknown, at: record, stating: "This effect draws \(authored.name) in place of the record named")))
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
        in frame: EffectFrame, passes: Int, encoding: shading_color_encoding = .init(), limit: EffectLimit.Stated? = nil, image: FieldPicture?,
        preparing prepare: (Field) throws(RenderingError) -> (any MTLTexture)? = { _ throws(RenderingError) in nil }
    ) throws(RenderingError) -> Placed {
        let limit = limit ?? self.limit ?? EffectLimit.Stated(limit: EffectLimit())
        let (mix, following) = try limit.amount(in: frame).control
        let now = time ?? frame.context.time
        let stated = effect_placement(
            mix: Float(mix), masked: following == nil ? 0 : 1, keeps_reach: limit.limit.keepsReach ? 1 : 0, reads: UInt32(frame.reads(passes: passes)),
            blending: limit.limit.space.blending(limit.limit.blend), margin: frame.margin, spread: SIMD2(Float(spread.width), Float(spread.height)), time: Float(now), shutter: 0,
            pixel: Float(frame.context.pixelLength), encoding: encoding, image: 0, chain: 0)
        let heading = AuthoredRecord(stated, following.map { following in [.varying(\.mix, following: following)] } ?? [])
        let conditions = FieldConditions(extent: frame.bounds.size.extent, time: now)
        let lowered = try lowered(behind: heading, under: conditions, preparing: prepare)
        let pictures = lowered.pictures + [image].compactMap(\.self).filter { image in !lowered.pictures.contains(image) }
        var placement = lowered.heading(as: effect_placement.self)
        placement.image = image.flatMap { image in pictures.firstIndex(of: image) }.map { index in UInt32(index + 1) } ?? 0
        return Placed(placement: placement, record: lowered.bytes, chain: lowered.chain, pictures: pictures, reach: CGFloat(lowered.reach))
    }

    private func lowered(
        behind heading: AuthoredRecord, under conditions: FieldConditions, preparing prepare: (Field) throws(RenderingError) -> (any MTLTexture)?
    ) throws(RenderingError) -> LoweredRecord {
        switch Result(catching: { () throws(FieldRefusal) in try authored.lowered(behind: heading, under: conditions, types: .keys) }) {
        case .success(let lowered): return lowered
        case .failure(let refusal):
            let long = refusal.overflowing.flatMap { field in conditions.prepared[field] == nil ? field : nil }
            switch try long.flatMap({ field throws(RenderingError) in try prepare(field).map { texture in (field: field, texture: texture) } }) {
            case let prepared?:
                var eased = conditions
                eased.prepared[prepared.field] = .texture(prepared.texture)
                return try lowered(behind: heading, under: eased, preparing: prepare)
            case nil: throw RenderingError(refusal)
            }
        }
    }

    // --- [DRAWING]

    private var isSharingImage: Bool { images.dropFirst().allSatisfy { image in image == images.first } }

    private func placed(viewing frame: EffectFrame, passes: Int) throws(InlinePass.Requirement) -> Placed {
        switch (inlineFailure, reads.isEmpty, isSharingImage) {
        case (let requirement?, _, _): throw requirement
        case (nil, false, _): throw .textureInputs
        case (nil, true, false): throw .distinctImages
        case (nil, true, true):
            let image = images.first.map { image in FieldPicture.made(DrawnPicture(image)) }
            return try Result { () throws(RenderingError) in try placed(in: frame, passes: passes, image: image) }.mapError(InlinePass.Requirement.refused).get()
        }
    }

    private func shader(_ placed: Placed, in frame: EffectFrame, within bounds: Shader.Argument) throws(InlinePass.Requirement) -> Shader {
        let packed = try PackedPictures(placed.pictures, in: frame.bounds.size)
        let palette = Self.destinationColorProbes + colors.map(EffectContext.color(inLinearDisplayP3:))
        var shader = Shader(
            function: ShaderFunction(library: library, name: placed.function(function.name)),
            arguments: [bounds, .data(placed.record), .colorArray(palette), .image(packed.image ?? Self.blank), .data(placed.placement.laid(packed.parts, chain: placed.chain))])
        shader.dithersColor = function.dithersColor
        return shader
    }

    private func shown(in frame: EffectFrame, passes: Int) throws(InlinePass.Requirement) -> InlinePass {
        let placed = try placed(viewing: frame, passes: passes)
        let extent = CGSize(width: max(reach.width, spread.width) + placed.reach, height: max(reach.height, spread.height) + placed.reach)
        let shader = try shader(placed, in: frame, within: .boundingRect)
        return switch function.usage {
        case _ where !extent.width.isFinite || !extent.height.isFinite: throw .samplingExtent
        case .layerEffect: .layer(shader, maxSampleOffset: extent, spread: spread)
        case .distortionEffect: .distortion(shader, maxSampleOffset: extent, spread: spread)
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

    internal func pass(
        source: (any MTLTexture)?, destination: any MTLTexture, in frame: EffectFrame, passes: Int = 1, image: FieldPicture? = nil, limit: EffectLimit.Stated? = nil, levels: (any MTLTexture)? = nil,
        constants: FunctionConstants = [:], preparing prepare: (Field) throws(RenderingError) -> (any MTLTexture)? = { _ throws(RenderingError) in nil }
    ) throws(RenderingError) -> Pass {
        try destination.requireExtent(of: [source].compactMap(\.self))
        try RenderingError.require((images.isEmpty || image != nil) && isSharingImage, .requiredInput)
        switch inlineFailure {
        case .refused(let error)?: throw error
        case .textureInputs?: throw .unmet(.parameters)
        case .samplingExtent?, .distinctImages?, nil: ()
        }
        let encoding = frame.context.destination.stored(in: destination.pixelFormat).displayEncoding
        let placed = try placed(in: frame, passes: passes, encoding: encoding, limit: limit, image: image, preparing: prepare)
        let textures = try placed.pictures.map { picture throws(RenderingError) in try picture.texture(on: destination.device) { _ throws(RenderingError) in throw .unmet(.requiredInput) } }
        let parts = zip(textures, placed.pictures).map { texture, picture in PicturePart(of: texture, in: picture.region) }
        let palette = (colors.isEmpty ? [.zero] : colors).map { color in SIMD4<Float16>(Self.stored(color, in: frame.context, for: destination.pixelFormat)) }
        let read = { (textures: [any MTLTexture]) in textures.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) } }
        let bindings = Pass.bindings(
            [destination, source, levels],
            buffers: [
                .bytes(Array(placed.placement.laid(parts, chain: placed.chain))), .bytes(Array(placed.record), accesses: read([source].compactMap(\.self) + reads)), .array(palette),
                .array(textures.isEmpty ? [MTLResourceID()] : textures.map(\.gpuResourceID), accesses: read(textures))
            ])
        return switch textureFunction {
        case let shader?: Pass(placed.function(shader.name), bindings: bindings, library: shader.library, constants: constants)
        case nil: throw .unmet(.effectCase)
        }
    }

    internal func encode(
        source: (any MTLTexture)?, destination: any MTLTexture, in frame: EffectFrame, passes: Int = 1, into graph: inout PassGraph, image: FieldPicture? = nil, limit: EffectLimit.Stated? = nil,
        levels: (any MTLTexture)? = nil, constants: FunctionConstants = [:]
    ) throws(RenderingError) {
        let pass = try pass(source: source, destination: destination, in: frame, passes: passes, image: image, limit: limit, levels: levels, constants: constants) { field throws(RenderingError) in
            try graph.prepared(field, over: source, like: destination, format: .rgba16Float, in: frame)
        }
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.\(function.name)")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { withUnsafeBytes(of: left) { lhs in withUnsafeBytes(of: right) { rhs in unsafe lhs.elementsEqual(rhs) } } }

extension Angle { internal var direction: SIMD2<Float> { SIMD2(Float(cos(radians)), Float(sin(radians))) } }

extension CGSize { internal static func square(_ points: Float) -> Self { Self(width: CGFloat(points), height: CGFloat(points)) } }

extension Set<Color> { internal static func stated(_ colors: Color?...) -> Self { Self(colors.compactMap(\.self)) } }

extension Data {
    internal init(elements: [some BitwiseCopyable]) { self = elements.withUnsafeBytes { bytes in unsafe Data(bytes) } }

    internal init(padded record: some BitwiseCopyable, payload: Data = Data()) {
        self.init(elements: [record])
        let alignment = MemoryLayout<metal_step_header>.stride
        count += (alignment - count % alignment) % alignment
        append(payload)
    }

    internal init(step: some BitwiseCopyable, payload: Data = Data()) {
        let body = Data(padded: step, payload: payload)
        self.init(elements: [metal_step_header(stride: UInt32(MemoryLayout<metal_step_header>.stride + body.count), reserved: (0, 0, 0))])
        append(body)
    }
}

extension shader_effect_frame {
    internal init(_ context: EffectContext, in format: MTLPixelFormat, size: Int) {
        self.init(pixel: Float(context.pixelLength), encoding: context.destination.stored(in: format).displayEncoding, size: Int32(size))
    }
}
