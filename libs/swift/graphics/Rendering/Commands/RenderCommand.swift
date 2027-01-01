internal import Encoding
@unsafe @preconcurrency internal import Metal

// --- [TYPES] ---------------------------------------------------------------------------

struct RenderCommand: Sendable {
    struct Segment: Sendable {
        let render: Pass.Render
        let outputs: RenderAttachments
        let commands: [RenderCommand]

        func encode(into graph: inout PassGraph) throws(RenderingError) {
            try graph.renderPass(descriptor: render.snapshot(), label: render.label, outputs: outputs.usages, usages: commands.flatMap(\.usages)) { scope, frame throws(RenderingError) in
                try commands.forEach { command throws(RenderingError) in try command.encode(extent: outputs.extent, into: &scope, in: &frame) }
            }
        }
    }

    let amount: Double
    private let pipeline: any MTLRenderPipelineState
    private let state: RenderState
    private let invocation: Pass.RenderCommand.Invocation
    private let groups: (mesh: MTLSize, object: MTLSize)
    private let arguments: [(stage: MTLRenderStages, bindings: ReflectedArguments)]
    private let usages: [PassResourceUsage]
    private let holdsTileData: Bool
    private var memory: [ReflectedArguments.Memory]

    init(_ command: Pass.RenderCommand, attachments: RenderAttachments, renderer: Renderer, library: Pass.Library) throws(RenderingError) {
        try attachments.validate(command.state)
        let device = renderer.device
        let (pipeline, records): (any MTLRenderPipelineState, ReflectedRecords) =
            switch command.shader {
            case .request(let request, let source): try renderer.prepared(request.drawing(into: attachments), in: source ?? library)
            case .compiled(let pipeline): (pipeline, ReflectedRecords())
            }
        try RenderingError.require(pipeline.device === device && command.state.depthStencil.map { state in state.device === device } ?? true, .sameDevice)
        let hasObject = pipeline.maxTotalThreadsPerObjectThreadgroup > 0
        let (groups, fetched): ((mesh: MTLSize, object: MTLSize), [PassResourceUsage]) =
            switch command.invocation {
            case .draw(let draw): ((.one, .one), try draw.usages())
            case .tile: ((.one, .one), [])
            case .mesh(let grid, let mesh, let object): try grid.launch(on: pipeline, mesh: mesh, object: object, hasObject: hasObject)
            }
        let unit = hasObject ? groups.object : groups.mesh
        try RenderingError.require(command.planned?.upperBound?.isCountable(by: unit) ?? true, .parameters)
        let reflected = try command.stageArguments.map { stage, arguments throws(RenderingError) in (stage: stage, arguments: arguments, bindings: try pipeline.reflection.bindings(stage.bindings)) }
        let bindings = reflected.flatMap(\.bindings)
        try command.sharedArguments.validate(
            in: bindings, allowsSpare: command.planned != nil, takesInputs: !command.sharedArguments.isEmpty && reflected.contains { entry in entry.stage.table == .vertex })
        let arguments = try reflected.map { stage, arguments, bindings throws(RenderingError) in
            let bound = try ReflectedArguments(bindings, arguments: arguments, stages: stage.hazards, device: device, shared: command.sharedArguments, records: records, planned: command.planned)
            return (stage: stage.table, bindings: bound)
        }
        usages = fetched + arguments.flatMap(\.bindings.usages)
        try PassResourceUsage.validateTextureBindings(usages)
        let outputs = attachments.usages.flatMap(\.storageRegions)
        try RenderingError.require(!usages.contains { usage in StorageIdentity.overlaps(usage.storageRegions, outputs) }, .disjointStorage)
        try arguments.first { entry in entry.stage == .object }?.bindings.requireMemory(on: device)
        memory = arguments.filter { entry in entry.stage == .tile || entry.stage == .fragment }.flatMap(\.bindings.threadgroupMemory)
        holdsTileData = memory.contains { slot in slot.offset != nil } || bindings.contains { binding in binding.isUsed && [.imageblock, .imageblockData].contains(binding.type) }
        amount = (command.planned?.upperBound?.count ?? 0) * unit.count
        (self.pipeline, state, invocation, self.groups, self.arguments) = (pipeline, command.state, command.invocation, groups, arguments)
    }

    // --- [ORDERING]

    static func segments(_ commands: [Self], of descriptor: sending MTL4RenderPassDescriptor, label: String, outputs: RenderAttachments, device: any MTLDevice) throws(RenderingError) -> [Segment] {
        var tracker = BarrierTracker()
        let starts = commands.indices.filter { index in
            let accesses = BarrierTracker.Accesses(commands[index].usages)
            let isBlocked = !RenderPassScope.awaitableStages.isSuperset(of: tracker.barriers(for: accesses).producers)
            tracker = isBlocked ? BarrierTracker() : tracker
            tracker.record(accesses)
            return isBlocked
        }
        let bounds = [0] + starts + [commands.count]
        let groups = zip(bounds, bounds.dropFirst()).map { start, end in commands[start..<end] }
        let holders = groups.lazy.filter { group in group.contains(where: \.holdsTileData) }
        try RenderingError.require(groups.count == 1 || holders.dropFirst().isEmpty, .encoderStages(RenderPassScope.awaitableStages))
        let template = Pass.Render(descriptor: descriptor, label: label)
        return try groups.map { group throws(RenderingError) in
            let part = try template.snapshot()
            try part.continueDrawing(isFirst: group.startIndex == 0, isLast: group.endIndex == commands.count)
            let placed = try placing(group, in: part, limit: device.maxThreadgroupMemoryLength)
            let attachments = try groups.count == 1 ? outputs : RenderAttachments(part, device: device, stages: group.map(\.invocation).attachmentStages)
            return Segment(render: Pass.Render(descriptor: part, label: label), outputs: attachments, commands: placed)
        }
    }

    private static func placing(_ commands: ArraySlice<Self>, in descriptor: MTL4RenderPassDescriptor, limit: Int) throws(RenderingError) -> [Self] {
        let block = MemoryLayout<SIMD4<UInt32>>.size
        var end = commands.lazy.flatMap(\.memory).compactMap { slot in slot.offset.map { $0 + slot.length } }.max() ?? 0
        let placed = commands.map { command in
            var placed = command
            placed.memory = command.memory.map { slot in
                let start = slot.offset ?? RecordArena.aligned(end, alignment: max(slot.alignment, block))
                end = max(end, start + slot.length)
                return ReflectedArguments.Memory(index: slot.index, length: slot.length, alignment: slot.alignment, offset: start)
            }
            return placed
        }
        descriptor.threadgroupMemoryLength = max(descriptor.threadgroupMemoryLength, RecordArena.aligned(end, alignment: block))
        descriptor.imageblockSampleLength = commands.lazy.map(\.pipeline.imageblockSampleLength).reduce(descriptor.imageblockSampleLength, max)
        try RenderingError.require(descriptor.threadgroupMemoryLength <= limit, .capacity(descriptor.threadgroupMemoryLength, limit: limit))
        return placed
    }

    // --- [ENCODING]

    private func encode(extent: SIMD2<Int>, into scope: inout RenderPassScope, in frame: inout FrameSlot) throws(RenderingError) {
        try scope.order(usages)
        scope.setRenderPipelineState(pipeline)
        scope.configure(state, extent: extent)
        try arguments.forEach { stage, bindings throws(RenderingError) in
            let table = try bindings.table(in: &frame, residency: &scope.recording.residency)
            scope.setArgumentTable(table, atStages: stage)
            (stage == .object ? bindings.threadgroupMemory : []).forEach { slot in scope.encoder.setObjectThreadgroupMemoryLength(slot.length, index: slot.index) }
        }
        memory.forEach { slot in scope.encoder.setThreadgroupMemoryLength(slot.length, offset: slot.offset ?? 0, index: slot.index) }
        switch invocation {
        case .draw(let draw): draw.encode(in: scope.encoder)
        case .tile(let threads):
            let tile = MTLSize(width: scope.encoder.tileWidth, height: scope.encoder.tileHeight, depth: 1)
            let required = pipeline.requiredThreadsPerTileThreadgroup.nonempty ?? (pipeline.threadgroupSizeMatchesTileSize ? tile : nil)
            let group = threads ?? required ?? tile
            try RenderingError.require(group.fits(pipeline.maxTotalThreadsPerThreadgroup, within: tile) && required.map { size in size.sides == group.sides } ?? true, .region)
            scope.encoder.dispatchThreadsPerTile(group)
        case .mesh(.threads(let threads), _, _): scope.encoder.drawMeshThreads(threadsPerGrid: threads, threadsPerObjectThreadgroup: groups.object, threadsPerMeshThreadgroup: groups.mesh)
        case .mesh(.threadgroups(let count), _, _): scope.encoder.drawMeshThreadgroups(threadgroupsPerGrid: count, threadsPerObjectThreadgroup: groups.object, threadsPerMeshThreadgroup: groups.mesh)
        case .mesh(.indirect(let buffer, let offset), _, _):
            scope.encoder.drawMeshThreadgroups(indirectBuffer: buffer.gpuAddress + UInt64(offset), threadsPerObjectThreadgroup: groups.object, threadsPerMeshThreadgroup: groups.mesh)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence<Pass.RenderCommand.Invocation> {
    var attachmentStages: MTLStages {
        let stages = reduce(into: MTLStages()) { stages, invocation in
            switch invocation {
            case .tile: stages.formUnion(.tile)
            case .draw, .mesh: stages.formUnion(.fragment)
            }
        }
        return stages.isEmpty ? .fragment : stages
    }
}

extension RenderRequest {
    fileprivate func drawing(into target: RenderAttachments) -> Self {
        var request = self
        request.sampleCount = target.sampleCount
        request.attachments = target.colorFormats.enumerated().map { index, format in
            let stated = index < attachments.count ? attachments[index] : Attachment()
            return Attachment(format, blend: stated.blend, writeMask: stated.writeMask)
        }
        return request
    }
}
