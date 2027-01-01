internal import Algorithms
internal import Encoding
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

    struct Memory: Sendable {
        let index: Int
        let length: Int
        let alignment: Int
        let offset: Int?
    }

    private let layout: ArgumentTablePool.Layout
    let usages: [PassResourceUsage]
    let threadgroupMemory: [Memory]
    private(set) var bindings: [Binding]

    init(
        _ reflection: [any MTLBinding], arguments: [Pass.Binding: Pass.Argument], stages: MTLStages, device: any MTLDevice, shared: [Pass.Binding: Pass.Argument] = [:],
        records: ReflectedRecords = ReflectedRecords(), planned: Pass.Planned? = nil
    ) throws(RenderingError) {
        let known = try arguments.validate(in: reflection, allowsSpare: planned != nil, takesInputs: stages == .vertex)
        let active = reflection.lazy.filter { binding in
            switch binding.type {
            case .imageblockData, .imageblock, .objectPayload: false
            case .tensor where stages == .machineLearning: true
            default: binding.isUsed
            }
        }
        let reflected = try active.map { binding throws(RenderingError) in
            let argument = arguments[binding] ?? shared[binding] ?? (stages == .dispatch ? Self.implied(by: binding) : nil)
            return try Self.bind(try RenderingError.require(argument, or: .unmet(.binding(name: binding.name, index: binding.index))), to: binding, stages: stages, device: device, records: records)
        }
        let inputs = try (stages == .vertex ? shared.merging(arguments) { _, own in own } : [:]).map { slot, argument throws(RenderingError) -> Binding? in
            switch (slot, argument) {
            case (.buffer(let index), .buffer(let buffer, let offset, let length, _, _, _, let stride?)) where !known.contains(slot):
                try RenderingError.require((0..<ArgumentTablePool.limits.x).contains(index) && stride > 0 && (0..<buffer.length).contains(offset) && (length ?? 1) > 0, .argument(slot))
                try RenderingError.require(UInt64(offset) <= .max - buffer.gpuAddress, .region)
                return Binding(value: argument, index: index, alignment: 1, usages: try argument.usages(for: .read(stages: stages)) + Self.referenced(by: argument, stages: stages, device: device))
            default: return nil
            }
        }
        let attributes = inputs.compactMap(\.self)
        bindings = reflected + attributes
        threadgroupMemory = bindings.compactMap { binding in
            switch binding.value {
            case .threadgroupMemory(let length, let offset): Memory(index: binding.index, length: length, alignment: binding.alignment, offset: offset)
            default: nil
            }
        }
        let direct = bindings.flatMap(\.usages)
        let reaching = planned?.reaching ?? []
        let read: Set<ObjectIdentifier> = reaching.isEmpty ? [] : Set(direct.lazy.filter { usage in usage.access.writes.isEmpty }.map { usage in ObjectIdentifier(usage.resource) })
        usages = direct + reaching.filter { resource in !read.contains(ObjectIdentifier(resource)) }.map { resource in PassResourceUsage(resource: resource, access: .read(stages: stages)) }
        try RenderingError.require(usages.allSatisfy { usage in usage.resource.owningDevice === device }, .sameDevice)
        let (slots, count, strides) = bindings.reduce((SIMD3<Int>.zero, 0, UInt32.zero)) { table, binding in
            let (most, count, strides) = table
            return switch binding.value {
            case .textures(let textures): (pointwiseMax(most, SIMD3(0, binding.index + textures.count, 0)), count + textures.count, strides)
            case .sampler: (pointwiseMax(most, SIMD3(0, 0, binding.index + 1)), count + 1, strides)
            case .threadgroupMemory: table
            default: (pointwiseMax(most, SIMD3(binding.index + 1, 0, 0)), count + 1, binding.value.attributeStride == nil ? strides : strides | (1 << binding.index))
            }
        }
        let occupied = bindings.lazy.flatMap { binding -> [Pass.Binding] in
            switch binding.value {
            case .textures(let textures): textures.indices.map { offset in .texture(binding.index + offset) }
            case .sampler: [.sampler(binding.index)]
            case .threadgroupMemory: []
            default: [.buffer(binding.index)]
            }
        }
        try RenderingError.require(all(slots .<= ArgumentTablePool.limits), .parameters)
        let dense = count == slots.x + slots.y + slots.z
        let assigned = dense && attributes.isEmpty ? [] : Set(occupied)
        try RenderingError.require(assigned.isEmpty || assigned.count == count, .bindingReflection)
        layout = ArgumentTablePool.Layout(slots: slots, stages: stages.rawValue, strides: strides, bindings: dense ? [] : assigned)
    }

    // --- [GRID]

    var gridOrigin: (index: Int, value: SIMD3<UInt32>)? {
        bindings.enumerated().firstNonNil { index, binding in
            switch binding.value {
            case .bytes(let bytes, _, _, _) where binding.index == Int(shading_grid_origin_slot) && bytes.count >= MemoryLayout<[3 of UInt32]>.size:
                let values = bytes.span.bytes.load(fromByteOffset: 0, as: [3 of UInt32].self)
                return (index, SIMD3(values[0], values[1], values[2]))
            default: return nil
            }
        }
    }

    func moved(to origin: SIMD3<UInt32>, at index: Int) -> Self {
        var moved = self
        switch bindings[index].value {
        case .bytes(var bytes, let layout, let accesses, let samplers):
            var elements = bytes.mutableSpan
            var target = elements.mutableBytes
            target.storeBytes(of: [origin.x, origin.y, origin.z], toByteOffset: 0, as: [3 of UInt32].self)
            moved.bindings[index].value = .bytes(bytes, layout: layout, accesses: accesses, samplers: samplers)
        default: ()
        }
        return moved
    }

    // --- [MEMORY]

    func requireMemory(on device: any MTLDevice, beside held: Int = 0) throws(RenderingError) {
        let (total, limit) = (threadgroupMemory.reduce(held) { total, memory in total + memory.length }, device.maxThreadgroupMemoryLength)
        try RenderingError.require(total <= limit, .capacity(total, limit: limit))
    }

    // --- [TABLES]

    func table(in frame: inout FrameSlot, residency: inout RecordingResidency) throws(RenderingError) -> (any MTL4ArgumentTable)? {
        switch layout.slots {
        case .zero: return nil
        default:
            let table = try frame.argumentTables.acquire(layout)
            try bindings.forEach { binding throws(RenderingError) in
                let index = binding.index
                switch binding.value {
                case .buffer(let buffer, let offset, _, _, _, _, let stride): BufferBinding.buffer(buffer, offset: offset, attributeStride: stride).bind(to: table, at: index, retaining: &residency)
                case .tensor(let tensor): table.setResource(tensor.gpuResourceID, bufferIndex: index)
                case .accelerationStructure(let structure, _): table.setResource(structure.gpuResourceID, bufferIndex: index)
                case .visibleFunctionTable(let functions): table.setResource(functions.gpuResourceID, bufferIndex: index)
                case .intersectionFunctionTable(let functions, _, _): table.setResource(functions.gpuResourceID, bufferIndex: index)
                case .bytes(let bytes, _, _, _): table.setAddress(try frame.scratch.allocate(bytes.span, alignment: binding.alignment).gpuAddress, index: index)
                case .textures(let textures): textures.enumerated().forEach { offset, texture in table.setTexture(texture?.gpuResourceID ?? MTLResourceID(), index: index + offset) }
                case .sampler(let sampler):
                    residency.retain(object: sampler)
                    table.setSamplerState(sampler.gpuResourceID, index: index)
                case .threadgroupMemory: ()
                }
                binding.value.references.samplers.forEach { residency.retain(object: $0) }
            }
            return table
        }
    }

    // --- [BINDING]

    private static func implied(by binding: any MTLBinding) -> Pass.Argument? { binding.type == .buffer && binding.index == Int(shading_grid_origin_slot) ? .value(SIMD3<UInt32>.zero) : nil }

    private static func bind(_ argument: Pass.Argument, to binding: any MTLBinding, stages: MTLStages, device: any MTLDevice, records: ReflectedRecords) throws(RenderingError) -> Binding {
        func refusal() -> RenderingError.Requirement { .binding(name: binding.name, index: binding.index) }
        let (bufferBinding, memory) = (binding as? any MTLBufferBinding, binding as? any MTLThreadgroupBinding)
        let alignment = max(bufferBinding?.bufferAlignment ?? memory?.threadgroupMemoryAlignment ?? 1, 1)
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
                case let reflection? where textures.count == max(reflection.arrayLength, 1):
                    textures.allSatisfy { texture in texture.map { $0.textureType == reflection.textureType && $0.allows(access.textureUsage) } ?? true }
                default: false
                }
            case (.buffer, .buffer(let buffer, let offset, _, _, _, _, let stride)):
                0..<buffer.length ~= offset && UInt64(offset) <= .max - buffer.gpuAddress && (buffer.gpuAddress + UInt64(offset)).isMultiple(of: UInt64(alignment))
                    && (stride.map { $0 > 0 && stages == .vertex && binding.access == .readOnly } ?? true)
            case (.buffer, .bytes(let bytes, _, _, _)): binding.access == .readOnly && !bytes.isEmpty
            case (.sampler, .sampler(let sampler)): sampler.device === device
            case (.tensor, .tensor(let tensor)): Self.matches(tensor, binding: binding as? any MTLTensorBinding, stages: stages)
            case (.primitiveAccelerationStructure, .accelerationStructure), (.instanceAccelerationStructure, .accelerationStructure), (.visibleFunctionTable, .visibleFunctionTable),
                (.intersectionFunctionTable, .intersectionFunctionTable):
                true
            case (.threadgroupMemory, .threadgroupMemory(let length, let offset)):
                (stages == .dispatch || stages == .object || stages == .fragment || stages == .tile) && length >= max(memory?.threadgroupMemoryDataSize ?? 0, 1)
                    && length <= device.maxThreadgroupMemoryLength
                    && (offset.map { start in (stages == .fragment || stages == .tile) && start >= 0 && start.isMultiple(of: alignment) && start <= device.maxThreadgroupMemoryLength - length } ?? true)
            default: false
            }
        try RenderingError.require(valid, refusal())
        let references = argument.references
        let indirect = try bufferBinding.map { buffer throws(RenderingError) in try Self.references(argument, in: buffer, records: records) } ?? []
        switch (argument, references.accesses?.isEmpty) {
        case (_, nil) where indirect.contains(.allocation) || binding.type == .instanceAccelerationStructure || (indirect.contains(.unreflected) && references.samplers.isEmpty),
            (.bytes, true?) where indirect.contains(.allocation), _ where indirect.contains(.sampler) && references.samplers.isEmpty:
            throw .unmet(refusal())
        default: ()
        }
        let value: Pass.Argument =
            switch (argument, stages) {
            case (.threadgroupMemory(let length, _), .dispatch): .threadgroupMemory(RecordArena.aligned(length, alignment: MemoryLayout<SIMD4<UInt32>>.alignment))
            default: argument
            }
        return Binding(value: value, index: binding.index, alignment: alignment, usages: try argument.usages(for: access) + referenced(by: argument, stages: stages, device: device))
    }

    private static func referenced(by argument: Pass.Argument, stages: MTLStages, device: any MTLDevice) throws(RenderingError) -> [PassResourceUsage] {
        let references = argument.references
        try RenderingError.require(references.samplers.allSatisfy { sampler in sampler.device === device }, .sameDevice)
        return try (references.accesses ?? []).map { entry throws(RenderingError) in
            let usage = entry.staged(in: stages)
            try RenderingError.require((usage.resource as? any MTLTexture)?.allows(usage.access.textureUsage) != false, .textureUsage(usage.access.textureUsage))
            return usage
        }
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

    private static func references(_ argument: Pass.Argument, in binding: any MTLBufferBinding, records: ReflectedRecords) throws(RenderingError) -> [RecordLayout.Scalar] {
        switch argument {
        case .bytes(let bytes, let host, _, _): try records.layout(of: binding, holding: host, bytes: bytes.count).references(in: bytes)
        case .buffer(let buffer, let offset, let length, let host, _, _, _):
            try records.layout(of: binding, holding: host, bytes: buffer.region(offset: offset, length: length).count).references(in: nil)
        default: []
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass.Argument {
    fileprivate var attributeStride: Int? {
        switch self {
        case .buffer(_, _, _, _, _, _, let stride): stride
        default: nil
        }
    }

    fileprivate var textureElements: [(any MTLTexture)?] {
        switch self {
        case .textures(let values): values
        default: []
        }
    }
}

extension Dictionary where Key == Pass.Binding, Value == Pass.Argument {
    subscript(_ binding: any MTLBinding) -> Value? {
        let argument = Pass.Binding(binding).flatMap { self[$0] } ?? self[.named(binding.name)]
        let count = (binding as? any MTLTextureBinding)?.arrayLength ?? 0
        switch (argument?.textureElements.count ?? 1, count) {
        case (1, 2...):
            let slots = (0..<count).lazy.map { offset in offset == 0 ? argument : self[.texture(binding.index + offset)] }
            let valid = slots.contains { $0 != nil } && slots.allSatisfy { slot in slot == nil || slot?.textureElements.count == 1 }
            return valid ? .textures(slots.map { slot in slot?.textureElements.first.flatMap(\.self) }) : nil
        default: return argument
        }
    }

    @discardableResult func validate(in reflection: [any MTLBinding], allowsSpare: Bool, takesInputs: Bool = false) throws(RenderingError) -> Set<Pass.Binding> {
        let arguments = allowsSpare ? [:] : self
        let slots = arguments.isEmpty && !takesInputs ? [] : Set(reflection.compactMap(Pass.Binding.init))
        let invalid = arguments.keys.first { key in
            switch key {
            case .named(let name):
                let matches = reflection.lazy.filter { $0.name == name }.compactMap(Pass.Binding.init)
                return matches.isEmpty || matches.contains { self[$0] != nil }
            case .texture(let index) where !slots.contains(key) && self[key]?.textureElements.count == 1:
                return !reflection.lazy.compactMap { $0 as? any MTLTextureBinding }.contains { array in
                    let head = self[.texture(array.index)] ?? self[.named(array.name)]
                    return index > array.index && index - array.index < array.arrayLength && (head?.textureElements.count ?? 1) == 1
                }
            case .buffer where takesInputs && self[key]?.attributeStride != nil: return false
            default: return !slots.contains(key)
            }
        }
        try invalid.map { key in RenderingError.unmet(.argument(key)) }?.raise()
        return slots
    }
}
