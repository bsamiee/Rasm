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
    var kernel: String { get }
    var usage: Shader.UsageType { get }
    var dithersColor: Bool { get }
    var readsImage: Bool { get }
    var kernelReadsImage: Bool { get }
}

extension EffectFunction {
    internal var kernel: String { "image_\(name)" }
    internal var dithersColor: Bool { false }
    internal var readsImage: Bool { false }
    internal var kernelReadsImage: Bool { readsImage }
}

extension EffectFunction where Self: RawRepresentable<String> { internal var name: String { rawValue } }

public protocol DrawnEffect: InlineSurfaceEffect, ComputeEffect { func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw }

extension DrawnEffect {
    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass { draw(in: size, context: context, budget: budget).inline }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, image: nil, destination: destination, context: context, budget: budget, into: &graph) }

    public func encode(source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError)
    {
        let size = CGSize(width: CGFloat(destination.width) * context.pixelLength, height: CGFloat(destination.height) * context.pixelLength)
        try draw(in: size, context: context, budget: budget).encode(source: source, destination: destination, context: context, into: &graph, image: image)
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct EffectDraw: Sendable {
    private enum Unchanged: String, EffectFunction {
        case unchanged

        var usage: Shader.UsageType { .colorEffect }
    }

    internal static let unchanged = Self(Unchanged.unchanged, UInt32.zero)
    internal static let destinationColorProbes = [Color(.sRGBLinear, white: 0.25), Color(.sRGBLinear, red: 1, green: 0, blue: 0)]

    internal let function: any EffectFunction
    internal let record: Data
    private let colors: [SIMD4<Float>]
    private let image: Image?
    private let reach: CGSize

    internal init(_ function: some EffectFunction, _ record: some BitwiseCopyable, payload: Data = Data(), colors: [SIMD4<Float>] = [], image: Image? = nil, reach: CGSize = .zero) {
        let bytes = withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }
        self.function = function
        self.record = payload.isEmpty ? bytes : bytes + Data(count: (16 - bytes.count % 16) % 16) + payload
        self.colors = colors
        self.image = image
        self.reach = reach
    }

    // --- [VIEWS]

    internal var shader: Shader {
        let palette = Self.destinationColorProbes + colors.map(EffectContext.color(inLinearDisplayP3:))
        var shader = Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: function.name),
            arguments: [.boundingRect, .data(record), .colorArray(palette)] + [image.map(Shader.Argument.image)].compactMap(\.self))
        shader.dithersColor = function.dithersColor
        return shader
    }

    public var inline: InlinePass {
        switch (function.usage, reach.width.isFinite && reach.height.isFinite) {
        case (_, false): .disabled
        case (.distortionEffect, true): .distortion(shader, maxSampleOffset: reach)
        case (.layerEffect, true): .layer(shader, maxSampleOffset: reach)
        default: .color(shader)
        }
    }

    // --- [TEXTURES]

    internal static func stored(_ color: SIMD4<Float>, in context: EffectContext, for format: MTLPixelFormat) -> SIMD4<Float> {
        let converted = EffectContext.convertLinearDisplayP3(color, to: context.destination.stored(in: format))
        return converted * SIMD4(converted.w, converted.w, converted.w, 1)
    }

    internal func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, into graph: inout PassGraph, image texture: (any MTLTexture)? = nil) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, texture].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        try RenderingError.require(source.width == destination.width && source.height == destination.height, .matchingExtent)
        try RenderingError.require(!source.isFramebufferOnly && !destination.isFramebufferOnly, .framebufferAccess)
        try RenderingError.require(source.storageMode != .memoryless && destination.storageMode != .memoryless, .storageMode(.memoryless))
        try RenderingError.require(image == nil || texture != nil, .requiredInput)
        let frame = EffectFrameRecord(pixel: Float(context.pixelLength), encoding: context.destination.stored(in: destination.pixelFormat).displayEncoding, size: Int32(record.count))
        let palette = (colors.isEmpty ? [.zero] : colors).map { color in SIMD4<Float16>(Self.stored(color, in: context, for: destination.pixelFormat)) }
        let pass = EffectLibrary.pass(
            function.kernel, textures: [destination, source] + (function.kernelReadsImage ? [texture] : []), buffers: [.value(frame), .bytes(Array(record), accesses: []), .array(palette)])
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.\(function.name)")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Data { internal init(elements: [some BitwiseCopyable]) { self = elements.withUnsafeBytes { bytes in unsafe Data(bytes) } } }

extension CoverageField {
    internal var record: CoverageRecord {
        let (kind, shape, radius, feather): (CoverageKind, SIMD4<Float>, CGFloat, CGFloat) =
            switch source {
            case .constant(let opacity): (.constant, SIMD4(opacity, 0, 0, 0), 0, 0)
            case .linear(let start, let end): (.linear, SIMD4(Float(start.x), Float(start.y), Float(end.x), Float(end.y)), 0, 0)
            case .roundedRectangle(let center, let extent, let radius, let feather):
                (.rounded, SIMD4(Float(center.x), Float(center.y), Float(max(extent.width, 0)), Float(max(extent.height, 0))), max(radius, 0), max(feather, 0))
            case .image(_, let fit): (fit.coverage, .zero, 0, 0)
            }
        return CoverageRecord(shape: shape, kind: kind, inverted: inverted ? 1 : 0, radius: Float(radius), feather: Float(feather))
    }

    internal var image: Image? {
        switch source {
        case .image(let image, _): image
        case .constant, .linear, .roundedRectangle: nil
        }
    }
}

extension CoverageField.ImageFit {
    internal var coverage: CoverageKind {
        switch self {
        case .stretch: .stretched
        case .contain: .contained
        case .cover: .covering
        }
    }
}
