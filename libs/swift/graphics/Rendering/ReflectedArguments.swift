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

    private struct IndirectReferences: OptionSet, Sendable {
        let rawValue: UInt8
        static let allocations = Self(rawValue: 1 << 0)
        static let samplers = Self(rawValue: 1 << 1)
        static let unreflected = Self(rawValue: 1 << 2)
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
            case nil: throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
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
                case .buffer(let buffer, let offset, _, _): bufferValues[index] = .buffer(buffer, offset: offset)
                case .tensor(let tensor): bufferValues[index] = .resource(tensor.gpuResourceID)
                case .accelerationStructure(let structure, _): bufferValues[index] = .resource(structure.gpuResourceID)
                case .visibleFunctionTable(let table): bufferValues[index] = .resource(table.gpuResourceID)
                case .intersectionFunctionTable(let table, _, _): bufferValues[index] = .resource(table.gpuResourceID)
                case .bytes(let bytes, _, _): bufferValues[index] = try graph.scratch.allocate(bytes.span, alignment: binding.alignment).binding
                case .textures(let textures): textureValues.replaceSubrange(index..<(index + textures.count), with: textures)
                case .sampler(let sampler): samplerValues[index] = sampler
                case .threadgroupMemory: ()
                }
                binding.value.references.samplers.forEach { graph.residency.retain(sampler: $0) }
            }
            return try graph.argumentTable(buffers: bufferValues, textures: textureValues, samplers: samplerValues)
        }
    }

    private static func implied(by binding: any MTLBinding) -> Pass.Argument? {
        binding.type == .buffer && binding.index == Int(grid_origin_slot) ? .value(SIMD3<UInt32>.zero) : nil
    }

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
            case (.buffer, .buffer(let buffer, let offset, _, _)):
                buffer.device === device && requiredBytes <= buffer.length && 0..<buffer.length ~= offset && offset <= buffer.length - requiredBytes
                    && (buffer.gpuAddress + UInt64(offset)).isMultiple(of: UInt64(alignment))
            case (.buffer, .bytes(let bytes, _, _)): binding.access == .readOnly && requiredBytes > 0 && bytes.count >= requiredBytes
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
        let inlineBytes: [UInt8]? =
            switch argument {
            case .bytes(let bytes, _, _): bytes
            default: nil
            }
        let layout = binding.type == .buffer ? Self.references(in: bufferBinding, bytes: inlineBytes) : []
        switch layout {
        case _ where layout.contains(.allocations) && references.accesses?.isEmpty != false: throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
        case _ where layout.contains(.samplers) && references.samplers.isEmpty: throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
        case _ where layout.contains(.unreflected) && references.accesses == nil && references.samplers.isEmpty: throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
        case _ where binding.type == .instanceAccelerationStructure && references.accesses == nil: throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
        case _ where references.samplers.contains(where: { $0.device !== device }): throw .init(.unmet(.sameDevice))
        default: ()
        }
        let referenced = try (references.accesses ?? []).map { entry throws(RenderingError) in
            try RenderingError.require(entry.resource.owningDevice === device, .sameDevice)
            let usage = entry.staged(in: stages)
            switch usage.resource as? any MTLTexture {
            case let texture? where !Self.canBind(texture, for: usage.access.textureUsage): throw .init(.unmet(.textureUsage(usage.access.textureUsage)))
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

    private static func references(in binding: (any MTLBufferBinding)?, bytes: [UInt8]?) -> IndirectReferences {
        switch binding {
        case let binding?:
            let pointer = binding.bufferPointerType
            let type = binding.bufferDataType == .none ? pointer?.elementType ?? .none : binding.bufferDataType
            let reflected = references(in: type, structure: { binding.bufferStructType ?? pointer?.elementStructType() }, array: { pointer?.elementArrayType() }, bytes: bytes, offset: 0)
            return pointer?.elementIsArgumentBuffer == true && reflected.isEmpty && type != .struct && type != .array ? .unreflected : reflected
        case nil: return .unreflected
        }
    }

    private static func references(in type: MTLDataType, structure: () -> MTLStructType?, array: () -> MTLArrayType?, bytes: [UInt8]?, offset: Int) -> IndirectReferences {
        switch type {
        case .struct:
            structure().map { layout in
                layout.members.reduce(IndirectReferences()) { references, member in
                    references.union(Self.references(in: member.dataType, structure: member.structType, array: member.arrayType, bytes: bytes, offset: offset + member.offset))
                }
            } ?? .unreflected
        case .array:
            array().map { layout in
                let count = bytes == nil ? min(layout.arrayLength, 1) : layout.arrayLength
                return (0..<count).reduce(IndirectReferences()) { references, index in
                    references.union(Self.references(in: layout.elementType, structure: layout.elementStructType, array: layout.element, bytes: bytes, offset: offset + index * layout.stride))
                }
            } ?? .unreflected
        case .sampler: isNullReference(bytes, offset: offset, width: MemoryLayout<MTLResourceID>.size) ? [] : .samplers
        case .pointer: isNullReference(bytes, offset: offset, width: MemoryLayout<MTLGPUAddress>.size) ? [] : .allocations
        case .texture, .visibleFunctionTable, .intersectionFunctionTable, .primitiveAccelerationStructure, .instanceAccelerationStructure, .tensor, .indirectCommandBuffer, .renderPipeline,
            .computePipeline:
            isNullReference(bytes, offset: offset, width: MemoryLayout<MTLResourceID>.size) ? [] : .allocations
        case .none: .unreflected
        default: []
        }
    }

    private static func isNullReference(_ bytes: [UInt8]?, offset: Int, width: Int) -> Bool {
        switch bytes {
        case let bytes? where offset >= 0 && offset <= bytes.count - width: bytes[offset..<(offset + width)].allSatisfy { $0 == 0 }
        default: false
        }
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
        case let key?: throw .init(.unmet(.argument(key)))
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
