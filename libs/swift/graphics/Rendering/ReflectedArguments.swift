@unsafe @preconcurrency internal import Metal
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct ReflectedArguments: Sendable {
    struct Binding: Sendable {
        let value: Pass.Argument
        let index: Int
        let alignment: Int
        let usages: [PassResourceUsage]
    }

    let buffers: Int
    let textures: Int
    let samplers: Int
    let bindings: [Binding]

    init(_ reflection: [any MTLBinding], arguments: [Pass.Binding: Pass.Argument], stages: MTLStages, device: any MTLDevice, shared: [Pass.Binding: Pass.Argument] = [:]) throws(RenderingError) {
        try arguments.validate(in: reflection)
        let active = reflection.filter { binding in
            switch binding.type {
            case .imageblockData, .imageblock, .objectPayload: false
            case .tensor where stages == .machineLearning: true
            default: binding.isUsed
            }
        }
        buffers =
            (active.lazy.filter { binding in
                switch binding.type {
                case .buffer, .tensor, .primitiveAccelerationStructure, .instanceAccelerationStructure, .visibleFunctionTable, .intersectionFunctionTable: true
                default: false
                }
            }.map(\.index).max() ?? -1) + 1
        textures = active.lazy.filter { $0.type == .texture }.map { $0.index + Self.textureCount($0 as? any MTLTextureBinding) }.max() ?? 0
        samplers = (active.lazy.filter { binding in binding.type == .sampler }.map(\.index).max() ?? -1) + 1
        bindings = try active.map { binding throws(RenderingError) in
            switch arguments[binding] ?? shared[binding] ?? Self.implied(by: binding) {
            case let argument?: try Self.bind(argument, to: binding, stages: stages, device: device)
            case nil: throw .unmet(.binding(name: binding.name, index: binding.index))
            }
        }
    }

    var usages: [PassResourceUsage] { bindings.flatMap(\.usages) }

    var threadgroupMemory: [(index: Int, length: Int)] {
        bindings.compactMap { binding in
            switch binding.value {
            case .threadgroupMemory(let length): (binding.index, length)
            default: nil
            }
        }
    }

    func makeTable(in graph: inout PassGraph) throws(RenderingError) -> (any MTL4ArgumentTable)? {
        switch (buffers, textures, samplers) {
        case (0, 0, 0): return nil
        default:
            var bufferValues = [BufferBinding](repeating: .address(0), count: buffers)
            var textureValues = [(any MTLTexture)?](repeating: nil, count: textures)
            var samplerValues = [(any MTLSamplerState)?](repeating: nil, count: samplers)
            _ = try bindings.map { binding throws(RenderingError) in
                let index = binding.index
                switch binding.value {
                case .buffer(let buffer, let offset, _, _, _): bufferValues[index] = .buffer(buffer, offset: offset)
                case .tensor(let tensor): bufferValues[index] = .resource(tensor.gpuResourceID)
                case .accelerationStructure(let structure, _): bufferValues[index] = .resource(structure.gpuResourceID)
                case .visibleFunctionTable(let table): bufferValues[index] = .resource(table.gpuResourceID)
                case .intersectionFunctionTable(let table, _, _): bufferValues[index] = .resource(table.gpuResourceID)
                case .bytes(let bytes, _, _, _): bufferValues[index] = try graph.scratch.allocate(bytes.span, alignment: binding.alignment).binding
                case .textures(let textures): textureValues.replaceSubrange(index..<(index + textures.count), with: textures)
                case .sampler(let sampler): samplerValues[index] = sampler
                case .threadgroupMemory, .transient: ()
                }
                binding.value.references.samplers.forEach { graph.residency.retain(sampler: $0) }
            }
            return try graph.argumentTable(buffers: bufferValues, textures: textureValues, samplers: samplerValues)
        }
    }

    private static func implied(by binding: any MTLBinding) -> Pass.Argument? { binding.type == .buffer && binding.index == Int(grid_origin_slot) ? .value(SIMD3<UInt32>.zero) : nil }

    private static func bind(_ argument: Pass.Argument, to binding: any MTLBinding, stages: MTLStages, device: any MTLDevice) throws(RenderingError) -> Binding {
        let bufferBinding = binding as? any MTLBufferBinding
        let alignment = max(bufferBinding?.bufferAlignment ?? 1, 1)
        let requiredBytes = bufferBinding?.bufferDataSize ?? 0
        let access: ResourceAccess =
            switch binding.access {
            case .readOnly: .read(stages: stages)
            case .writeOnly: .write(stages: stages)
            case .readWrite: .readWrite(stages: stages)
            @unknown default: .readWrite(stages: stages)
            }
        let valid: Bool =
            switch (binding.type, argument) {
            case (.texture, .textures(let textures)):
                switch binding as? any MTLTextureBinding {
                case let reflection? where textures.count == Self.textureCount(reflection):
                    textures.allSatisfy { texture in texture.map { $0.textureType == reflection.textureType && $0.device === device && Self.canBind($0, for: access.textureUsage) } ?? true }
                default: false
                }
            case (.buffer, .buffer(let buffer, let offset, _, _, _)):
                buffer.device === device && requiredBytes <= buffer.length && 0..<buffer.length ~= offset && offset <= buffer.length - requiredBytes
                    && (buffer.gpuAddress + UInt64(offset)).isMultiple(of: UInt64(alignment))
            case (.buffer, .bytes): binding.access == .readOnly && requiredBytes > 0
            case (.sampler, .sampler(let sampler)): sampler.device === device
            case (.tensor, .tensor(let tensor)): tensor.device === device && Self.matches(tensor, binding: binding as? any MTLTensorBinding, stages: stages)
            case (.primitiveAccelerationStructure, .accelerationStructure(let structure, _)), (.instanceAccelerationStructure, .accelerationStructure(let structure, _)): structure.device === device
            case (.visibleFunctionTable, .visibleFunctionTable(let table)): table.device === device
            case (.intersectionFunctionTable, .intersectionFunctionTable(let table, _, _)): table.device === device
            case (.threadgroupMemory, .threadgroupMemory(let length)):
                (stages == .dispatch || stages == .object) && length >= max((binding as? any MTLThreadgroupBinding)?.threadgroupMemoryDataSize ?? 0, 1) && length <= device.maxThreadgroupMemoryLength
            default: false
            }
        try RenderingError.require(valid, .binding(name: binding.name, index: binding.index))
        let references = argument.references
        let indirect = try bufferBinding.map { buffer throws(RenderingError) in try Self.references(argument, in: buffer) } ?? []
        let states: Bool =
            switch argument {
            case .bytes: references.accesses?.isEmpty == false
            default: references.accesses != nil
            }
        switch indirect {
        case _ where indirect.contains(.allocation) && !states: throw .unmet(.binding(name: binding.name, index: binding.index))
        case _ where indirect.contains(.sampler) && references.samplers.isEmpty: throw .unmet(.binding(name: binding.name, index: binding.index))
        case _ where indirect.contains(.unreflected) && references.accesses == nil && references.samplers.isEmpty: throw .unmet(.binding(name: binding.name, index: binding.index))
        case _ where binding.type == .instanceAccelerationStructure && references.accesses == nil: throw .unmet(.binding(name: binding.name, index: binding.index))
        case _ where references.samplers.contains(where: { $0.device !== device }): throw .unmet(.sameDevice)
        default: ()
        }
        let referenced = try (references.accesses ?? []).map { entry throws(RenderingError) in
            try RenderingError.require(entry.resource.owningDevice === device, .sameDevice)
            let usage = entry.staged(in: stages)
            switch usage.resource as? any MTLTexture {
            case let texture? where !Self.canBind(texture, for: usage.access.textureUsage): throw .unmet(.textureUsage(usage.access.textureUsage))
            default: return usage
            }
        }
        let value: Pass.Argument =
            switch (argument, stages) {
            case (.threadgroupMemory(let length), .dispatch): .threadgroupMemory(((length - 1) / 16 + 1) * 16)
            default: argument
            }
        return Binding(value: value, index: binding.index, alignment: alignment, usages: argument.usages(for: access) + referenced)
    }

    private static func textureCount(_ binding: (any MTLTextureBinding)?) -> Int { max(binding?.arrayLength ?? 0, 1) }

    private static func canBind(_ texture: any MTLTexture, for usage: MTLTextureUsage) -> Bool {
        !texture.isFramebufferOnly && texture.storageMode != .memoryless && (texture.usage == .unknown || texture.usage.isSuperset(of: usage))
    }

    private static func matches(_ tensor: any MTLTensor, binding: (any MTLTensorBinding)?, stages: MTLStages) -> Bool {
        switch binding {
        case let binding? where binding.tensorDataType == tensor.dataType:
            let usage: MTLTensorUsage =
                switch stages {
                case .machineLearning: .machineLearning
                case .dispatch: .compute
                default: .render
                }
            let dimensionsMatch =
                binding.dimensions.map { expected in
                    let given = tensor.dimensions
                    return expected.rank == given.rank && zip(expected.extents, given.extents).allSatisfy { required, actual in required == -1 || required == actual }
                } ?? true
            let planes = tensor.auxiliaryPlanes
            let planesMatch =
                planes.count == binding.auxiliaryPlanes.count
                && binding.auxiliaryPlanes.allSatisfy { expected in
                    planes.contains { given in given.planeType == expected.planeType && given.dataType == expected.dataType && given.blockFactors.extents == expected.blockFactors.extents }
                }
            return tensor.usage.contains(usage) && dimensionsMatch && planesMatch
        default: return false
        }
    }

    private static func references(_ argument: Pass.Argument, in binding: any MTLBufferBinding) throws(RenderingError) -> [RecordLayout.Scalar] {
        let (bytes, host): ([UInt8]?, RecordLayout?) =
            switch argument {
            case .bytes(let bytes, let layout, _, _): (bytes, layout)
            case .buffer(_, _, let layout, _, _): (nil, layout)
            default: (nil, nil)
            }
        let shader = try ReflectedRecords.shared.layout(of: binding, holding: host, bytes: bytes?.count)
        let length = bytes?.count ?? binding.bufferDataSize
        let isWhole = host.map { host in shader.stride == 0 || length == host.stride || length.isMultiple(of: shader.stride) } ?? true
        try RenderingError.require(length >= binding.bufferDataSize && isWhole, .recordSize(binding: binding.name, host: length, shader: binding.bufferDataSize))
        return shader.references(in: bytes)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Key == Pass.Binding, Value == Pass.Argument {
    subscript(_ binding: any MTLBinding) -> Value? { Pass.Binding(binding).flatMap { self[$0] } ?? self[.named(binding.name)] }

    func validate(in reflection: [any MTLBinding]) throws(RenderingError) {
        let slots = isEmpty ? [] : Set(reflection.compactMap(Pass.Binding.init))
        let invalid = keys.first { key in
            switch key {
            case .named(let name):
                let matches = reflection.filter { $0.name == name }
                return matches.isEmpty || matches.compactMap(Pass.Binding.init).contains { self[$0] != nil }
            default: return !slots.contains(key)
            }
        }
        switch invalid {
        case let key?: throw .unmet(.argument(key))
        case nil: ()
        }
    }
}

extension ResourceAccess {
    fileprivate var textureUsage: MTLTextureUsage {
        switch self {
        case .read: .shaderRead
        case .write: .shaderWrite
        case .readWrite: [.shaderRead, .shaderWrite]
        }
    }
}
