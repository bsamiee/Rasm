internal import Algorithms
internal import EffectsLayout
internal import Foundation
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import ViewportLayout
public import simd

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
        let lit = viewport_light(camera: .init(), ground: packed_float3(x: 0, y: 0, z: 1), ambient: 1e-6, aspect: unit(aspectWeight), lamps: UInt32(lamps.count))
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
