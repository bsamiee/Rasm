internal import Containers
internal import Effects
public import EffectsLayout
internal import Encoding
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportSplats: Sendable {
    public let rows: any MTLBuffer
    public let harmonics: any MTLBuffer
    public private(set) var indices: Range<Int>
    public var count: Int { indices.count }
    public let degree: Int
    public let origin: SIMD3<Double>
    public var rowBytes: Range<Int> { bytes(at: layout.rows, stride: MemoryLayout<effect_splat>.stride) }
    public var harmonicBytes: Range<Int> { bytes(at: layout.harmonics, stride: layout.terms * MemoryLayout<[3 of Float16]>.stride) }
    private let layout: (rows: Int, harmonics: Int, terms: Int)

    public init(rows: any MTLBuffer, rowOffset: Int = 0, harmonics: any MTLBuffer, harmonicOffset: Int = 0, count: Int, degree: Int, from origin: SIMD3<Double> = .zero) throws(RenderingError) {
        try RenderingError.require(rows.device === harmonics.device, .sameDevice)
        let terms = try Self.terms(for: count, degree: degree, from: origin)
        func fits<Element>(_ buffer: any MTLBuffer, at offset: Int, holding elements: Int, of _: Element.Type) -> Bool {
            (0...buffer.length).contains(offset) && elements <= (buffer.length - offset) / MemoryLayout<Element>.stride
                && (buffer.gpuAddress + UInt64(offset)).isMultiple(of: UInt64(MemoryLayout<Element>.alignment))
        }
        try RenderingError.require(
            fits(rows, at: rowOffset, holding: count, of: effect_splat.self) && fits(harmonics, at: harmonicOffset, holding: count * terms, of: [3 of Float16].self), .parameters)
        (self.rows, self.harmonics, layout) = (rows, harmonics, (rowOffset, harmonicOffset, terms))
        (indices, self.degree, self.origin) = (0..<count, degree, origin)
    }

    public init(_ splats: [effect_splat], harmonics: [SIMD3<Float>], degree: Int? = nil, from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        let degree = degree ?? (Int(Double(harmonics.count / max(splats.count, 1)).squareRoot()) - 1)
        let terms = try Self.terms(for: splats.count, degree: degree, from: origin)
        try RenderingError.require(harmonics.count == splats.count * terms && splats.allSatisfy(\.isDrawable), .parameters)
        self.harmonics = try device.buffer(writing: harmonics.count, as: [3 of Float16].self, label: "Viewport.SplatHarmonics") { output throws(RenderingError) in
            try harmonics.forEach { color throws(RenderingError) in
                let rgb = SIMD3<Float16>(color)
                try RenderingError.require(rgb.isFinite, .parameters)
                output.append([rgb.x, rgb.y, rgb.z])
            }
        }
        rows = try device.buffer(copying: splats.span, label: "Viewport.Splats")
        layout = (0, 0, terms)
        (indices, self.degree, self.origin) = (splats.indices, degree, origin)
    }

    public subscript(range: Range<Int>) -> Self {
        get throws(RenderingError) {
            try RenderingError.require(!range.isEmpty && indices.contains(range), .region)
            var view = self
            view.indices = range
            return view
        }
    }

    public func index(for identity: UInt32) -> Int? { identity > 0 && identity <= count ? indices.lowerBound + Int(identity) - 1 : nil }

    private func bytes(at offset: Int, stride: Int) -> Range<Int> { (offset + indices.lowerBound * stride)..<(offset + indices.upperBound * stride) }

    private static func terms(for count: Int, degree: Int, from origin: SIMD3<Double>) throws(RenderingError) -> Int {
        try RenderingError.require(none: effect_splats.refusals(of: Double(degree), at: \.degree))
        try RenderingError.require((1...1 << 28).contains(count) && origin.isFinite, .parameters)
        return (degree + 1) * (degree + 1)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_splat {
    public init(center: SIMD3<Float>, opacity: Float, axes: simd_float3x3) {
        let (first, second, third) = axes.columns
        self.init(center: packed_float3(center), opacity: opacity.isFinite ? min(max(opacity, 0), 1) : opacity, axes: (packed_float3(first), packed_float3(second), packed_float3(third)))
    }

    fileprivate var isDrawable: Bool { (0...1).contains(opacity) && SIMD3<Float>(center).isFinite && SIMD3<Float>(axes.0).isFinite && SIMD3<Float>(axes.1).isFinite && SIMD3<Float>(axes.2).isFinite }
}

extension ViewportSplats {
    public func withSprites(
        _ splats: effect_splats = .whole, from camera: ViewportCamera, size: SIMD2<Int>, cut section: ViewportSection? = nil,
        @ListBuilder<Pass> _ draw: @escaping @Sendable (Pass.Plan.Resource, shading_camera_view) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) -> Pass {
        try RenderingError.require(all(SIMD3<Float>(splats.lower) .<= SIMD3<Float>(splats.upper)), .parameters)
        let limit = rows.device.maxBufferLength / MemoryLayout<effect_sprite>.stride
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        let view = try camera.views(over: size, from: origin).local
        let placed = try splats.with { drawing throws(RenderingError) in
            (drawing.capacity, drawing.degree, drawing.view) = (UInt32(count), UInt32(degree), view)
            drawing.cut = try section?.record(seen: view, from: origin).cut ?? splats.cut
        }
        let (records, colors) = (rowBytes, harmonicBytes)
        let reading: [effect_splats_role: Pass.Plan.Resource?] = [
            .splats: .buffer(rows, offset: records.lowerBound, length: records.count), .harmonics: .buffer(harmonics, offset: colors.lowerBound, length: colors.count)
        ]
        return .transient(of: effect_sprite.self, count: count, label: "Viewport.SplatSprites") { buffer throws(RenderingError) in
            let projected = Pass.Plan.Resource.buffer(buffer, length: count * MemoryLayout<effect_sprite>.stride)
            Pass.plan(Pass.Plan(unsafe effect_splat_sprites_plan, placed, size: size, reading: reading, writing: [.sprites: projected], library: EffectLibrary.planLibrary))
            try draw(projected, view)
        }
    }
}

extension ViewportSurfaces {
    public func splatted(
        _ cloud: ViewportSplats, as splats: effect_splats = .whole, drawn sprites: effect_sprites = .standard, cut section: ViewportSection? = nil, over scene: (any MTLTexture)? = nil,
        through volumes: [effect_volume_role: any MTLTexture] = [:], into picture: any MTLTexture, writing results: [effect_sprites_role: any MTLTexture] = [:]
    ) throws(RenderingError) -> [Pass] {
        let outputs: Set<effect_sprites_role> = [.picture, .surface, .nearest, .motion, .identity]
        try RenderingError.require(outputs.isSuperset(of: results.keys) && results[.picture, default: picture] === picture, .parameters)
        try RenderingError.require(cloud.rows.device === picture.device, .sameDevice)
        try picture.requireFormat(.rgba16Float)
        try results[.surface]?.requireFormat(.rgba16Float)
        try results[.nearest]?.requireFormat(.r32Float)
        try results[.motion]?.requireFormat(.rg16Float)
        try results[.identity]?.requireFormat(.r32Uint)
        let targets = results.merging([.picture: picture]) { _, picture in picture }
        let planes: [effect_sprites_role: (any MTLTexture)?] = [.scene: scene ?? volumes[.bent], .light: volumes[.light], .transmission: volumes[.transmission]]
        let inputs = planes.compactMapValues(\.self)
        let slices: [effect_sprites_role: any MTLTexture]
        switch (volumes[.froxel_light], volumes[.froxel_transmission]) {
        case (nil, nil): slices = [:]
        case (let light?, let transmission?):
            try RenderingError.require(light.device === picture.device, .sameDevice)
            try RenderingError.requireMatchingExtent([transmission], light, type: .type3D)
            slices = [.froxel_light: light, .froxel_transmission: transmission]
        default: throw .unmet(.requiredInput)
        }
        try RenderingError.requireMatchingExtent([points.texture] + inputs.values + results.values, picture)
        let textures = inputs.merging(slices) { plane, _ in plane }
        try RenderingError.requireDisjoint([points.depths].compactMap(\.self) + textures.values, from: targets.values)
        try RenderingError.require(none: effect_sprites.refusals(of: Double(sprites.tiles), at: \.tiles))
        try RenderingError.require(picture.extent.max() <= Int(shading_grid_longest_side), .region)
        let entries = min(Int(UInt32.max), picture.device.maxBufferLength / MemoryLayout<SIMD2<UInt32>>.stride)
        let limit = entries / Int(sprites.tiles)
        try RenderingError.require(cloud.count <= limit, .capacity(cloud.count, limit: limit))
        let reading = textures.mapValues { Pass.Plan.Resource.texture($0) }
        let writing = targets.mapValues { Pass.Plan.Resource.texture($0) }
        return try withDepths { _, depths throws(RenderingError) in
            try cloud.withSprites(splats, from: camera, size: picture.extent, cut: section) { projected, view in
                let drawn = sprites.with { drawing in (drawing.capacity, drawing.view) = (UInt32(cloud.count), view) }
                let bound = reading.merging([.depth: .texture(depths), .sprites: projected]) { _, resource in resource }
                Pass.plan(Pass.Plan(unsafe effect_sprites_plan, drawn, size: picture.extent, reading: bound, writing: writing, library: EffectLibrary.planLibrary))
            }
        }
    }
}
