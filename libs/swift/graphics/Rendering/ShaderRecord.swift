public import Containers
@unsafe @preconcurrency public import Metal
package import ParametersLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ShaderRecord: Editable, Sendable {
    static var function: String { get }
    static var library: Pass.Library { get }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass {
    public init<Record: ShaderRecord & BitwiseCopyable>(
        _ record: Record, function: String = Record.function, into target: any MTLTexture, reading inputs: [(any MTLTexture)?] = [],
        attaching handles: [(WritableKeyPath<Record, shading_texture_table>, (any MTLTexture)?)]? = nil, buffers: [Argument?] = [], grid: Grid? = nil
    ) throws(RenderingError) {
        var held = record
        try RenderingError.require(none: RecordLayout(of: Record.self).hold(&held))
        let attached = handles.map { $0.compactMap(\.1) }
        try RenderingError.require(attached?.allSatisfy { $0.textureType == .type2D } ?? true, .textureType(.type2D))
        try RenderingError.requireDisjoint(attached ?? [], from: target)
        let accesses = attached.map { reads in reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } }
        let textures: [(any MTLTexture)?] = [target] + inputs
        let arguments: [Argument?] = [.value(Self.attach(held, handles ?? []), accesses: accesses)] + buffers
        self.init(function, bindings: Self.bindings(textures, buffers: arguments), library: Record.library, grid: grid)
    }

    package static func attach<Record>(_ record: Record, _ textures: [(WritableKeyPath<Record, shading_texture_table>, (any MTLTexture)?)]) -> Record {
        var attached = record
        textures.forEach { field, texture in attached[keyPath: field] = .init(handle: texture?.gpuResourceID._impl ?? 0) }
        return attached
    }
}

extension shading_random_seed {
    package init(seed: some FixedWidthInteger, draw: UInt32 = 0, stream: String) { self.init(seed: Int32(truncatingIfNeeded: seed), draw: draw, stream: unsafe shading_seed_stream(stream)) }

    package func use(_ number: UInt32, draw: UInt32 = 0) -> Self { Self(seed: seed, draw: draw, stream: shading_seed_use(stream, number)) }

    package var hashed: UInt32 { shading_seed_hashed(self) }
}

extension packed_float3 { package init(_ value: SIMD3<Float>) { self.init(x: value.x, y: value.y, z: value.z) } }

extension SIMD3<Float> { package init(_ packed: packed_float3) { self.init(packed.x, packed.y, packed.z) } }
