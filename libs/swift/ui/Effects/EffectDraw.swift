public import CoreGraphics
internal import EffectsLayout
public import Foundation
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
    var moves: Bool { get }
}

extension EffectFunction {
    internal var textureName: String? { "image_\(name)" }
    internal var dithersColor: Bool { false }
    internal var moves: Bool { false }
}

extension EffectFunction where Self: RawRepresentable<String> { internal var name: String { rawValue } }

public protocol DrawnEffect: InlineSurfaceEffect, ComputeEffect {
    func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw

    func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph)
        throws(RenderingError)

    func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, limitedBy limit: EffectLimit, coverage: Coverage.Raster?, context: EffectContext, budget: EffectBudget,
        session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError)
}

internal protocol KernelEffect: DrawnEffect {
    associatedtype Kernel: BitwiseCopyable, SingleImageKernel

    func kernel(in size: CGSize) -> Kernel
}

extension KernelEffect {
    public func encode(
        source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let kernel = kernel(in: CGSize(width: source.width, height: source.height))
        try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
            try kernel.passes(from: input, into: output)
        }
    }
}

extension DrawnEffect {
    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass { draw(in: size, context: context, budget: budget).inline }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, image: nil, destination: destination, context: context, budget: budget, session: session, into: &graph) }

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let drawn = isEnabled(context: context, budget: budget) ? draw(in: context.size(of: destination), context: context, budget: budget) : .unchanged
        try drawn.encode(source: source, destination: destination, context: context, into: &graph, image: image)
    }

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, limitedBy limit: EffectLimit, coverage: Coverage.Raster?, context: EffectContext, budget: EffectBudget,
        session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let draw = draw(in: context.size(of: destination), context: context, budget: budget)
        let displacement = try draw.function.moves ? limit.prepare(coverage, over: destination, context: context, session: session, into: &graph) : nil
        switch displacement {
        case let mask?: try draw.encode(source: source, destination: destination, context: context, into: &graph, image: image, mask: mask)
        case nil:
            try limit.composite(source: source, coverage: coverage, into: destination, context: context, session: session, graph: &graph) { picture, working, graph throws(RenderingError) in
                try encode(source: source, image: image, destination: picture, context: working, budget: budget, session: session, into: &graph)
            }
        }
    }
}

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
        let moves: Bool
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
    private let limit: (record: shader_limit, image: Image?)?
    private let inlineFailure: InlinePass.Requirement?

    public init(
        _ name: String, in library: ShaderLibrary, usage: Shader.UsageType, record: some BitwiseCopyable, payload: Data = Data(), colors: [SIMD4<Float>] = [], images: [Image] = [],
        reach: CGSize = .zero, dithersColor: Bool = false, movesPixels: Bool = false, textureFunction: TextureFunction? = nil
    ) {
        self.init(
            library: library, textureFunction: textureFunction, function: Stated(name: name, usage: usage, dithersColor: dithersColor, moves: movesPixels),
            record: Self.bytes(of: record, before: payload), colors: colors, images: images, reach: reach, limit: nil, inlineFailure: nil)
    }

    internal init(
        _ function: some EffectFunction, _ record: some BitwiseCopyable, payload: Data = Data(), colors: [SIMD4<Float>] = [], images: [Image?] = [], reach: CGSize = .zero,
        inlineFailure: InlinePass.Requirement? = nil
    ) {
        self.init(
            library: EffectLibrary.shaderLibrary, textureFunction: function.textureName.map { TextureFunction($0, library: .bundle(EffectLibrary.bundle)) }, function: function,
            record: Self.bytes(of: record, before: payload), colors: colors, images: images.compactMap(\.self), reach: reach, limit: nil, inlineFailure: inlineFailure)
    }

    internal init(_ function: some EffectFunction, bytes: Data) {
        self.init(
            library: EffectLibrary.shaderLibrary, textureFunction: function.textureName.map { TextureFunction($0, library: .bundle(EffectLibrary.bundle)) }, function: function, record: bytes,
            colors: [], images: [], reach: .zero, limit: nil, inlineFailure: nil)
    }

    private init(
        library: ShaderLibrary, textureFunction: TextureFunction?, function: any EffectFunction, record: Data, colors: [SIMD4<Float>], images: [Image], reach: CGSize,
        limit: (record: shader_limit, image: Image?)?, inlineFailure: InlinePass.Requirement?
    ) {
        self.library = library
        self.textureFunction = textureFunction
        self.function = function
        self.record = record
        self.colors = colors
        self.images = images
        self.reach = reach
        self.limit = limit
        self.inlineFailure = inlineFailure
    }

    private static func bytes(of record: some BitwiseCopyable, before payload: Data) -> Data {
        let bytes = Data(elements: [record])
        return payload.isEmpty ? bytes : bytes + Data(count: (16 - bytes.count % 16) % 16) + payload
    }

    private var shareImage: Bool { images.dropFirst().allSatisfy { $0 == images.first } }

    internal func limited(by limit: EffectLimit, at time: Double, in size: CGSize) -> Self {
        Self(
            library: library, textureFunction: textureFunction, function: function, record: record, colors: colors, images: images, reach: reach,
            limit: (limit.record(at: time), limit.coverage.picture(in: size)?.image), inlineFailure: inlineFailure)
    }

    // --- [DRAWING]

    internal var shader: Shader {
        let palette = Self.destinationColorProbes + colors.map(EffectContext.color(inLinearDisplayP3:))
        var shader = Shader(
            function: ShaderFunction(library: library, name: function.name),
            arguments: [.boundingRect, .data(record), .colorArray(palette), .image(images.first ?? limit?.image ?? Self.blank), .data(Data(elements: [limit?.record ?? Self.whole]))])
        shader.dithersColor = function.dithersColor
        return shader
    }

    public var inline: InlinePass {
        switch (inlineFailure, function.usage) {
        case (let requirement?, _): .unsupported(requirement)
        case _ where !reach.width.isFinite || !reach.height.isFinite: .unsupported(.samplingExtent)
        case _ where !shareImage || (!images.isEmpty && limit?.image != nil && images.first != limit?.image): .unsupported(.distinctImages)
        case (_, .layerEffect): .layer(shader, maxSampleOffset: reach)
        case (_, .distortionEffect): .distortion(shader, maxSampleOffset: reach)
        default: .color(shader)
        }
    }

    // --- [ENCODING]

    internal static func stored(_ color: SIMD4<Float>, in context: EffectContext, for format: MTLPixelFormat) -> SIMD4<Float> {
        let converted = EffectContext.convertLinearDisplayP3(color, to: context.destination.stored(in: format))
        return converted * SIMD4(converted.w, converted.w, converted.w, 1)
    }

    internal func encode(
        source: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, into graph: inout PassGraph, image texture: (any MTLTexture)? = nil, mask: EffectLimit.Prepared? = nil,
        constants: FunctionConstants = [:]
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source].compactMap(\.self))
        try RenderingError.require((images.isEmpty || texture != nil) && shareImage, .requiredInput)
        let shader =
            switch textureFunction {
            case let shader?: shader
            case nil: throw RenderingError.unmet(.effectCase)
            }
        let frame = shader_effect_frame(context, in: destination.pixelFormat, size: record.count)
        let palette = (colors.isEmpty ? [.zero] : colors).map { color in SIMD4<Float16>(Self.stored(color, in: context, for: destination.pixelFormat)) }
        let bindings = Pass.bindings([destination, source, texture, mask?.texture], buffers: [.value(frame), .bytes(Array(record), accesses: []), .array(palette), .value(mask?.record ?? Self.whole)])
        let pass = Pass(shader.name, bindings: bindings, library: shader.library, constants: constants)
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.\(function.name)")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Angle { internal var direction: SIMD2<Float> { SIMD2(Float(cos(radians)), Float(sin(radians))) } }

extension CGSize { internal static func square(_ points: Float) -> Self { Self(width: CGFloat(points), height: CGFloat(points)) } }

extension Set<Color> { internal static func stated(_ colors: Color?...) -> Self { Self(colors.compactMap(\.self)) } }

extension Data { internal init(elements: [some BitwiseCopyable]) { self = elements.withUnsafeBytes { bytes in unsafe Data(bytes) } } }

extension shader_effect_frame {
    internal init(_ context: EffectContext, in format: MTLPixelFormat, size: Int) {
        self.init(pixel: Float(context.pixelLength), encoding: context.destination.stored(in: format).displayEncoding, size: Int32(size))
    }
}
