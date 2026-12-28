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

internal protocol KernelEffect: RenderedEffect {
    associatedtype Kernel: BitwiseCopyable, SingleImageKernel

    func kernel(in size: CGSize) -> Kernel
}

extension KernelEffect {
    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let kernel = kernel(in: CGSize(width: source.width, height: source.height))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in try kernel.passes(from: input, into: output)
        }
    }
}

extension DrawnEffect {
    public var appliesLimit: Bool { true }

    public func draws(in frame: EffectFrame) -> [EffectDraw] { [draw(in: frame)] }

    internal func count(context: EffectContext, budget: EffectBudget) -> Int { draws(in: EffectFrame(size: CGSize(width: 1, height: 1), context: context, budget: budget)).count }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let count = count(context: context, budget: budget)
        return (0..<count).map { index in
            .inline { bounds in
                let frame = EffectFrame(bounds: bounds, context: context, budget: budget)
                return count == 1 ? inlinePass(in: frame) : draws(in: frame)[index].inline(in: frame, passes: count)
            }
        }
    }

    public func inlinePass(in frame: EffectFrame) -> InlinePass { draw(in: frame).inline(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let stated = draws(in: frame)
        let draws = stated.isEmpty ? [.unchanged] : stated
        let limit = try draws.count > 1 ? textures.settledLimit(in: frame, into: &graph) : textures.limit
        let targets = try draws.dropLast().map { _ throws(RenderingError) in try graph.effectTexture(like: textures.destination, label: "Effects.Step") } + [textures.destination]
        _ = try zip(draws, zip([source] + targets, targets)).map { draw, ends throws(RenderingError) in
            try draw.encode(source: ends.0, destination: ends.1, context: frame.context, budget: frame.budget, passes: draws.count, into: &graph, image: textures.picture, mask: limit)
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

    private enum Unchanged: String, EffectFunction {
        case unchanged

        var usage: Shader.UsageType { .colorEffect }
    }

    private struct Stated: EffectFunction {
        static let allCases: [Self] = []

        let name: String
        let usage: Shader.UsageType
        let dithersColor: Bool
    }

    internal static let unchanged = Self(Unchanged.unchanged, UInt32.zero)
    private static let whole = EffectLimit().record(at: 0)
    internal static let blank =
        unsafe CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast))?.makeImage()
        .map { image in Image(decorative: image, scale: 1) } ?? Image(systemName: "square")
    internal static let destinationColorProbes = [Color(.sRGBLinear, white: 0.25), Color(.sRGBLinear, red: 1, green: 0, blue: 0)]

    private let library: ShaderLibrary
    private let textureFunction: TextureFunction?
    internal let function: any EffectFunction
    internal let record: Data
    private let colors: [SIMD4<Float>]
    private let images: [Image]
    private let reach: CGSize
    private let spread: CGSize
    private let limit: (record: shader_limit, image: Image?, keepsReach: Bool)?
    private let inlineFailure: InlinePass.Requirement?
}

extension EffectDraw {
    public init(
        _ name: String, in library: ShaderLibrary, usage: Shader.UsageType, record: some BitwiseCopyable, payload: Data = Data(), colors: [SIMD4<Float>] = [], images: [Image] = [],
        reach: CGSize = .zero, spread: CGSize = .zero, dithersColor: Bool = false, textureFunction: TextureFunction? = nil
    ) {
        self.init(
            library: library, textureFunction: textureFunction, function: Stated(name: name, usage: usage, dithersColor: dithersColor), record: Self.bytes(of: record, before: payload), colors: colors,
            images: images, reach: reach, spread: spread, limit: nil, inlineFailure: nil)
    }

    internal init(
        _ function: some EffectFunction, _ record: some BitwiseCopyable, payload: Data = Data(), colors: [SIMD4<Float>] = [], images: [Image?] = [], reach: CGSize = .zero, spread: CGSize? = nil,
        inlineFailure: InlinePass.Requirement? = nil
    ) {
        self.init(
            library: EffectLibrary.shaderLibrary, textureFunction: function.textureName.map { TextureFunction($0, library: .bundle(EffectLibrary.bundle)) }, function: function,
            record: Self.bytes(of: record, before: payload), colors: colors, images: images.compactMap(\.self), reach: reach, spread: spread ?? reach, limit: nil, inlineFailure: inlineFailure)
    }

    private static func bytes(of record: some BitwiseCopyable, before payload: Data) -> Data { payload.isEmpty ? Data(elements: [record]) : Data(padded: record, payload: payload) }

    private var shareImage: Bool { images.dropFirst().allSatisfy { $0 == images.first } }

    internal func limited(by limit: EffectLimit, at time: Double, in size: CGSize) -> Self {
        switch limit.mix {
        case 0: .unchanged
        default:
            Self(
                library: library, textureFunction: textureFunction, function: function, record: record, colors: colors, images: images, reach: reach, spread: spread,
                limit: (limit.record(at: time), limit.usesPicture ? limit.coverage.picture(in: size)?.image : nil, limit.keepsReach), inlineFailure: inlineFailure)
        }
    }

    private func placement(_ limit: shader_limit?, keepsReach: Bool, in frame: EffectFrame, passes: Int) -> effect_placement {
        let whole = SIMD4<Float>(0, 0, 1, 1)
        return effect_placement(
            limit: limit ?? Self.whole, margin: .zero, picture: whole, mask: whole, spread: SIMD2(Float(spread.width), Float(spread.height)), reads: UInt32(frame.reads(passes: passes)),
            keeps_reach: keepsReach ? 1 : 0)
    }

    // --- [DRAWING]

    internal func shader(in frame: EffectFrame = EffectFrame(size: .zero), passes: Int = 1) -> Shader {
        let palette = Self.destinationColorProbes + colors.map(EffectContext.color(inLinearDisplayP3:))
        var shader = Shader(
            function: ShaderFunction(library: library, name: function.name),
            arguments: [
                .boundingRect, .data(record), .colorArray(palette), .image(images.first ?? limit?.image ?? Self.blank),
                .data(Data(elements: [placement(limit?.record, keepsReach: limit?.keepsReach ?? false, in: frame, passes: passes)]))
            ])
        shader.dithersColor = function.dithersColor
        return shader
    }

    public func inline(in frame: EffectFrame = EffectFrame(size: .zero), passes: Int = 1) -> InlinePass {
        let extent = CGSize(width: max(reach.width, spread.width), height: max(reach.height, spread.height))
        return switch (inlineFailure, function.usage) {
        case (let requirement?, _): .unsupported(requirement)
        case _ where !extent.width.isFinite || !extent.height.isFinite: .unsupported(.samplingExtent)
        case _ where !shareImage || (!images.isEmpty && limit?.image != nil && images.first != limit?.image): .unsupported(.distinctImages)
        case (_, .layerEffect): .layer(shader(in: frame, passes: passes), maxSampleOffset: extent)
        case (_, .distortionEffect): .distortion(shader(in: frame, passes: passes), maxSampleOffset: extent)
        default: .color(shader(in: frame, passes: passes))
        }
    }

    // --- [ENCODING]

    internal static func stored(_ color: SIMD4<Float>, in context: EffectContext, for format: MTLPixelFormat) -> SIMD4<Float> {
        let converted = EffectContext.convertLinearDisplayP3(color, to: context.destination.stored(in: format))
        return converted * SIMD4(converted.w, converted.w, converted.w, 1)
    }

    internal func encode(
        source: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget = .full, passes: Int = 1, into graph: inout PassGraph,
        image texture: (any MTLTexture)? = nil, mask: EffectLimit.Prepared? = nil, levels: (any MTLTexture)? = nil, constants: FunctionConstants = [:]
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source].compactMap(\.self))
        try RenderingError.require((images.isEmpty || texture != nil) && shareImage, .requiredInput)
        try RenderingError.require(inlineFailure != .textureInputs, .parameters)
        let shader =
            switch textureFunction {
            case let shader?: shader
            case nil: throw RenderingError.unmet(.effectCase)
            }
        let frame = shader_effect_frame(context, in: destination.pixelFormat, size: record.count)
        let palette = (colors.isEmpty ? [.zero] : colors).map { color in SIMD4<Float16>(Self.stored(color, in: context, for: destination.pixelFormat)) }
        let placement = placement(mask?.record, keepsReach: mask?.keepsReach ?? false, in: EffectFrame(covering: destination, context: context, budget: budget), passes: passes)
        let bindings = Pass.bindings([destination, source, texture, mask?.texture, levels], buffers: [.value(frame), .bytes(Array(record), accesses: []), .array(palette), .value(placement)])
        let pass = Pass(shader.name, bindings: bindings, library: shader.library, constants: constants)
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
