internal import Encoding
@unsafe @preconcurrency package import Metal
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

enum ComputeCommand: Sendable {
    enum Launch: Sendable {
        case threads(MTLSize, group: MTLSize)
        case threadgroups(MTLSize, group: MTLSize)
        case indirect(MTLGPUAddress, arguments: PassResourceUsage, group: MTLSize?, upperBound: MTLSize?)

        var amount: Double {
            switch self {
            case .threads(let size, _): size.count
            case .threadgroups(let size, let group): size.count * group.count
            case .indirect(_, _, let group, let upperBound): (upperBound?.count ?? 1) * (group?.count ?? 1)
            }
        }

        func longestAxis(among axes: scheduling_axis_flags) -> (axis: Int, count: Int, width: Int)? {
            let (count, width): (SIMD3<Int>, SIMD3<Int>) =
                switch self {
                case .threads(let size, let group): ((size.sides &- 1) / group.sides &+ 1, group.sides)
                case .threadgroups(let size, let group): (size.sides, group.sides)
                case .indirect: (.zero, .zero)
                }
            let permitted: [3 of scheduling_axis_flags] = [.x, .y, .z]
            return permitted.indices.lazy.filter { axis in axes.contains(permitted[axis]) && count[axis] > 1 }.max { left, right in count[left] < count[right] }.map { axis in
                (axis, count[axis], width[axis])
            }
        }

        func part(_ range: Range<Int>, along axis: Int) -> Self {
            func replaced(_ size: MTLSize, by length: Int) -> MTLSize {
                var sides = size.sides
                sides[axis] = length
                return MTLSize(sides)
            }
            return switch self {
            case .threads(let size, let group): .threads(replaced(size, by: min(range.upperBound * group.sides[axis], size.sides[axis]) - range.lowerBound * group.sides[axis]), group: group)
            case .threadgroups(let size, let group): .threadgroups(replaced(size, by: range.count), group: group)
            case .indirect: self
            }
        }

        func accesses(including usages: [PassResourceUsage]) -> [PassResourceUsage] {
            switch self {
            case .indirect(_, let arguments, _, _): usages + [arguments]
            case .threads, .threadgroups: usages
            }
        }

        func encode(in encoder: any MTL4ComputeCommandEncoder) {
            switch self {
            case .threads(let size, let group): encoder.dispatchThreads(threadsPerGrid: size, threadsPerThreadgroup: group)
            case .threadgroups(let size, let group): encoder.dispatchThreadgroups(threadgroupsPerGrid: size, threadsPerThreadgroup: group)
            case .indirect(let address, _, nil, _): encoder.dispatchThreads(indirectBuffer: address)
            case .indirect(let address, _, let group?, _): encoder.dispatchThreadgroups(indirectBuffer: address, threadsPerThreadgroup: group)
            }
        }
    }

    case dispatch(any MTLComputePipelineState, ReflectedArguments, Launch)
    case transfer(Transfer, [PassResourceUsage])

    init(
        _ pipeline: any MTLComputePipelineState, request: ComputeRequest?, records: ReflectedRecords, arguments: [Pass.Binding: Pass.Argument], grid stated: Pass.Grid?, pass: Pass,
        device: any MTLDevice
    ) throws(RenderingError) {
        try RenderingError.require(pipeline.device === device, .sameDevice)
        let bound = try ReflectedArguments(pipeline.reflection.bindings(\.bindings), arguments: arguments, stages: .dispatch, device: device, records: records, planned: pass.planned)
        try bound.requireMemory(on: device, beside: pipeline.staticThreadgroupMemoryLength)
        let grid = try stated.value { () throws(RenderingError) in
            try request?.optimizeForPersistentKernel == true ? Pass.Grid.persistent(on: pipeline) : RenderingError.require(bound.outputGrid, or: .unmet(.requiredInput))
        }
        let launch = try grid.launch(
            on: pipeline, from: bound.gridOrigin?.value ?? .zero, upperBound: pass.planned?.upperBound, isMultiple: request?.threadGroupSizeIsMultipleOfThreadExecutionWidth == true)
        self = .dispatch(pipeline, bound, launch)
        try PassResourceUsage.validateTextureBindings(usages)
    }

    init(_ transfer: Transfer, device: any MTLDevice) throws(RenderingError) {
        let (transfer, usages) = try transfer.prepared()
        try RenderingError.require(usages.allSatisfy { usage in usage.resource.owningDevice === device }, .sameDevice)
        self = .transfer(transfer, usages)
    }

    var usages: [PassResourceUsage] {
        switch self {
        case .dispatch(_, let bindings, let launch): launch.accesses(including: bindings.usages)
        case .transfer(_, let usages): usages
        }
    }

    func encode(into scope: inout ComputePassScope, in frame: inout FrameSlot) throws(RenderingError) {
        switch self {
        case .dispatch(let pipeline, let bindings, let launch):
            let table = try bindings.table(in: &frame, residency: &scope.recording.residency)
            try scope.order(usages)
            scope.setComputePipelineState(pipeline)
            scope.setArgumentTable(table)
            bindings.threadgroupMemory.forEach { memory in scope.encoder.setThreadgroupMemoryLength(memory.length, index: memory.index) }
            launch.encode(in: scope.encoder)
        case .transfer(_, let usages) where usages.isEmpty: ()
        case .transfer(let transfer, let usages):
            try scope.order(usages)
            transfer.encode(in: scope.encoder)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ReflectedArguments {
    fileprivate var outputGrid: Pass.Grid? {
        let outputs = bindings.lazy.compactMap { binding -> (index: Int, texture: any MTLTexture)? in
            switch binding.value {
            case .textures(let textures) where textures.count == 1 && binding.usages.first?.access.writes.contains(.dispatch) == true: textures[0].map { texture in (binding.index, texture) }
            default: nil
            }
        }
        return outputs.min { first, second in first.index < second.index }.map { _, texture in
            .threads(MTLSize(width: texture.width, height: texture.height, depth: texture.textureType == .type3D ? texture.depth : texture.sliceCount))
        }
    }
}

extension Pass.Grid {
    package func threadsPerThreadgroup(of pipeline: any MTLComputePipelineState, from origin: SIMD3<UInt32> = .zero) throws(RenderingError) -> MTLSize {
        let (most, limit) = (pipeline.maxTotalThreadsPerThreadgroup, pipeline.device.maxThreadsPerThreadgroup)
        let (lanes, capacity) = (pipeline.threadExecutionWidth, min(most, limit.width))
        try RenderingError.require(lanes > 0 && capacity > 0 && limit.nonempty != nil, .parameters)
        let width = min(lanes, capacity)
        let required = pipeline.requiredThreadsPerThreadgroup.nonempty
        let row = MTLSize(width: capacity / width * width, height: 1, depth: 1)
        let group: MTLSize
        switch self {
        case .threads(let threads, let stated):
            try RenderingError.require(threads.isCountable(from: origin) && (required.map(threads.isDivisible(by:)) ?? true), .parameters)
            let height = min(threads.height, most / width, limit.height)
            group = stated ?? required ?? MTLSize(width: width, height: height, depth: min(threads.depth, most / width / height, limit.depth))
        case .threadgroups(let groups, let stated):
            group = stated ?? required ?? row
            try RenderingError.require(groups.isCountable(by: group, from: origin), .parameters)
        case .cooperative(let groups, let simdgroups):
            try RenderingError.require(simdgroups > 0 && simdgroups <= capacity / lanes, .parameters)
            group = MTLSize(width: simdgroups * lanes, height: 1, depth: 1)
            try RenderingError.require(groups.isCountable(by: group, from: origin), .parameters)
        case .indirectThreadgroups(_, _, let stated): group = stated ?? required ?? row
        case .indirect: throw .unmet(.parameters)
        }
        try RenderingError.require(group.fits(most, within: limit) && (required.map { size in size.sides == group.sides } ?? true), .parameters)
        return group
    }

    fileprivate static func persistent(on pipeline: any MTLComputePipelineState) throws(RenderingError) -> Self {
        let group = try Self.threadgroups(.one).threadsPerThreadgroup(of: pipeline)
        let count = pipeline.recommendedPersistentThreadgroupsPerGrid(forThreadsPerThreadgroup: group)
        try RenderingError.require(count > 0, .parameters)
        return .threadgroups(MTLSize(width: count, height: 1, depth: 1), threadsPerThreadgroup: group)
    }

    func launch(on pipeline: any MTLComputePipelineState, from origin: SIMD3<UInt32>, upperBound: MTLSize?, isMultiple: Bool) throws(RenderingError) -> ComputeCommand.Launch {
        func indirect<Arguments: BitwiseCopyable>(_ type: Arguments.Type, _ buffer: any MTLBuffer, _ offset: Int, group: MTLSize?) throws(RenderingError) -> ComputeCommand.Launch {
            try RenderingError.require(buffer.device === pipeline.device, .sameDevice)
            try RenderingError.require(upperBound?.isCountable(by: group ?? .one, from: origin) ?? true, .parameters)
            let arguments = try PassResourceUsage(arguments: type, in: buffer, at: offset, stages: .dispatch)
            return .indirect(buffer.gpuAddress + UInt64(offset), arguments: arguments, group: group, upperBound: upperBound)
        }
        func group() throws(RenderingError) -> MTLSize {
            let group = try threadsPerThreadgroup(of: pipeline, from: origin)
            try RenderingError.require(!isMultiple || Int(group.count).isMultiple(of: pipeline.threadExecutionWidth), .parameters)
            return group
        }
        switch self {
        case .threads(let size, _):
            let group = try group()
            try RenderingError.require(!isMultiple || size.isDivisible(by: group), .parameters)
            return .threads(size, group: group)
        case .threadgroups(let size, _), .cooperative(let size, _): return .threadgroups(size, group: try group())
        case .indirect(let buffer, let offset): return try indirect(MTLDispatchThreadsIndirectArguments.self, buffer, offset, group: nil)
        case .indirectThreadgroups(let buffer, let offset, _): return try indirect(MTLDispatchThreadgroupsIndirectArguments.self, buffer, offset, group: group())
        }
    }
}

extension MTLSize {
    static let one = Self(width: 1, height: 1, depth: 1)

    init(_ sides: SIMD3<Int>) { self.init(width: sides.x, height: sides.y, depth: sides.z) }

    var sides: SIMD3<Int> { SIMD3(width, height, depth) }
    var count: Double { Double(width) * Double(height) * Double(depth) }
    var nonempty: Self? { all(sides .> .zero) ? self : nil }

    func isCountable(by group: Self = .one, from origin: SIMD3<UInt32> = .zero) -> Bool {
        let limit = SIMD3(repeating: Int(UInt32.max))
        let available = pointwiseMin(limit, limit &- SIMD3<Int>(clamping: origin) &+ 1)
        return all(sides .> .zero) && all(group.sides .> .zero) && all(sides .<= available / group.sides)
    }
    func isDivisible(by group: Self) -> Bool { sides % group.sides == .zero }
    func fits(_ total: Int, within limit: Self) -> Bool { all(sides .> .zero) && all(sides .<= limit.sides) && width <= total / height / depth }
}
