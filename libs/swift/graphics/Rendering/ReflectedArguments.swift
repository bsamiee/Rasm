internal import Algorithms
@unsafe @preconcurrency internal import Metal
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct ReflectedArguments: Sendable {
    struct Binding: Sendable {
        var value: Pass.Argument
        let index: Int
        let alignment: Int
        let usages: [PassResourceUsage]
    }

    let buffers: Int
    let textures: Int
    let samplers: Int
    private(set) var bindings: [Binding]

    init(
        _ reflection: [any MTLBinding], arguments: [Pass.Binding: Pass.Argument], stages: MTLStages, device: any MTLDevice, shared: [Pass.Binding: Pass.Argument] = [:], allowsSpare: Bool = false
    ) throws(RenderingError) {
        try arguments.validate(in: reflection, allowsSpare: allowsSpare)
        let active = reflection.filter { binding in
            switch binding.type {
            case .imageblockData, .imageblock, .objectPayload: false
            case .tensor where stages == .machineLearning: true
            default: binding.isUsed
            }
        }
        func slots(_ end: (any MTLBinding) -> Int?) -> Int { active.reduce(0) { most, binding in max(most, end(binding) ?? 0) } }
        buffers = slots { binding in
            switch binding.type {
            case .buffer, .tensor, .primitiveAccelerationStructure, .instanceAccelerationStructure, .visibleFunctionTable, .intersectionFunctionTable: binding.index + 1
            default: nil
            }
        }
        textures = slots { binding in binding.type == .texture ? binding.index + Self.textureCount(binding as? any MTLTextureBinding) : nil }
        samplers = slots { binding in binding.type == .sampler ? binding.index + 1 : nil }
        bindings = try active.map { binding throws(RenderingError) in
            switch arguments[binding] ?? shared[binding] ?? Self.implied(by: binding) {
            case let argument?: try Self.bind(argument, to: binding, stages: stages, device: device)
            case nil: throw .unmet(.binding(name: binding.name, index: binding.index))
            }
        }
    }

    var usages: [PassResourceUsage] { bindings.flatMap(\.usages) }

    var gridOrigin: (index: Int, value: SIMD3<UInt32>)? {
        bindings.enumerated().firstNonNil { index, binding in
            switch binding.value {
            case .bytes(let bytes, _, _, _) where binding.index == Int(shading_grid_origin_slot) && bytes.count >= MemoryLayout<(UInt32, UInt32, UInt32)>.size:
                let (x, y, z) = bytes.withUnsafeBytes { unsafe $0.loadUnaligned(as: (UInt32, UInt32, UInt32).self) }
                return (index, SIMD3(x, y, z))
            default: return nil
            }
        }
    }

    func moved(to origin: SIMD3<UInt32>, at index: Int) -> Self {
        var moved = self
        moved.bindings[index].value = .value(origin)
        return moved
    }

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
                case .threadgroupMemory: ()
                }
                binding.value.references.samplers.forEach { graph.residency.retain(object: $0) }
            }
            return try graph.argumentTable(buffers: bufferValues, textures: textureValues, samplers: samplerValues)
        }
    }

    private static func implied(by binding: any MTLBinding) -> Pass.Argument? { binding.type == .buffer && binding.index == Int(shading_grid_origin_slot) ? .value(SIMD3<UInt32>.zero) : nil }

    private static func bind(_ argument: Pass.Argument, to binding: any MTLBinding, stages: MTLStages, device: any MTLDevice) throws(RenderingError) -> Binding {
        func refusal() -> RenderingError.Requirement { .binding(name: binding.name, index: binding.index) }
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
        try RenderingError.require(valid, refusal())
        let references = argument.references
        let indirect = try bufferBinding.map { buffer throws(RenderingError) in try Self.references(argument, in: buffer) } ?? []
        switch (argument, references.accesses?.isEmpty) {
        case (_, nil) where indirect.contains(.allocation) || binding.type == .instanceAccelerationStructure || (indirect.contains(.unreflected) && references.samplers.isEmpty),
            (.bytes, true?) where indirect.contains(.allocation), _ where indirect.contains(.sampler) && references.samplers.isEmpty:
            throw .unmet(refusal())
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
            case (.threadgroupMemory(let length), .dispatch): .threadgroupMemory(RecordArena.aligned(length, alignment: MemoryLayout<SIMD4<UInt32>>.alignment))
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
            let dimensionsMatch = binding.dimensions?.extents.elementsEqual(tensor.dimensions.extents) { required, actual in required == -1 || required == actual } ?? true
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
    subscript(_ binding: any MTLBinding) -> Value? {
        let argument = Pass.Binding(binding).flatMap { self[$0] } ?? self[.named(binding.name)]
        let count = (binding as? any MTLTextureBinding)?.arrayLength ?? 0
        switch (argument, count) {
        case (.textures(let values)?, _) where values.count != 1: return argument
        case (.textures?, 2...), (nil, 2...):
            let slots = (0..<count).lazy.map { offset in offset == 0 ? argument : self[.texture(binding.index + offset)] }
            return slots.contains { $0 != nil }
                ? .textures(
                    slots.map { slot in
                        switch slot {
                        case .textures(let held)?: held.first.flatMap(\.self)
                        default: nil
                        }
                    }) : nil
        default: return argument
        }
    }

    func validate(in reflection: [any MTLBinding], allowsSpare: Bool = false) throws(RenderingError) {
        let slots = isEmpty || allowsSpare ? [] : Set(reflection.compactMap(Pass.Binding.init))
        let invalid = (allowsSpare ? [:] : self).keys.first { key in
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
