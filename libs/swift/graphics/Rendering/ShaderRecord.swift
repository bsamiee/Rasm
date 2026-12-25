@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ShaderRecord: Sendable {
    static var function: String { get }
    static var library: Pass.Library { get }

    func validate(into target: any MTLTexture) throws(RenderingError)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ShaderRecord {
    public func validate(into target: any MTLTexture) throws(RenderingError) {}

    public func with(_ edit: (inout Self) -> Void) -> Self {
        var record = self
        edit(&record)
        return record
    }
}

extension Pass {
    public init<Record: ShaderRecord & BitwiseCopyable>(
        _ record: Record, function: String = Record.function, into target: any MTLTexture, reading inputs: [(any MTLTexture)?] = [],
        attaching handles: [(WritableKeyPath<Record, TextureTableHandle>, (any MTLTexture)?)] = [], buffers: [Argument?] = [], grid: Grid? = nil
    ) throws(RenderingError) {
        try record.validate(into: target)
        let attached = handles.compactMap(\.1)
        try ImageGPU.requireDisjoint(attached, from: target)
        let accesses: [PassResourceUsage]? = handles.isEmpty ? nil : attached.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        let textures: [(any MTLTexture)?] = [target] + inputs
        let arguments: [Argument?] = [.value(ImageGPU.attach(record, handles), accesses: accesses)] + buffers
        self.init(function, bindings: Self.bindings(textures, buffers: arguments), library: Record.library, grid: grid)
    }
}
