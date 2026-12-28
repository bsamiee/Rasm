public import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct LightReadings: Sendable {
    public let table: any MTLTexture
    public let facings: (any MTLTexture)?

    public init(on device: any MTLDevice, shaped isShaped: Bool = false) throws(RenderingError) {
        func target(_ width: Int, _ height: Int) throws(RenderingError) -> any MTLTexture {
            try ImageGPU.texture(on: device, width: width, height: height, format: .rgba32Float, storage: .shared, usage: [.shaderRead, .shaderWrite])
        }
        let side = Int(imaging_light_facing_side)
        table = try target(Int(measured_columns), Int(imaging_light_row.count.rawValue))
        facings = isShaped ? try target(side, side) : nil
    }

    public func light(under lighting: imaging_lighting) -> imaging_light? {
        var light = imaging_light()
        let (rows, faces) = (Self.texels(of: table), facings.map(Self.texels))
        unsafe rows.withUnsafeBytes { rows in
            unsafe (faces ?? []).withUnsafeBytes { faces in
                unsafe withUnsafePointer(to: lighting) { lighting in
                    let (rows, faces) = unsafe (rows.assumingMemoryBound(to: Float.self), faces.assumingMemoryBound(to: Float.self))
                    unsafe imaging_light_read(lighting, rows.baseAddress.unsafelyUnwrapped, faces.isEmpty ? nil : faces.baseAddress, &light)
                }
            }
        }
        return light.found == 0 ? nil : light
    }

    private static func texels(of picture: any MTLTexture) -> [SIMD4<Float>] {
        let (width, height) = (picture.width, picture.height)
        return unsafe Array(unsafeUninitializedCapacity: width * height) { texels, count in
            unsafe picture.getBytes(
                texels.baseAddress.unsafelyUnwrapped, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            count = width * height
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_lighting {
    public init(in gamut: Gamut, seen view: shading_camera_view = .init(), likeness: Float = 0.06, height: Float = 0.7, elapsed: Float = 0, settling: Float = 0, region: Sample_region = .init()) {
        func primary(_ linear: SIMD3<Double>) -> packed_float3 { .init(SIMD3<Float>(PerceptualColor(gamut: gamut, linear: linear).xyz)) }
        self.init(
            light: .init(gamut.luminanceWeights), to_xyz: .init(c0: primary(SIMD3(1, 0, 0)), c1: primary(SIMD3(0, 1, 0)), c2: primary(SIMD3(0, 0, 1))), view: view, likeness: likeness, height: height,
            elapsed: elapsed, settling: settling, region: region)
    }

    public func plan(
        of scene: any MTLTexture, reading measures: [imaging_light_role: any MTLTexture] = [:], into readings: LightReadings, following stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let reading: [imaging_light_role: Pass.Plan.Resource?] = measures.merging([.scene: scene]) { _, scene in scene }.mapValues { texture in .texture(texture) }
        let writing: [imaging_light_role: Pass.Plan.Resource?] = [.readings: .texture(readings.table), .facings: readings.facings.map { .texture($0) }]
        return Pass.Plan(
            imaging_lighting_plan, self, size: SIMD2(scene.width, scene.height), reading: reading, writing: writing.compactMapValues(\.self), stream: stream, library: .imaging)
    }

    public func light(
        of scene: any MTLTexture, reading measures: [imaging_light_role: any MTLTexture] = [:], following stream: Pass.Plan.Stream? = nil, using renderer: Renderer
    ) async throws(RenderingError) -> imaging_light? {
        let readings = try LightReadings(on: renderer.device, shaped: [imaging_light_role.subject, .normals, .depth].contains { role in measures[role] != nil })
        _ = try await renderer.run([.plan(plan(of: scene, reading: measures, into: readings, following: stream))])
        return readings.light(under: self)
    }
}

extension imaging_light {
    public func lamp(seen view: shading_camera_view, albedo: Float = 0.18) -> Relighting_lamp { imaging_light_lamp(self, view.camera, albedo) }
}
