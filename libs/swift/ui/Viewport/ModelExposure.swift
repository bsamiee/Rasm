internal import Algorithms
internal import Effects
internal import IdentifiedCollections
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import Synchronization
internal import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

final class SharedRays: Sendable {
    final class Mesh: Sendable {
        let structure: any MTLAccelerationStructure
        let heap: any MTLHeap
        private let storage: any MTLBuffer
        private let built = Atomic<Bool>(false)

        init(_ structure: any MTLAccelerationStructure, in heap: any MTLHeap, of storage: any MTLBuffer) { (self.structure, self.heap, self.storage) = (structure, heap, storage) }

        var isBuilt: Bool { built.load(ordering: .acquiring) }

        func finish() { built.store(true, ordering: .releasing) }
    }

    private struct Entry: Sendable { weak let mesh: Mesh? }

    private let held = Mutex<[ObjectIdentifier: Entry]>([:])

    func meshes(for wanted: [ObjectIdentifier: SurfaceMesh], graph: inout PassGraph) throws(RenderingError) -> [ObjectIdentifier: Mesh] {
        let standing = held.withLock { held in held.compactMapValues(\.mesh) }
        let known = standing.filter { _, mesh in mesh.isBuilt || graph.isPrepared(mesh) }
        let fresh = wanted.filter { storage, _ in known[storage] == nil }.map { storage, mesh in (storage: storage, mesh: mesh) }
        let built = try fresh.isEmpty ? nil : graph.build(fresh.map(\.mesh.rayDescriptor), label: "Viewport.MeshRays")
        let added = built.map { built in zip(fresh, built.structures).map { row, structure in (row.storage, Mesh(structure, in: built.heap, of: row.mesh.storage.buffer)) } } ?? []
        added.forEach { _, mesh in graph.onSubmission(of: mesh) { mesh.finish() } }
        let meshes = known.merging(added) { _, added in added }
        held.withLock { held in held = meshes.mapValues { mesh in Entry(mesh: mesh) } }
        return meshes.filter { storage, _ in wanted[storage] != nil }
    }
}

final class ModelRays: Sendable {
    private struct Placed: Equatable, Sendable {
        let numbering: ModelNumbering
        let objects: IdentifiedArrayOf<ModelObject>
        let layers: [SurfaceLayers.Subject]
        let origin: SIMD3<Double>
    }

    private struct Held: Sendable {
        var meshes: [ObjectIdentifier: SharedRays.Mesh] = [:]
        var placed: Placed?
        var rays: SurfaceRays?
    }

    private let shared: SharedRays
    private let held = Mutex(Held())

    init(_ shared: SharedRays) { self.shared = shared }

    func rays(of bodies: ModelBodies, among layers: [SurfaceLayers.Subject], on device: any MTLDevice, graph: inout PassGraph) throws(RenderingError) -> SurfaceRays? {
        let placed = Placed(numbering: bodies.numbering, objects: bodies.scene.objects, layers: layers, origin: bodies.origin)
        let known = held.withLock(\.self)
        return try known.placed == placed ? known.rays : built(for: bodies, as: placed, on: device, graph: &graph)
    }

    private func built(for bodies: ModelBodies, as placed: Placed, on device: any MTLDevice, graph: inout PassGraph) throws(RenderingError) -> SurfaceRays? {
        let shown = zip(bodies.scene.objects, bodies.numbering.members).filter { object, member in
            !object.isHidden && !member.rows.isEmpty && placed.layers.allSatisfy { layer in layer.keepsSurfaces || layer.castsShade || !layer.holds(object.id) }
        }
        let meshes = try shared.meshes(for: shown.map { object, _ in object.mesh }.keyed { mesh in ObjectIdentifier(mesh.storage.buffer) }, graph: &graph)
        let rows = shown.compactMap { object, member in
            meshes[ObjectIdentifier(object.mesh.storage.buffer)].map { mesh in bodies.rows[member.rows.lowerBound].instance(of: mesh.structure, named: member.firstPart) }
        }
        let heaps = meshes.values.map { mesh in mesh.heap as any MTLAllocation }.keyed(by: ObjectIdentifier.init)
        let rays = try rows.isEmpty ? nil : instanced(rows, in: Array(heaps.values), on: device, graph: &graph)
        graph.onSubmission(of: self) { [self] in held.withLock { held in held = Held(meshes: meshes, placed: placed, rays: rays) } }
        return rays
    }

    private func instanced(
        _ rows: [MTLIndirectAccelerationStructureInstanceDescriptor], in heaps: [any MTLAllocation], on device: any MTLDevice, graph: inout PassGraph
    ) throws(RenderingError) -> SurfaceRays {
        let buffer = try device.buffer(copying: rows.span, label: "Viewport.Instances")
        let descriptor = MTL4InstanceAccelerationStructureDescriptor()
        descriptor.instanceDescriptorBuffer = MTL4BufferRange(bufferAddress: buffer.gpuAddress, length: UInt64(buffer.length))
        descriptor.instanceDescriptorType = .indirect
        (descriptor.instanceCount, descriptor.instanceDescriptorStride) = (rows.count, MemoryLayout<MTLIndirectAccelerationStructureInstanceDescriptor>.stride)
        return SurfaceRays(try graph.build(descriptor, reading: heaps + [buffer], label: "Viewport.ModelRays"), dependencies: heaps)
    }
}

final class ModelExposure: Sendable {
    struct Subject: Equatable, Sendable {
        let surfaces: RetainedModel.Surfaces
        let exposure: SurfaceExposure
        let isFaceted: Bool
    }

    let values: any MTLTexture
    private let totals: [any MTLTexture]
    private let spent = Mutex<(subject: Subject, rounds: Int)?>(nil)

    init(width: Int, height: Int, from allocator: ComputeEffectSession.Allocator) throws(RenderingError) {
        let planes = try (0..<3).map { _ throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: .rg32Float, label: "Viewport.Exposure") }
        (values, totals) = (planes[0], Array(planes.dropFirst()))
    }

    func encode(_ subject: Subject, of surface: SurfacePicture, through rays: SurfaceRays, pace: Int, graph: inout PassGraph) throws(RenderingError) -> Bool {
        let exposure = subject.exposure
        let first = spent.withLock { held in held.flatMap { held in held.subject == subject ? held.rounds : nil } ?? 0 }
        let last = min(first + max(1, pace), exposure.rounds)
        let passes = try (first..<last).map { round throws(RenderingError) in
            try surface.exposed(by: exposure, round: round, through: rays, adding: round == 0 ? nil : totals[(round + 1) % 2], total: totals[round % 2], into: values)
        }
        try graph.encode(passes, label: "Viewport.Exposure")
        graph.onSubmission(of: values) { [self] in spent.withLock { held in held = (subject, last) } }
        return last < exposure.rounds
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceMesh {
    fileprivate var rayDescriptor: MTL4AccelerationStructureDescriptor {
        let (places, stride) = (addresses(), MemoryLayout<packed_float3>.stride)
        let triangles = MTL4AccelerationStructureTriangleGeometryDescriptor()
        (triangles.vertexFormat, triangles.vertexStride, triangles.indexType, triangles.triangleCount) = (.float3, stride, .uint32, triangleCount)
        triangles.vertexBuffer = MTL4BufferRange(bufferAddress: places.positions, length: UInt64(vertexCount * stride))
        triangles.indexBuffer = MTL4BufferRange(bufferAddress: places.triangles, length: UInt64(3 * triangleCount * MemoryLayout<UInt32>.stride))
        let descriptor = MTL4PrimitiveAccelerationStructureDescriptor()
        (descriptor.geometryDescriptors, descriptor.usage) = ([triangles], .preferFastIntersection)
        return descriptor
    }
}

extension viewport_body {
    fileprivate func instance(of structure: any MTLAccelerationStructure, named name: UInt32) -> MTLIndirectAccelerationStructureInstanceDescriptor {
        func column(_ axis: packed_float3) -> MTLPackedFloat3 { MTLPackedFloat3Make(axis.x, axis.y, axis.z) }
        return MTLIndirectAccelerationStructureInstanceDescriptor(
            transformationMatrix: MTLPackedFloat4x3(columns: (column(x), column(y), column(z), column(origin))), options: .opaque, mask: UInt32(UInt8.max), intersectionFunctionTableOffset: 0,
            userID: name, accelerationStructureID: structure.gpuResourceID)
    }
}
