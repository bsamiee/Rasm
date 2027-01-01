internal import Algorithms
internal import Containers
internal import Effects
internal import Encoding
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ViewportLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportAcceleration: Sendable {
    public struct Instance: Sendable {
        public let structure: any MTLAccelerationStructure
        public let includesCurves: Bool
        fileprivate let buffers: [any MTLBuffer]
        public var origin: SIMD3<Double>
        public var axes: simd_float3x3 = matrix_identity_float3x3
        public var translation: SIMD3<Double> = .zero
        public var mask: UInt8 = .max
        public var userID: UInt32 = 0

        fileprivate func descriptor(from place: SIMD3<Double>) throws(RenderingError) -> MTLIndirectAccelerationStructureInstanceDescriptor {
            let offset = SIMD3<Float>(origin - place + translation)
            let determinant = simd_determinant(axes)
            try RenderingError.require(offset.isFinite && determinant.isFinite && determinant != 0, .parameters)
            func column(_ axis: SIMD3<Float>) -> MTLPackedFloat3 { MTLPackedFloat3Make(axis.x, axis.y, axis.z) }
            let transform = MTLPackedFloat4x3(columns: (column(axes[0]), column(axes[1]), column(axes[2]), column(offset)))
            return MTLIndirectAccelerationStructureInstanceDescriptor(
                transformationMatrix: transform, options: .opaque, mask: UInt32(mask), intersectionFunctionTableOffset: 0, userID: userID, accelerationStructureID: structure.gpuResourceID)
        }
    }

    private struct Geometry: Hashable {
        let positions: UInt64
        let indices: UInt64
        let vertices: Int
        let triangles: Int

        var descriptor: MTL4PrimitiveAccelerationStructureDescriptor {
            let shape = MTL4AccelerationStructureTriangleGeometryDescriptor()
            (shape.indexType, shape.triangleCount) = (.uint32, triangles)
            shape.vertexBuffer = MTL4BufferRange(bufferAddress: positions, length: UInt64(vertices * MemoryLayout<packed_float3>.stride))
            shape.indexBuffer = MTL4BufferRange(bufferAddress: indices, length: UInt64(triangles * MemoryLayout<[3 of UInt32]>.stride))
            return ViewportAcceleration.primitive(shape)
        }
    }

    fileprivate static func primitive(_ shape: MTL4AccelerationStructureGeometryDescriptor) -> MTL4PrimitiveAccelerationStructureDescriptor {
        shape.opaque = true
        let descriptor = MTL4PrimitiveAccelerationStructureDescriptor()
        descriptor.geometryDescriptors = [shape]
        return descriptor
    }

    public let structure: any MTLAccelerationStructure
    public let dependencies: [any MTLAllocation]
    public let includesCurves: Bool
    public let instances: [Instance]
    public let origin: SIMD3<Double>?

    public init(_ structure: any MTLAccelerationStructure, dependencies: [any MTLAllocation], includesCurves: Bool = false, from origin: SIMD3<Double>? = nil) {
        self.structure = structure
        self.dependencies = dependencies
        self.includesCurves = includesCurves
        instances = []
        self.origin = origin
    }

    public static func casters(
        of meshes: [ViewportMesh], shown: [UInt32]? = nil, mask: (Int, ViewportMesh) -> UInt8 = { _, _ in .max }, scratchBudget: Int? = nil, graph: inout PassGraph
    ) throws(RenderingError) -> [Instance] {
        let device = graph.commandQueue.device
        let order = try ViewportMesh.selection(shown, in: meshes, on: device)
        let selected = try order.map { index throws(RenderingError) in
            let mesh = meshes[index]
            try RenderingError.require(mesh.triangles > 0, .parameters)
            let geometry = Geometry(positions: mesh.columns.positions, indices: mesh.columns.triangles, vertices: mesh.vertices, triangles: mesh.triangles)
            return (geometry: geometry, index: index, mask: mask(index, mesh))
        }
        let primitives = selected.uniqued(on: \.geometry)
        let columns = try primitives.map { entry throws(RenderingError) in
            try [entry.geometry.positions, entry.geometry.indices].map { address throws(RenderingError) in
                try RenderingError.require(ViewportMesh.column(at: address, in: meshes[entry.index].buffers)?.buffer, or: .unmet(.requiredInput))
            }
        }
        let buffers = columns.flatMap(\.self).uniqued(on: ObjectIdentifier.init)
        let built = try graph.build(primitives.map(\.geometry.descriptor), reading: buffers, scratchBudget: scratchBudget ?? device.maxBufferLength)
        let structures = Dictionary(uniqueKeysWithValues: zip(primitives.lazy.map(\.geometry), zip(built.structures, columns)))
        return try selected.map { entry throws(RenderingError) in
            let mesh = meshes[entry.index]
            let (structure, inputs) = try RenderingError.require(structures[entry.geometry], or: .unavailable(.accelerationStructure))
            return Instance(
                structure: structure, includesCurves: false, buffers: inputs, origin: mesh.origin, axes: mesh.axes, translation: mesh.translation, mask: entry.mask, userID: UInt32(entry.index))
        }
    }

    public init(
        of meshes: [ViewportMesh] = [], shown: [UInt32]? = nil, instances: [Instance] = [], from camera: ViewportCamera, mask: (Int, ViewportMesh) -> UInt8 = { _, _ in .max },
        scratchBudget: Int? = nil, graph: inout PassGraph
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try RenderingError.require(device.supportsRaytracing, .rayTracing)
        try RenderingError.require(instances.allSatisfy { instance in instance.structure.device === device }, .sameDevice)
        let limit = min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<MTLIndirectAccelerationStructureInstanceDescriptor>.stride)
        let count = (shown?.count ?? meshes.count) + instances.count
        try RenderingError.require(count > 0, .requiredInput)
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        let placed = try meshes.isEmpty && shown == nil ? instances : Self.casters(of: meshes, shown: shown, mask: mask, scratchBudget: scratchBudget, graph: &graph) + instances
        let rows = try device.buffer(of: MTLIndirectAccelerationStructureInstanceDescriptor.self, count: count, options: .storageModeShared, label: "Viewport.Instances")
        let storage = unsafe UnsafeMutableRawBufferPointer(start: rows.contents(), count: rows.length).bindMemory(to: MTLIndirectAccelerationStructureInstanceDescriptor.self)
        try placed.enumerated().forEach { index, instance throws(RenderingError) in
            let descriptor = try instance.descriptor(from: camera.origin)
            unsafe storage.initializeElement(at: index, to: descriptor)
        }
        let scene = MTL4InstanceAccelerationStructureDescriptor()
        scene.instanceDescriptorBuffer = MTL4BufferRange(bufferAddress: rows.gpuAddress, length: UInt64(rows.length))
        scene.instanceCount = count
        let unique = placed.uniqued { instance in ObjectIdentifier(instance.structure) }
        let inputs: [any MTLAllocation] = [rows] + unique.map(\.structure)
        structure = try graph.build(scene, reading: inputs)
        dependencies = inputs + unique.flatMap(\.buffers).uniqued(on: ObjectIdentifier.init)
        includesCurves = unique.contains(where: \.includesCurves)
        self.instances = placed
        origin = camera.origin
    }
}

extension ViewportAcceleration.Instance {
    public init(tubes: [CubicTube], from origin: SIMD3<Double> = .zero, scratchBudget: Int? = nil, graph: inout PassGraph) throws(RenderingError) {
        let device = graph.commandQueue.device
        try RenderingError.require(device.supportsRaytracing, .rayTracing)
        try RenderingError.require(!tubes.isEmpty, .requiredInput)
        let width = tubes[0].controls.count
        let limit = Int(UInt32.max) / width
        try RenderingError.require(tubes.count <= limit, .capacity(tubes.count, limit: limit))
        try RenderingError.require(origin.isFinite && tubes.allSatisfy(\.hasValidControls), .parameters)
        let controls = try device.buffer(packing: tubes.lazy.map(\.controls), label: "Viewport.Controls")
        let indices = try device.buffer(packing: tubes.indices.lazy.map { index in UInt32(index * width) }, label: "Viewport.Segments")
        let stride = MemoryLayout<SIMD4<Float>>.stride
        let offset = MemoryLayout<packed_float3>.stride
        let shape = MTL4AccelerationStructureCurveGeometryDescriptor()
        shape.controlPointBuffer = MTL4BufferRange(bufferAddress: controls.gpuAddress, length: UInt64(controls.length))
        shape.radiusBuffer = MTL4BufferRange(bufferAddress: controls.gpuAddress + UInt64(offset), length: UInt64(controls.length - offset))
        shape.indexBuffer = MTL4BufferRange(bufferAddress: indices.gpuAddress, length: UInt64(indices.length))
        (shape.controlPointStride, shape.radiusStride, shape.indexType) = (stride, stride, .uint32)
        (shape.controlPointCount, shape.segmentCount, shape.segmentControlPointCount) = (width * tubes.count, tubes.count, width)
        (shape.curveBasis, shape.curveEndCaps) = (.bezier, .sphere)
        let inputs = [controls, indices]
        let built = try graph.build([ViewportAcceleration.primitive(shape)], reading: inputs, scratchBudget: scratchBudget ?? device.maxBufferLength)
        self.init(structure: built.structures[0], includesCurves: true, buffers: inputs, origin: origin)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_exposure {
    func risen(_ path: [(toward: SIMD3<Float>, light: Float)]?) throws(RenderingError) -> [viewport_sun] {
        let up = try up.unit()
        let suns = try (path ?? []).map { sun throws(RenderingError) -> viewport_sun in
            let direction = try packed_float3(sun.toward).unit()
            try RenderingError.require(sun.light.isFinite && sun.light >= 0, .parameters)
            return viewport_sun(direction: direction, light: sun.light)
        }
        let vertical = SIMD3<Float>(up)
        let risen = suns.filter { sun in sun.light > 0 && simd_dot(SIMD3<Float>(sun.direction), vertical) > 0 }
        return path != nil && risen.isEmpty ? [viewport_sun(direction: up, light: 0)] : risen
    }
}

extension ViewportSurfaces {
    public func exposure(
        from path: [(toward: SIMD3<Float>, light: Float)]? = nil, as exposure: viewport_exposure = .standard, through scene: ViewportAcceleration, adding earlier: (any MTLTexture)? = nil,
        total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass {
        let suns = try exposure.risen(path)
        let inputs = [points.texture, normals, identities, earlier].compactMap(\.self)
        try RenderingError.require(values.device.supportsRaytracing, .rayTracing)
        try RenderingError.require(scene.structure.device === values.device, .sameDevice)
        try RenderingError.requireMatchingExtent(inputs + [total], values)
        try total.requireFormat(.rg32Float)
        try earlier?.requireFormat(.rg32Float)
        try values.requireFormat(.rg16Float, .rg32Float, .rgba16Float, .rgba32Float)
        try RenderingError.requireDisjoint(inputs, from: [total, values])
        try RenderingError.require(inputs.allSatisfy { $0.allows(.shaderRead) }, .textureUsage(.shaderRead))
        try RenderingError.require(total.allows(.shaderWrite) && values.allows(.shaderWrite), .textureUsage(.shaderWrite))
        let record = try exposure.held.with { record throws(RenderingError) in
            (record.camera, record.up) = (try views(from: scene.origin).local, try exposure.up.unit())
            record.mask = exposure.mask & UInt32(UInt8.max) | (scene.includesCurves ? 1 << UInt32(UInt8.bitWidth) : 0)
        }
        let places = points.bound(viewport_surface_role.positions, .depths)
        let read = scene.dependencies.map { held in PassResourceUsage(resource: held, access: .read(stages: .dispatch)) }
        let acceleration = Pass.Argument.accelerationStructure(scene.structure, accesses: read)
        let count = suns.isEmpty ? Int(record.rays) : suns.count
        let limit = Int(viewport_exposure_most_rays)
        try RenderingError.require(count <= 2 * limit || total.allows(.shaderRead), .textureUsage(.shaderRead))
        @Sendable func pass(_ rays: Range<Int>, from before: (any MTLTexture)?, into sum: any MTLTexture) -> Pass {
            let turn = record.with { turn in
                (turn.suns, turn.rays, turn.sequence) = (suns.isEmpty ? 0 : UInt32(rays.count), UInt32(rays.count), record.sequence &+ UInt32(truncatingIfNeeded: rays.lowerBound))
            }
            let textures = [rays.upperBound == count ? values : nil, sum, places[.positions], normals, identities, places[.depths], before]
            let rows: Pass.Argument = suns.isEmpty ? .value(viewport_sun()) : .array(suns.span.extracting(rays))
            return Pass(
                "viewport_exposed", bindings: Pass.bindings(textures, buffers: [.value(turn), acceleration, rows]), library: EffectLibrary.planLibrary,
                grid: .threads(MTLSize(width: sum.width, height: sum.height, depth: 1)))
        }
        return count <= limit
            ? pass(0..<count, from: earlier, into: total)
            : .transient(.plane(.rg32Float, over: values.extent), label: "Viewport.Exposure") { spare in
                let turns = (0..<count).chunks(ofCount: limit)
                turns.enumerated().map { number, rays in
                    let (before, sum) = (turns.count - number).isMultiple(of: 2) ? (total, spare) : (spare, total)
                    return pass(rays, from: number == 0 ? earlier : before, into: sum)
                }
            }
    }
}
