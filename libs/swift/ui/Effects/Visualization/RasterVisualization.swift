internal import Algorithms
internal import ChartsLayout
internal import EffectsLayout
internal import Foundation
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import ViewportLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct SpectrogramRing: Sendable {
    public enum Input: UInt32, Sendable {
        case amplitude
        case decibels
    }

    public enum FrequencyAxis: Sendable {
        case linear(ClosedRange<Float>)
        case logarithmic(ClosedRange<Float>)
    }

    public let texture: any MTLTexture
    public let head: Int
    public let populatedColumns: Int
    public let encoding: Input

    public init(device: any MTLDevice, timeColumns: Int, frequencyBins: Int) throws(RenderingError) {
        try RenderingError.require(timeColumns > 0 && frequencyBins > 0, .parameters)
        texture = try RasterVisualization.scratch(on: device, .r32Float, width: timeColumns, height: frequencyBins, label: "Spectrogram")
        (head, populatedColumns, encoding) = (0, 0, .decibels)
    }

    public func appending(_ levels: any MTLBuffer, encoding: Input, offset: Int = 0) throws(RenderingError) -> (next: Self, pass: Pass) {
        let bins = texture.height
        try RenderingError.require(levels.device === texture.device, .sameDevice)
        try RenderingError.require(offset >= 0 && offset.isMultiple(of: MemoryLayout<Float>.alignment) && offset <= levels.length - bins * MemoryLayout<Float>.stride, .parameters)
        let cells = chart_cells(values: chart_column(levels, offset: offset), columns: 1, left: UInt32(head), top: 0, reserved: 0)
        let read = PassResourceUsage(resource: levels, access: .read(stages: .dispatch))
        let pass = EffectLibrary.pass("chart_cells_stored", textures: [texture], buffers: [.value(cells, accesses: [read])], grid: .threads(RasterVisualization.grid(1, bins)))
        return (Self(texture: texture, head: (head + 1) % texture.width, populatedColumns: min(populatedColumns + 1, texture.width), encoding: encoding), pass)
    }

    public func resolve(into target: any MTLTexture, decibels domain: ClosedRange<Float>, frequencies: FrequencyAxis, ramp: VisualizationRamp) throws(RenderingError) -> Pass {
        let bounds = try domain.axis()
        let (low, high, transfer): (Float, Float, value_transfer) =
            switch frequencies {
            case .linear(let bins): (max(0, bins.lowerBound), max(0, bins.upperBound), .linear)
            case .logarithmic(let bins): (max(1, bins.lowerBound), max(1, bins.upperBound), .logarithmic)
            }
        try RenderingError.require(low.isFinite && high.isFinite, .parameters)
        try RenderingError.require(populatedColumns > 0, .parameters)
        var level = value_scale(from: bounds.x, to: bounds.x + bounds.y)
        switch encoding {
        case .decibels: ()
        case .amplitude:
            level = value_scale(from: pow(10, level.lowest / 20), to: pow(10, level.highest / 20))
            level.transfer = .logarithmic
        }
        let (columns, bins) = (Float(texture.width), Float(texture.height))
        var pitch = value_scale(from: low, to: high)
        pitch.transfer = transfer
        return unsafe ScaledPicture(texture, on: level, into: target).with { picture in
            unsafe picture.record.frame.up = pitch
            unsafe picture.record.frame.origin = SIMD2(0, Float(target.height))
            unsafe picture.record.frame.extent = SIMD2(Float(target.width), -Float(target.height))
            unsafe picture.record.lattice.across = value_scale(from: columns - Float(populatedColumns), to: columns)
            unsafe picture.record.lattice.up = value_scale(from: -0.5, to: bins - 0.5)
            unsafe picture.record.lattice.columns = UInt32(populatedColumns)
            unsafe picture.record.lattice.first = populatedColumns == texture.width ? UInt32(head) : 0
            unsafe picture.record.smoothing = 1
        }.pass(ramp)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RasterVisualization: Sendable {
    public enum Comparison: Equatable, Sendable {
        case split(location: Float, along: Axis)
        case blink(showSecond: Bool)
        case perceptual(tolerance: Float, gain: Float, alignmentRadius: UInt8)
        case signedLightness(tolerance: Float, gain: Float, alignmentRadius: UInt8)

        internal func record(alignment: metal_packed_float3x2, colors: UInt32) -> shader_image_comparison {
            let difference = { (mode: shader_comparison_mode, tolerance: Float, gain: Float, reach: UInt8) in
                shader_image_comparison(alignment: alignment, mode: mode, vertical: 0, divider: 0, tolerance: max(0, tolerance), gain: max(0, gain), reach: UInt32(reach), colors: colors)
            }
            let divided = { (divider: Float, axis: Axis) in
                shader_image_comparison(alignment: alignment, mode: .split, vertical: axis == .vertical ? 1 : 0, divider: divider, tolerance: 0, gain: 0, reach: 0, colors: colors)
            }
            return switch self {
            case .split(let divider, let axis): divided(RasterVisualization.unit(divider), axis)
            case .blink(let second): divided(second ? -1 : 2, .horizontal)
            case .perceptual(let tolerance, let gain, let reach): difference(.perceptual, tolerance, gain, reach)
            case .signedLightness(let tolerance, let gain, let reach): difference(.signed_lightness, tolerance, gain, reach)
            }
        }
    }

    public enum Direction: Sendable {
        case vectors
        case axes
    }

    public static func compare(
        _ reference: any MTLTexture, with candidate: any MTLTexture, into target: any MTLTexture, mode: Comparison, ramp: VisualizationRamp, alignment: simd_float3x3 = matrix_identity_float3x3
    ) throws(RenderingError) -> [Pass] {
        let columns = metal_packed_float3x2(rows: (SIMD2(alignment[0].x, alignment[0].y), SIMD2(alignment[1].x, alignment[1].y), SIMD2(alignment[2].x, alignment[2].y)))
        let record = mode.record(alignment: columns, colors: ramp.count)
        let most = Int(shader_comparison_most_reach)
        try RenderingError.require(Int(record.reach) <= most, .capacity(Int(record.reach), limit: most))
        let compared = { (first: any MTLTexture, second: any MTLTexture) in
            EffectLibrary.pass("image_compare", textures: [target, first, second], buffers: [.value(record), .array(ramp.stops, accesses: [])])
        }
        let perceived = { (picture: any MTLTexture) throws(RenderingError) in
            let output = try scratch(on: target.device, .rgba16Float, width: picture.width, height: picture.height, label: "ComparedOklab")
            return (texture: output, pass: EffectLibrary.pass("image_oklab", textures: [output, picture]))
        }
        switch record.mode {
        case .split: return [compared(reference, candidate)]
        case .perceptual, .signed_lightness:
            let first = try perceived(reference)
            let second = try perceived(candidate)
            return [first.pass, second.pass, compared(first.texture, second.texture)]
        }
    }

    public static func heatCells(
        _ values: any MTLTexture, into target: any MTLTexture, domain: ClosedRange<Float>, ramp: VisualizationRamp, gap: Float = 0, cornerRadius: Float = 0, smoothing: Float = 0, levels: UInt16 = 0,
        missing: SIMD4<Float> = .zero, hatch: SIMD4<Float> = .zero, hatchPitch: Float = 8, hatchAngle: Float = .pi / 4, hatchWidth: Float = 2, hatchPhase: Float = 0
    ) throws(RenderingError) -> Pass {
        let scale = try domain.scale()
        let (pitch, turn, thickness) = (max(1, hatchPitch), hatchAngle.isFinite ? hatchAngle.truncatingRemainder(dividingBy: 2 * .pi) : 0, hatchWidth.isFinite ? max(0, hatchWidth) : 0)
        let phase = hatchPhase.isFinite ? hatchPhase.truncatingRemainder(dividingBy: 1) : 0
        return unsafe ScaledPicture(values, on: levels > 1 ? scale.banded(into: Float(levels)) : scale, into: target).with { picture in
            unsafe picture.record.edge.gap = SIMD2(repeating: max(0, gap))
            unsafe picture.record.edge.corners = SIMD4(repeating: max(0, cornerRadius))
            unsafe picture.record.smoothing = unit(smoothing)
            unsafe picture.record.missing = missing
            unsafe picture.record.hatch_ink = hatch
            unsafe picture.record.hatch = hatch_family.lines.with { family in
                family.angle = .pi / 2 - turn
                family.origin = phase * pitch * SIMD2(cos(turn), -sin(turn))
                family.spacing = pitch
                family.pen = thickness
            }
        }.pass(ramp)
    }

    public static func hillshade(
        _ terrain: any MTLTexture, into target: any MTLTexture, cellSize: SIMD2<Float>, exaggeration: Float, lights: [TerrainLight], ramp: VisualizationRamp, ambient: Float = 0.25,
        strength: Float = 1, aspectWeight: Float = 0.25
    ) throws(RenderingError) -> [Pass] {
        let shone = lights.filter { $0.weight > 0 }
        try RenderingError.require(shone.count <= Int(metal_most_lamps), .capacity(shone.count, limit: Int(metal_most_lamps)))
        let plane =
            switch ViewportPlane(origin: .zero, normal: SIMD3(0, 0, 1), xAxis: SIMD3(1, 0, 0)) {
            case let level?: level
            case nil: throw RenderingError.unmet(.parameters)
            }
        let device = target.device
        let (width, height) = (target.width, target.height)
        let surface = ViewportSurfaces(
            worldPosition: try scratch(on: device, .rgba32Float, width: width, height: height, label: "TerrainPositions"),
            worldNormal: try scratch(on: device, .rgba16Float, width: width, height: height, label: "TerrainNormals"))
        let received = try scratch(on: device, .rg16Float, width: width, height: height, label: "TerrainLight")
        let whole = max(shone.reduce(0) { $0 + $1.weight }, .leastNormalMagnitude)
        let radius: Float = 0.00465
        let lamps = shone.map { light in
            var lamp = metal_light()
            lamp.shape = .distant
            lamp.center = packed_float3(light.toward)
            lamp.angular_radius = radius
            lamp.radiance = packed_float3(SIMD3(repeating: light.weight / (whole * .pi * sin(radius) * sin(radius))))
            return lamp
        }
        let flat = shone.isEmpty ? 1 : max(shone.reduce(0) { $0 + $1.weight * max($1.toward.z, 0) } / whole, 1e-6)
        let shading = max(unit(strength) * (1 - unit(ambient)), 1e-6)
        let lit = viewport_light(
            camera: .init(), ground: packed_float3(x: 0, y: 0, z: 1), ambient: 1e-6, aspect: unit(aspectWeight), lamps: UInt32(lamps.count))
        let toned = viewport_tone_table.captured.with { table in
            table.across = .init(tone: .light, range: SIMD2(1, 0))
            table.down = .init(tone: .measure, range: SIMD2(1 - 1 / shading, 1) / flat)
            table.light = packed_float3(x: 0, y: 0, z: 1)
        }
        return [
            try ViewportTerrain(terrain, on: plane, cell: cellSize, rise: exaggeration).mapped(into: surface),
            try lit.pass(into: received, reading: surface.textures, tables: [nil], arguments: [.array(lamps.isEmpty ? [metal_light()] : lamps)]),
            try toned.pass(into: target, reading: surface.textures, tables: [steepness(ramp, on: device), nil, received], arguments: [.array([SIMD4<Float>.one])])
        ]
    }

    private static func steepness(_ ramp: VisualizationRamp, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let columns = 256
        let colors = (0..<columns).map { column -> SIMD4<Float> in
            let place = acos(1 - Float(column) / Float(columns - 1)) / (.pi / 2) * Float(ramp.stops.count - 1)
            let low = min(Int(place), ramp.stops.count - 1)
            let color = simd_mix(ramp.stops[low], ramp.stops[min(low + 1, ramp.stops.count - 1)], SIMD4(repeating: place - Float(low)))
            return SIMD4(color.lowHalf * color.w, SIMD2(color.z * color.w, color.w))
        }
        return try ImageColorTable(colors.map { SIMD4(0, 0, 0, $0.w) } + colors, on: device, rowWidth: columns).texture
    }

    public static func lineConvolution(
        _ vectors: any MTLTexture, into target: any MTLTexture, direction: Direction, ramp: VisualizationRamp, magnitude: ClosedRange<Float>, length: Float, noiseScale: Float, steps: UInt8 = 16,
        phase: Float = 0, contrast: Float = 1, tintVariation: Float = 0.5, ripple: Float = 0.3, seed: UInt32 = 0
    ) throws(RenderingError) -> [Pass] {
        let scale = try magnitude.axis()
        let most = Int(shader_most_convolution_steps)
        try RenderingError.require(Int(steps) <= most, .capacity(Int(steps), limit: most))
        let count = max(1, Int(steps))
        let turn = phase.isFinite ? phase.truncatingRemainder(dividingBy: 1) : 0
        let share = unit(ripple)
        let axes: UInt32 = direction == .axes ? 1 : 0
        let weights = (1...count).map { step -> SIMD2<Float> in
            let place = Float(step) / Float(count + 1)
            let waves = SIMD2(cos(2 * .pi * (-place - turn)), cos(2 * .pi * (place - turn)))
            return (0.5 + 0.5 * cos(.pi * place)) * (1 - share + share * waves)
        }
        let tile = Int(shader_convolution_tile)
        let noise = try scratch(on: target.device, .r8Unorm, width: tile, height: tile, label: "ConvolutionNoise")
        let field = try scratch(on: target.device, .rgba16Float, width: vectors.width, height: vectors.height, label: "ConvolutionField")
        let record = shader_line_convolution(
            grain: extent(target) / (max(0.5, noiseScale) * Float(tile)), length: max(0, length), drift: turn / Float(tile), contrast: max(0, contrast), tint: unit(tintVariation),
            steps: UInt32(count), axes: axes, colors: ramp.count)
        return [
            EffectLibrary.pass("convolution_noise", textures: [noise], buffers: [.value(seed)]),
            EffectLibrary.pass("convolution_field", textures: [field, vectors], buffers: [.value(shader_convolution_field(lowest: scale.x, span: scale.y, axes: axes))]),
            EffectLibrary.pass("line_convolution", textures: [target, field, noise], buffers: [.value(record), .array(ramp.stops, accesses: []), .array(weights, accesses: [])])
        ]
    }
}

extension RasterVisualization {
    static func grid(_ width: Int, _ height: Int = 1, _ depth: Int = 1) -> MTLSize { MTLSize(width: width, height: height, depth: depth) }

    static func extent(_ texture: any MTLTexture) -> SIMD2<Float> { SIMD2(Float(texture.width), Float(texture.height)) }

    static func nonnegative(_ value: Float, fallback: Float = 0) -> Float { value.isFinite ? max(value, 0) : fallback }

    static func unit(_ value: Float) -> Float { min(nonnegative(value), 1) }

    static func scratch(on device: any MTLDevice, _ format: MTLPixelFormat, width: Int, height: Int, label: String) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        return try device.texture(descriptor, label: label)
    }

    static func spans<Element>(_ rows: [[Element]]) throws(RenderingError) -> [SIMD2<UInt32>] {
        let limit = Int(UInt32.max)
        let offsets = rows.reductions(0) { offset, row in offset + row.count }
        let count = offsets.last ?? 0
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        return offsets.adjacentPairs().map { start, end in SIMD2(UInt32(start), UInt32(end)) }
    }
}
