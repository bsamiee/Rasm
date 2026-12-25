internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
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
        static let allCases = [
            AffineColorParameters.function, CDLParameters.function, "cube", PrimaryColorParameters.function, "primary_gamut_compression", HueRangeParameters.function, "rgb_curve", "ramp",
            FilmParameters.function, ColorRangeParameters.function, LogParameters.function, ExponentParameters.function, GammaTransferParameters.function, PQTransferParameters.function,
            HLGTransferParameters.function, TransferParameters.function, LogTransferParameters.function, GamutCompressionParameters.function, HueWeightParameters.function,
            ColorWheelParameters.function, SigmoidToneCurveParameters.function, SegmentedToneCurveParameters.function, DragoToneCurveParameters.function, ToneCurveParameters.function,
            ExtendedReinhardToneCurveParameters.function, HableToneCurveParameters.function, EETFParameters.function, "range_eetf", "range_aces_fitted", "range_pbr_neutral",
            "range_tone_curve_reinhard", "range_tone_curve_hable", ColorFillParameters.function, ChromaKeyParameters.function, ThresholdMatteParameters.function, LensVignette.function,
            ImagingLayout.CloudLayer.function
        ].map(Self.init(name:))

        let name: String

        var usage: Shader.UsageType { .colorEffect }
    }

    internal struct Table: Sendable {
        let texels: Data
        let width: Int
        let height: Int

        init(_ rows: [[SIMD4<Float>]]) {
            width = rows.map(\.count).max() ?? 0
            height = rows.count
            texels = Data(elements: rows.flatMap { [width] row in row + repeatElement(.zero, count: width - row.count) })
        }

        init(texels: Data, width: Int, height: Int) { (self.texels, self.width, self.height) = (texels, width, height) }

        init(_ stock: FilmStock) { (texels, width, height) = (stock.texels, FilmStock.extent.width, FilmStock.extent.height) }

        fileprivate var bytes: Data {
            let stride = MemoryLayout<StepTableHeader>.stride + texels.count
            return Data(elements: [StepTableHeader(stride: UInt32(stride), width: UInt32(width), height: UInt32(height), reserved: 0)]) + texels
        }
    }

    internal struct Step: Sendable {
        let bytes: Data
        let stage: @Sendable (any MTLDevice) throws(RenderingError) -> ImageColorStep

        init(_ record: some BitwiseCopyable, tables: [Table] = [], _ stage: @escaping @Sendable (any MTLDevice) throws(RenderingError) -> ImageColorStep) {
            let held = Data(elements: [record])
            let padded = held + Data(count: (16 - held.count % 16) % 16) + tables.reduce(Data()) { bytes, table in bytes + table.bytes }
            bytes = Data(elements: [ImageStepHeader(stride: UInt32(MemoryLayout<ImageStepHeader>.stride + padded.count), reserved: (0, 0, 0))]) + padded
            self.stage = stage
        }

        init(_ record: some ColorRecord & BitwiseCopyable) { self.init(record) { _ in ImageColorStep(record) } }
    }

    internal let function: Function
    internal let view: ColorView
    internal let steps: [Step]

    internal static let unchanged = Self("affine", in: .linear, share: 0, steps: [])

    internal init(_ name: String, in space: ColorWorkingSpace, share: Float = 1, steps: [Step]) {
        function = Function(name: name)
        view = ColorView(space: space, share: share)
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
        switch stated.view.share {
        case _ where stated.isUnchanged: try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph)
        case 1...: try stated.encode(source: source, destination: destination, context: context, session: session, into: &graph)
        case let share:
            let whole = ColorDrawing(stated.function.name, in: stated.view.space, steps: stated.steps)
            let blended: Limited<StatedColor> = Limited(base: StatedColor(drawing: whole), limit: EffectLimit(mix: Double(share)))
            try blended.encode(source: source, destination: destination, context: context, budget: budget, session: session, into: &graph)
        }
    }
}

private struct StatedColor: ComputeEffect {
    let drawing: ColorDrawing

    func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError)
    { try drawing.encode(source: source, destination: destination, context: context, session: session, into: &graph) }
}

extension ColorDrawing {
    internal func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) {
        let device = graph.commandQueue.device
        let stages = try steps.map { step throws(RenderingError) in try step.stage(device) }
        let renderer = try Renderer.shared(for: device)
        let (stored, target) = (context.destination.stored(in: source.pixelFormat), context.destination.stored(in: destination.pixelFormat))
        switch view.space {
        case .signal, .scene:
            try destination.requireExtent(of: [source])
            try RenderingError.require(stored == target, .pixelFormat(destination.pixelFormat))
            try EffectLibrary.encode(ImageColorProgram(prepared: stages, using: renderer).passes(from: source, into: destination), into: &graph, label: "Effects.\(function.name)")
        case .linear, .logarithmic:
            let wide = stored.linear.displayEncoding == .linearDisplayP3
            let entering = (wide ? [ImageColorStep(AffineColorParameters(from: .displayP3, to: .sRGB))] : []) + (view.space == .logarithmic ? [ImageColorStep(LogParameters.agx(inverted: false))] : [])
            let leaving = (view.space == .logarithmic ? [ImageColorStep(LogParameters.agx(inverted: true))] : []) + (wide ? [ImageColorStep(AffineColorParameters(from: .sRGB, to: .displayP3))] : [])
            let program = try ImageColorProgram(prepared: entering + stages + leaving, using: renderer)
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                try program.passes(from: input, into: output)
            }
        }
    }
}

extension AffineColorParameters {
    internal init(_ matrix: simd_float3x3, offset: SIMD3<Float> = .zero) {
        let (x, y, z) = matrix.columns
        self.init(matrix: .init(rows: (SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(offset, 1))))
    }

    fileprivate init(from source: Gamut, to target: Gamut) {
        let columns = [SIMD3<Double>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)].map { axis in SIMD3<Float>(source.convert(axis, to: target)) }
        self.init(simd_float3x3(columns))
    }
}

extension LogParameters {
    fileprivate static func agx(inverted: Bool) -> Self {
        let (below, above): (Float, Float) = (10, 15)
        let slope = 1 / (below + above)
        let black = 0.18 * exp2(-below)
        let level = { (value: Float) in PackedFloat3(x: value, y: value, z: value) }
        return Self(
            curve: LogCurveParameters(
                log2Slope: level(slope), logSideOffset: level(-slope * log2(black)), linearSideSlope: level(1), linearSideOffset: level(0), hasCamera: 1, linearSideBreak: level(black),
                linearSlope: level(slope / (black * Float(M_LN2)))), inverted: inverted ? 1 : 0)
    }
}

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
