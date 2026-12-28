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
        try ImageGPU.requireDisjoint(attached ?? [], from: target)
        let accesses = attached.map { reads in reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } }
        let textures: [(any MTLTexture)?] = [target] + inputs
        let arguments: [Argument?] = [.value(ImageGPU.attach(record, handles ?? []), accesses: accesses)] + buffers
        self.init(function, bindings: Self.bindings(textures, buffers: arguments), library: Record.library, grid: grid)
    }
}
