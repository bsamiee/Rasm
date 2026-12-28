@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ShaderRecord: Sendable {
    static var function: String { get }
    static var library: Pass.Library { get }

    func validate(into target: any MTLTexture) throws(RenderingError)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { withUnsafeBytes(of: left) { lhs in withUnsafeBytes(of: right) { rhs in unsafe lhs.elementsEqual(rhs) } } }

extension ShaderRecord {
    public func validate(into _: any MTLTexture) throws(RenderingError) {}

    public func with(_ edit: (inout Self) -> Void) -> Self {
        var record = self
        edit(&record)
        return record
    }
}

extension Pass {
    public init<Record: ShaderRecord & BitwiseCopyable>(
        _ record: Record, function: String = Record.function, into target: any MTLTexture, reading inputs: [(any MTLTexture)?] = [],
        attaching handles: [(WritableKeyPath<Record, metal_table_texture>, (any MTLTexture)?)]? = nil, buffers: [Argument?] = [], grid: Grid? = nil
    ) throws(RenderingError) {
        try record.validate(into: target)
        let attached = handles.map { $0.compactMap(\.1) }
        try RenderingError.require(attached?.allSatisfy { $0.textureType == .type2D } ?? true, .textureType(.type2D))
        try RenderingError.requireDisjoint(attached ?? [], from: target)
        let accesses = attached.map { reads in reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } }
        let textures: [(any MTLTexture)?] = [target] + inputs
        let arguments: [Argument?] = [.value(Self.attach(record, handles ?? []), accesses: accesses)] + buffers
        self.init(function, bindings: Self.bindings(textures, buffers: arguments), library: Record.library, grid: grid)
    }

    package static func attach<Record>(_ record: Record, _ textures: [(WritableKeyPath<Record, metal_table_texture>, (any MTLTexture)?)]) -> Record {
        var attached = record
        textures.forEach { field, texture in attached[keyPath: field] = .init(handle: texture?.gpuResourceID._impl ?? 0) }
        return attached
    }
}

extension metal_seed_parameters {
    package init(seed: some FixedWidthInteger, draw: UInt32 = 0, stream: String) { self.init(seed: Int32(truncatingIfNeeded: seed), draw: draw, stream: unsafe metal_seed_stream(stream)) }

    package func use(_ number: UInt32, draw: UInt32 = 0) -> Self { Self(seed: seed, draw: draw, stream: metal_seed_use(stream, number)) }

    package var hashed: UInt32 { metal_seed_hashed(self) }
}

extension packed_float3 { package init(_ value: SIMD3<Float>) { self.init(x: value.x, y: value.y, z: value.z) } }
