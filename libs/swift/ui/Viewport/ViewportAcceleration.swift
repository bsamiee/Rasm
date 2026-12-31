internal import Algorithms
internal import Containers
internal import Effects
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportAcceleration: Sendable {
    @Init(label: "_") public let structure: any MTLAccelerationStructure
    public let dependencies: [any MTLAllocation]
    @Init(default: false) public let includesCurves: Bool

    private struct Geometry: Hashable {
        let positions: UInt64
        let indices: UInt64
        let vertices: Int
        let triangles: Int

        var descriptor: MTL4PrimitiveAccelerationStructureDescriptor {
            let shape = MTL4AccelerationStructureTriangleGeometryDescriptor()
            (shape.vertexFormat, shape.vertexStride, shape.indexType, shape.triangleCount) = (.float3, MemoryLayout<packed_float3>.stride, .uint32, triangles)
            shape.vertexBuffer = MTL4BufferRange(bufferAddress: positions, length: UInt64(vertices * shape.vertexStride))
            shape.indexBuffer = MTL4BufferRange(bufferAddress: indices, length: UInt64(3 * triangles * MemoryLayout<UInt32>.stride))
            let descriptor = MTL4PrimitiveAccelerationStructureDescriptor()
            descriptor.geometryDescriptors = [shape]
            return descriptor
        }
    }

    public init(of meshes: [ViewportMesh], shown: [UInt32]? = nil, from camera: ViewportCamera, mask: (Int, ViewportMesh) -> UInt8 = { _, _ in .max }, graph: inout PassGraph) throws(RenderingError) {
        let device = graph.commandQueue.device
        try RenderingError.require(device.supportsRaytracing, .rayTracing)
        let order = try ViewportMesh.selection(shown, in: meshes, on: device)
        let placements = try order.map { index throws(RenderingError) in
            let mesh = meshes[index]
            try RenderingError.require(mesh.triangles > 0, .parameters)
            let body = try mesh.placed(from: camera.origin)
            let geometry = Geometry(positions: body.positions, indices: body.triangles, vertices: mesh.vertices, triangles: mesh.triangles)
            func column(_ axis: packed_float3) -> MTLPackedFloat3 { MTLPackedFloat3Make(axis.x, axis.y, axis.z) }
            let transform = MTLPackedFloat4x3(columns: (column(body.x), column(body.y), column(body.z), column(body.origin)))
            return (geometry: geometry, index: index, transform: transform, mask: UInt32(mask(index, mesh)))
        }
        let primitives = try placements.uniqued(on: \.geometry).map { placement throws(RenderingError) in
            let mesh = meshes[placement.index]
            let buffers = try [placement.geometry.positions, placement.geometry.indices].map { address throws(RenderingError) in
                try RenderingError.require(mesh.column(at: address)?.buffer, or: .unmet(.requiredInput))
            }
            let built = try graph.build(placement.geometry.descriptor, reading: buffers)
            return (geometry: placement.geometry, structure: built, buffers: buffers)
        }
        let structures = Dictionary(uniqueKeysWithValues: primitives.map { primitive in (primitive.geometry, primitive.structure) })
        let instances = try device.buffer(of: MTLIndirectAccelerationStructureInstanceDescriptor.self, count: placements.count, options: .storageModeShared, label: "Viewport.Instances")
        let rows = unsafe instances.contents().bindMemory(to: MTLIndirectAccelerationStructureInstanceDescriptor.self, capacity: placements.count)
        try placements.enumerated().forEach { index, placement throws(RenderingError) in
            let structure = try RenderingError.require(structures[placement.geometry], or: .unavailable(.accelerationStructure))
            let descriptor = MTLIndirectAccelerationStructureInstanceDescriptor(
                transformationMatrix: placement.transform, options: .opaque, mask: placement.mask, intersectionFunctionTableOffset: 0, userID: UInt32(placement.index),
                accelerationStructureID: structure.gpuResourceID)
            unsafe (rows + index).initialize(to: descriptor)
        }
        let scene = MTL4InstanceAccelerationStructureDescriptor()
        scene.instanceDescriptorBuffer = MTL4BufferRange(bufferAddress: instances.gpuAddress, length: UInt64(instances.length))
        scene.instanceCount = placements.count
        let inputs: [any MTLAllocation] = [instances] + primitives.map(\.structure)
        let geometry = primitives.flatMap(\.buffers).uniqued(on: ObjectIdentifier.init)
        self.init(try graph.build(scene, reading: inputs), dependencies: inputs + geometry)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_exposure {
    func risen(_ path: [(toward: SIMD3<Float>, light: Float)]) throws(RenderingError) -> [viewport_sun] {
        let up = try up.unit()
        let risen = try path.map { sun throws(RenderingError) -> viewport_sun? in
            let direction = try packed_float3(sun.toward).unit()
            try RenderingError.require(sun.light.isFinite && sun.light >= 0, .parameters)
            return sun.light > 0 && simd_dot(SIMD3<Float>(direction), SIMD3<Float>(up)) > 0 ? viewport_sun(direction: direction, light: sun.light) : nil
        }.compactMap(\.self)
        return risen.isEmpty ? [viewport_sun(direction: up, light: 0)] : risen
    }
}

extension ViewportSurfaces {
    public func sunlight(
        from path: [(toward: SIMD3<Float>, light: Float)], as exposure: viewport_exposure = .standard, through scene: ViewportAcceleration, adding earlier: (any MTLTexture)? = nil,
        total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass { try exposed(as: exposure, to: exposure.risen(path), through: scene, adding: earlier, total: total, into: values) }

    public func skyExposure(
        as exposure: viewport_exposure = .standard, through scene: ViewportAcceleration, adding earlier: (any MTLTexture)? = nil, total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass { try exposed(as: exposure, to: [], through: scene, adding: earlier, total: total, into: values) }

    private func exposed(
        as exposure: viewport_exposure, to suns: [viewport_sun], through scene: ViewportAcceleration, adding earlier: (any MTLTexture)?, total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass {
        let inputs = [points.texture, normals, identities, earlier].compactMap(\.self)
        try RenderingError.require(values.device.supportsRaytracing, .rayTracing)
        try RenderingError.require(scene.structure.device === values.device, .sameDevice)
        try RenderingError.requireMatchingExtent(inputs + [total], values)
        try total.requireFormat(.rg32Float)
        try earlier?.requireFormat(.rg32Float)
        try values.requireFormat(.rg16Float, .rg32Float, .rgba16Float, .rgba32Float)
        try RenderingError.requireDisjoint(inputs, from: total)
        try RenderingError.requireDisjoint(inputs + [total], from: values)
        let record = try exposure.held.with { record throws(RenderingError) in
            (record.camera, record.up) = (try view, try exposure.up.unit())
            record.mask = exposure.mask & UInt32(UInt8.max) | (scene.includesCurves ? 1 << UInt32(UInt8.bitWidth) : 0)
        }
        let places = points.bound(0, 3)
        let read = scene.dependencies.map { held in PassResourceUsage(resource: held, access: .read(stages: .dispatch)) }
        let turns = Array((0..<(suns.isEmpty ? Int(record.rays) : suns.count)).chunks(ofCount: Int(viewport_exposure_most_rays)))
        try RenderingError.require(turns.count < 3 || total.allows(.shaderRead), .textureUsage(.shaderRead))
        @Sendable func pass(_ number: Int, from before: (any MTLTexture)?, into sum: any MTLTexture) -> Pass {
            let rays = turns[number]
            let turn = record.with { turn in
                (turn.suns, turn.rays, turn.sequence) = (suns.isEmpty ? 0 : UInt32(rays.count), UInt32(rays.count), record.sequence &+ UInt32(truncatingIfNeeded: rays.lowerBound))
            }
            let textures = [number == turns.count - 1 ? values : nil, sum, places[0], normals, identities, places[3], before]
            let rows: Pass.Argument = .array(suns.isEmpty ? [viewport_sun()] : Array(suns[rays]))
            return Pass(
                "viewport_exposed", bindings: Pass.bindings(textures, buffers: [.value(turn), .accelerationStructure(scene.structure, accesses: read), rows]), library: EffectLibrary.planLibrary,
                grid: .threads(MTLSize(width: sum.width, height: sum.height, depth: 1)))
        }
        return turns.count == 1
            ? pass(0, from: earlier, into: total)
            : .transient(.plane(.rg32Float, over: values.extent), label: "Viewport.Exposure") { spare in
                turns.indices.map { number in
                    let (before, sum) = (turns.count - number).isMultiple(of: 2) ? (total, spare) : (spare, total)
                    return pass(number, from: number == 0 ? earlier : before, into: sum)
                }
            }
    }
}
