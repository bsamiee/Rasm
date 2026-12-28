internal import Algorithms
internal import IdentifiedCollections
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

final class MeshResidency: Sendable {
    let set: any MTLResidencySet
    private let storages: [ObjectIdentifier: any MTLBuffer]

    private init(_ storages: [ObjectIdentifier: any MTLBuffer], on device: any MTLDevice) throws(RenderingError) {
        let descriptor = MTLResidencySetDescriptor()
        (descriptor.label, descriptor.initialCapacity) = ("Viewport.Meshes", storages.count)
        set = try RenderingError.bridging(as: { error in .creationFailed(.residencySet, error) }) { try device.makeResidencySet(descriptor: descriptor) }
        set.addAllocations(storages.values.map { storage in storage as any MTLAllocation })
        set.commit()
        self.storages = storages
    }

    static func holding(_ objects: [ModelObject], after held: MeshResidency?, on device: any MTLDevice) throws(RenderingError) -> MeshResidency {
        let storages = objects.flatMap(\.mesh.buffers).keyed(by: ObjectIdentifier.init)
        try RenderingError.require(storages.values.allSatisfy { storage in storage.device === device }, .sameDevice)
        return switch held {
        case let held? where held.storages.keys == storages.keys: held
        case nil, .some: try MeshResidency(storages, on: device)
        }
    }
}

final class ModelNumbering: Equatable, Sendable {
    enum Naming: Sendable {
        case materials
        case slots
    }

    struct Member: Sendable {
        let firstPart: UInt32
        let rows: Range<Int>
        let rank: UInt32
        let material: UInt32
        let slots: [UInt32]
        let materials: UInt64
        let cuts: [UInt32]
    }

    private static let mostMaterials = 0xFFF_FFFF

    let naming: Naming
    let members: [Member]
    let owners: [Int]
    let order: [UInt32]
    let materials: (any MTLBuffer)?
    let meshes: MeshResidency

    init(_ scene: ModelScene, naming: Naming, after held: MeshResidency?, on device: any MTLDevice) throws(RenderingError) {
        let objects = scene.objects.elements
        let firstParts = objects.map(\.mesh.partCount).reductions(1, +)
        let firstRows = objects.map(\.mesh.parts.count).reductions(0, +)
        try RenderingError.require(firstParts[objects.count] <= Int(UInt32.max), .capacity(firstParts[objects.count], limit: Int(UInt32.max)))
        try RenderingError.require(scene.materials.count < Self.mostMaterials, .capacity(scene.materials.count, limit: Self.mostMaterials))
        let ascending = objects.enumerated().map { index, object in (object.precedence, index) }.sorted(by: <)
        let ranks = ascending.enumerated().sorted { former, latter in former.element.1 < latter.element.1 }.map { place in UInt32(place.offset) }

        let unnamed = UInt32(scene.materials.count)
        func number(_ material: ModelMaterial.ID?) -> UInt32 { material.flatMap(scene.number) ?? unnamed }
        let slots = objects.map { object in (0..<object.mesh.slotCount).map { slot in naming == .slots ? UInt32(slot) : number(object.material(at: slot)) } }
        let lists = slots.map { numbers in numbers.adjacentPairs().allSatisfy { former, latter in latter == former &+ 1 } ? [] : numbers }
        let starts = lists.map(\.count).reductions(0, +)
        let listed = lists.flatMap(\.self)
        let materials: (any MTLBuffer)? = try listed.isEmpty ? nil : device.buffer(copying: listed.span, label: "Viewport.Materials")

        self.naming = naming
        self.materials = materials
        meshes = try MeshResidency.holding(objects, after: held, on: device)
        members = objects.enumerated().map { index, object in
            let address = materials.map { materials in materials.gpuAddress + UInt64(starts[index] * MemoryLayout<UInt32>.stride) } ?? 0
            return Member(
                firstPart: UInt32(firstParts[index]), rows: firstRows[index]..<firstRows[index + 1], rank: ranks[index], material: slots[index][0], slots: slots[index],
                materials: lists[index].isEmpty ? 0 : address, cuts: object.mesh.parts.map { part in naming == .slots ? UInt32(part.slot) : number(object.material(cutting: part)) })
        }
        owners = objects.enumerated().flatMap { index, object in repeatElement(index, count: object.mesh.parts.count) }
        let counts = objects.flatMap { object in object.mesh.parts.map { part in object.isHidden ? 0 : ModelBodies.room(for: part.triangles.count) } }
        order = counts.indices.filter { row in counts[row] > 0 }.sorted { former, latter in (counts[former], former) < (counts[latter], latter) }.map { row in UInt32(row) }
    }

    func reside(in graph: inout PassGraph) {
        graph.commandBuffer.useResidencySet(meshes.set)
        graph.retain(object: self)
    }

    static func == (lhs: ModelNumbering, rhs: ModelNumbering) -> Bool { lhs === rhs }
}
