internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ColorEffect: DrawnEffect { func drawing(in size: CGSize, context: EffectContext) -> ColorDrawing }

public struct ColorDrawing: Sendable {
    internal struct Function: EffectFunction, Equatable {
        static let grades: [any ColorRecord.Type] = [
            Affine_parameters.self, Cdl_parameters.self, Primary_parameters.self, Hue_range_parameters.self, Range_parameters.self, Log_parameters.self, Exponent_parameters.self,
            Transfer_gamma_parameters.self, Transfer_pq_parameters.self, Transfer_hlg_parameters.self, Transfer_parameters.self, Transfer_log_parameters.self, Gamut_compression_parameters.self,
            Hue_weight_parameters.self, Wheels_parameters.self, Tone_curve_sigmoid_parameters.self, Tone_curve_segmented_parameters.self, Tone_curve_drago_parameters.self, Tone_curve_parameters.self,
            Tone_curve_reinhard_extended_parameters.self, Tone_curve_hable_parameters.self, Tone_curve_peak_parameters.self, Eetf_parameters.self, Night_sight.self, Channels_parameters.self,
            Color_fill.self, Chroma_key.self, Threshold_matte.self
        ]

        static let allCases =
            (grades.map { $0.function } + [
                "cube", "primary_gamut_compression", "rgb_curve", "ramp", Film_parameters.function, "range_\(Eetf_parameters.function)", "range_aces_fitted", "range_pbr_neutral",
                "range_\(Tone_curve_parameters.function)", "range_\(Tone_curve_hable_parameters.function)", Lens_vignette.function, ImagingLayout.Cloud_picture.function
            ]).map(Self.init(name:))

        let name: String

        var usage: Shader.UsageType { .colorEffect }
    }

    internal struct Table: Sendable {
        let texels: Data
        let width: Int
        let height: Int

        init(_ rows: [[SIMD4<Float>]]) {
            width = rows.lazy.map(\.count).max() ?? 0
            height = rows.count
            texels = Data(elements: rows.flatMap { [width] row in row + repeatElement(.zero, count: width - row.count) })
        }

        init(texels: Data, width: Int, height: Int) { (self.texels, self.width, self.height) = (texels, width, height) }

        init(_ stock: FilmStock) { (texels, width, height) = (stock.texels, FilmStock.extent.width, FilmStock.extent.height) }

        fileprivate var bytes: Data {
            let stride = MemoryLayout<Step_table>.stride + texels.count
            return Data(elements: [Step_table(stride: UInt32(stride), width: UInt32(width), height: UInt32(height), reserved: 0)]) + texels
        }
    }

    internal struct Step: Sendable {
        let bytes: Data
        let stage: @Sendable (any MTLDevice) throws(RenderingError) -> ImageColorStep

        init(_ record: some BitwiseCopyable, tables: [Table] = [], _ stage: @escaping @Sendable (any MTLDevice) throws(RenderingError) -> ImageColorStep) {
            bytes = Data(step: record, payload: tables.reduce(Data()) { bytes, table in bytes + table.bytes })
            self.stage = stage
        }

        init(_ record: some ColorRecord & BitwiseCopyable) { self.init(record) { _ in ImageColorStep(record) } }
    }

    internal let function: Function
    internal let view: shader_color_view
    internal let steps: [Step]

    internal static let unchanged = Self(Affine_parameters.function, in: .linear, share: 0, steps: [])

    internal init(_ name: String, in space: shader_working_space, share: Float = 1, steps: [Step]) {
        function = Function(name: name)
        view = shader_color_view(space: space, share: share)
        self.steps = steps
    }

    internal var isUnchanged: Bool { steps.isEmpty || view.share == 0 }

    internal var inline: EffectDraw { isUnchanged ? .unchanged : EffectDraw(function, view, payload: steps.reduce(Data()) { bytes, step in bytes + step.bytes }) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorEffect {
    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { drawing(in: size, context: context).inline }

    public func encode(
        source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let stated: ColorDrawing = isEnabled(context: context, budget: budget) ? drawing(in: context.size(of: destination), context: context) : ColorDrawing.unchanged
        try stated.encode(source: source, destination: destination, context: context, session: session, into: &graph)
    }
}

extension ColorDrawing {
    internal func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) {
        let stored = context.destination.stored(in: source.pixelFormat)
        let working: EffectContext
        switch view.space {
        case _ where isUnchanged:
            try graph.transferEffect(source, into: destination, context: context)
            return
        case .scene, .signal:
            try RenderingError.require(stored == context.destination.stored(in: destination.pixelFormat), .pixelFormat(destination.pixelFormat))
            working = context.withTime(context.time, destination: stored.linear)
        case .linear, .logarithmic: working = context
        }
        let device = graph.commandQueue.device
        let stages = try steps.map { step throws(RenderingError) in try step.stage(device) }
        let renderer = try Renderer.shared(for: device)
        let gamut = stored.gamut
        let graded = view.space == .logarithmic ? [ImageColorStep(Log_parameters.agx(inverted: false))] + stages + [ImageColorStep(Log_parameters.agx(inverted: true))] : stages
        let programSteps =
            switch (view.space, gamut) {
            case (.signal, _), (_, .sRGB): graded
            default: [ImageColorStep(Affine_parameters(from: gamut, to: .sRGB))] + graded + [ImageColorStep(Affine_parameters(from: .sRGB, to: gamut))]
            }
        let program = try ImageColorProgram(prepared: programSteps, using: renderer)
        try EffectLibrary.filter(Self.self, source: source, destination: destination, context: working, session: session, into: &graph) { input, output, graph throws(RenderingError) in
            switch view.share {
            case 1...: return try program.passes(from: input, into: output)
            default:
                let format: MTLPixelFormat = output.pixelFormat == .rgba32Float ? .rgba32Float : .rgba16Float
                let picture = try graph.effectTexture(like: output, format: format, label: "Effects.Grade")
                let frame = shader_effect_frame(pixel: Float(context.pixelLength), encoding: stored.linear.displayEncoding, size: 0)
                let mask = EffectLimit.Prepared(record: EffectLimit(mix: Double(view.share)).record(at: context.time), texture: nil)
                return try program.passes(from: input, into: picture) + [mask.composite(picture, over: input, into: output, frame: frame, presented: frame.encoding)]
            }
        }
    }
}

extension Affine_parameters {
    internal init(_ matrix: simd_float3x3, offset: SIMD3<Float> = .zero) {
        let (x, y, z) = matrix.columns
        self.init(matrix: .init(rows: (SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(offset, 1))))
    }

    fileprivate init(from source: Gamut, to target: Gamut) {
        let columns = [SIMD3<Double>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)].map { axis in SIMD3<Float>(source.convert(axis, to: target)) }
        self.init(simd_float3x3(columns))
    }
}

extension Log_parameters { fileprivate static func agx(inverted: Bool) -> Self { Self(curve: agx_log_curve(), inverted: inverted ? 1 : 0) } }

extension EffectLibrary {
    internal static func table(_ table: ColorDrawing.Table, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: table.width, height: table.height, mipmapped: false)
        (descriptor.storageMode, descriptor.usage) = (.shared, .shaderRead)
        let texture = try device.texture(descriptor, label: "Effects.Table")
        unsafe table.texels.withUnsafeBytes { texels in
            unsafe texels.baseAddress.map { address in
                unsafe texture.replace(
                    region: MTLRegionMake2D(0, 0, descriptor.width, descriptor.height), mipmapLevel: 0, withBytes: address, bytesPerRow: descriptor.width * MemoryLayout<SIMD4<Float>>.stride)
            }
        }
        return texture
    }
}
