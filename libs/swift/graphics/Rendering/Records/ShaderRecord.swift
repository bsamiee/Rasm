public import Containers
@unsafe @preconcurrency public import Metal
public import ParametersLayout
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
        attaching handles: [(WritableKeyPath<Record, shading_texture_table>, (any MTLTexture)?)]? = nil, buffers: [Argument?] = [], grid: Grid? = nil, storage: RecordStorage<Record>? = nil
    ) throws(RenderingError) {
        var held = record
        try RenderingError.require(none: (storage?.layout ?? RecordLayout(of: Record.self)).hold(&held))
        let attached = handles.map { handles in handles.compactMap(\.1) }
        try RenderingError.require(attached?.allSatisfy { texture in texture.textureType == .type2D } ?? true, .textureType(.type2D))
        try RenderingError.requireDisjoint(attached ?? [], from: target)
        let accesses = attached.map { reads in reads.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) } }
        let arguments: [Argument?] = [.value(Self.attach(held, handles ?? []), storage: storage, accesses: accesses)] + buffers
        self.init(function, bindings: Self.bindings([target] + inputs, buffers: arguments), library: Record.library, grid: grid)
    }

    package static func attach<Record>(_ record: Record, _ textures: [(WritableKeyPath<Record, shading_texture_table>, (any MTLTexture)?)]) -> Record {
        textures.reduce(into: record) { attached, entry in attached[keyPath: entry.0] = .init(handle: entry.1?.gpuResourceID.handle ?? 0) }
    }
}

extension MTLResourceID { package var handle: UInt64 { withUnsafeBytes(of: self) { bytes in unsafe bytes.loadUnaligned(as: UInt64.self) } } }

extension shading_random_seed {
    package init(seed: some FixedWidthInteger, draw: UInt32 = 0, stream: String) { self.init(seed: Int32(truncatingIfNeeded: seed), draw: draw, stream: unsafe shading_seed_stream(stream)) }

    package var hashed: UInt32 { shading_seed_hashed(self) }

    package func use(_ number: UInt32, draw: UInt32 = 0) -> Self { Self(seed: seed, draw: draw, stream: shading_seed_use(stream, number)) }
}

extension packed_float3x2 { public static let identity = Self(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero)) }

extension packed_float3 { package init(_ value: SIMD3<Float>) { self.init(x: value.x, y: value.y, z: value.z) } }

extension SIMD3<Float> { package init(_ packed: packed_float3) { self.init(packed.x, packed.y, packed.z) } }
