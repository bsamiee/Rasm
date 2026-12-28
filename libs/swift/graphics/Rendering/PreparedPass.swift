internal import Algorithms
@unsafe @preconcurrency package import Metal
@unsafe @preconcurrency internal import MetalFX
internal import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

enum ComputeCommand: Sendable {
    case dispatch(any MTLComputePipelineState, ReflectedArguments, grid: Pass.Grid, group: MTLSize, indirect: PassResourceUsage?)
    case copy(source: any MTLTexture, target: any MTLTexture)
    case copyBuffer(source: any MTLBuffer, sourceOffset: Int, target: any MTLBuffer, targetOffset: Int, size: Int)
    case fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8)

    func table(in graph: inout PassGraph) throws(RenderingError) -> (any MTL4ArgumentTable)? {
        switch self {
        case .dispatch(_, let arguments, _, _, _): try arguments.makeTable(in: &graph)
        case .copy, .copyBuffer, .fill: nil
        }
    }

    func encode(table: (any MTL4ArgumentTable)?, into scope: inout ComputePassScope) {
        switch self {
        case .dispatch(let pipeline, let arguments, let grid, let group, let indirect):
            scope.encode(accessing: arguments.usages + [indirect].compactMap(\.self)) { scope in
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                arguments.threadgroupMemory.forEach { memory in scope.encoder.setThreadgroupMemoryLength(memory.length, index: memory.index) }
                switch grid {
                case .threads(let threads, _): scope.encoder.dispatchThreads(threadsPerGrid: threads, threadsPerThreadgroup: group)
                case .threadgroups(let groups, _), .cooperative(let groups, _): scope.encoder.dispatchThreadgroups(threadgroupsPerGrid: groups, threadsPerThreadgroup: group)
                case .indirect(let buffer, let offset): scope.encoder.dispatchThreads(indirectBuffer: buffer.gpuAddress + UInt64(offset))
                case .indirectThreadgroups(let buffer, let offset, _): scope.encoder.dispatchThreadgroups(indirectBuffer: buffer.gpuAddress + UInt64(offset), threadsPerThreadgroup: group)
                }
            }
        case .copy(let source, let target): scope.copy(from: source, to: target)
        case .copyBuffer(let source, let sourceOffset, let target, let targetOffset, let size):
            scope.copy(from: source, sourceOffset: sourceOffset, to: target, destinationOffset: targetOffset, size: size)
        case .fill(let buffer, let range, let value): scope.fill(buffer: buffer, range: range, value: value)
        }
    }
}

struct RenderCommand: Sendable {
    enum Invocation: Sendable {
        case draw(Pass.Draw)
        case mesh(Pass.MeshGrid, meshThreads: MTLSize, objectThreads: MTLSize)
        case tile(MTLSize?)
    }

    let pipeline: any MTLRenderPipelineState
    let state: RenderState
    let invocation: Invocation
    let arguments: [(stage: Pass.RenderCommand.Stage, bindings: ReflectedArguments)]
    let usages: [PassResourceUsage]

    func tables(in graph: inout PassGraph) throws(RenderingError) -> [(any MTL4ArgumentTable)?] { try arguments.map { argument throws(RenderingError) in try argument.bindings.makeTable(in: &graph) } }

    func encode(tables: [(any MTL4ArgumentTable)?], extent: SIMD2<Int>, into scope: inout RenderPassScope) throws(RenderingError) {
        scope.setRenderPipelineState(pipeline)
        scope.configure(state, extent: extent)
        zip(arguments, tables).forEach { argument, table in scope.setArgumentTable(table, atStages: argument.stage.stages.table) }
        try scope.prepareDraw(usages)
        switch invocation {
        case .draw(let draw): draw.encode(in: scope.encoder)
        case .tile(let threads):
            let size = threads ?? MTLSize(width: scope.encoder.tileWidth, height: scope.encoder.tileHeight, depth: 1)
            try RenderingError.require(size.depth == 1 && (1...scope.encoder.tileWidth).contains(size.width) && (1...scope.encoder.tileHeight).contains(size.height), .region)
            arguments.flatMap(\.bindings.threadgroupMemory).forEach { memory in scope.encoder.setThreadgroupMemoryLength(memory.length, offset: 0, index: memory.index) }
            scope.encoder.dispatchThreadsPerTile(size)
        case .mesh(let grid, let meshThreads, let objectThreads):
            objectMemory.forEach { memory in scope.encoder.setObjectThreadgroupMemoryLength(memory.length, index: memory.index) }
            switch grid {
            case .threads(let threads): scope.encoder.drawMeshThreads(threadsPerGrid: threads, threadsPerObjectThreadgroup: objectThreads, threadsPerMeshThreadgroup: meshThreads)
            case .threadgroups(let groups): scope.encoder.drawMeshThreadgroups(threadgroupsPerGrid: groups, threadsPerObjectThreadgroup: objectThreads, threadsPerMeshThreadgroup: meshThreads)
            case .indirect(let buffer, let offset):
                scope.encoder.drawMeshThreadgroups(indirectBuffer: buffer.gpuAddress + UInt64(offset), threadsPerObjectThreadgroup: objectThreads, threadsPerMeshThreadgroup: meshThreads)
            }
        }
    }

    var objectMemory: [(index: Int, length: Int)] { arguments.first { $0.stage == .object }?.bindings.threadgroupMemory ?? [] }
}

struct PreparedPass: Sendable {
    private enum Body: Sendable {
        case command(ComputeCommand)
        case encoded(@Sendable (inout PassGraph) throws(RenderingError) -> Void)
    }

    let label: String
    let work: CommandCosts.Work
    private let body: Body
    private let weight: Double
    private let cut: scheduling_axis_flags

    init(_ label: String, _ command: ComputeCommand, weight: Double = 1, cut: scheduling_axis_flags = []) {
        self.label = label
        (self.weight, self.cut) = (weight, cut)
        body = .command(command)
        work =
            switch command {
            case .dispatch(let pipeline, _, let grid, let group, _): CommandCosts.Work(.pipeline(ObjectIdentifier(pipeline)), weight * grid.threadCount(inGroupsOf: group))
            case .copy(_, let target): CommandCosts.Work(.transfer, Double(target.allocatedSize))
            case .copyBuffer(_, _, _, _, let size): CommandCosts.Work(.transfer, Double(size))
            case .fill(_, let range, _): CommandCosts.Work(.transfer, Double(range.count))
            }
    }

    init(_ label: String, filling target: (any MTLTexture)? = nil, weight: Double = 1, _ encode: @escaping @Sendable (inout PassGraph) throws(RenderingError) -> Void) {
        self.label = label
        work = CommandCosts.Work(.pass(label), weight * (target.map { texture in MTLSize(width: texture.width, height: texture.height, depth: texture.depth * texture.arrayLength).count } ?? 1))
        body = .encoded(encode)
        (self.weight, cut) = (weight, [])
    }

    private var command: ComputeCommand? {
        switch body {
        case .command(let command): command
        case .encoded: nil
        }
    }

    // --- [SPLITTING]

    func split(where fits: (CommandCosts.Work) -> Bool) -> [Self] {
        switch (body, fits(work)) {
        case (.command(.dispatch(let pipeline, let arguments, let grid, let group, nil)), false):
            let parts = arguments.gridOrigin.flatMap { origin in
                grid.longestAxis(among: cut, inGroupsOf: group).map { axis, groups in
                    func part(_ range: Range<Int>) -> Self {
                        var start = origin
                        start[axis] += UInt32(range.lowerBound * group.sides[axis])
                        let dispatch = ComputeCommand.dispatch(pipeline, arguments.moved(to: start), grid: grid.part(range, along: axis, inGroupsOf: group), group: group, indirect: nil)
                        return Self(label, dispatch, weight: weight, cut: cut)
                    }
                    let near = max((1..<groups).partitioningIndex { count in !fits(part(0..<count).work) } - 1, 1)
                    return [part(0..<near), part(near..<groups)]
                }
            }
            return parts ?? [self]
        case (.command, _), (.encoded, _): return [self]
        }
    }

    // --- [ENCODING]

    static func encode(_ passes: [Self], into graph: inout PassGraph, label: String?) throws(RenderingError) {
        _ = try passes.chunked { first, second in first.command != nil && second.command != nil }.map { passes throws(RenderingError) in
            let commands = passes.compactMap(\.command)
            switch passes.first?.body {
            case .encoded(let encode)?: try encode(&graph)
            case .command?, nil:
                let tables = try commands.map { command throws(RenderingError) in try command.table(in: &graph) }
                try graph.computePass(label: label ?? passes.first?.label) { scope in zip(commands, tables).forEach { command, table in command.encode(table: table, into: &scope) } }
            }
        }
    }

    // --- [PREPARATION]

    init?(_ pass: Pass, device: any MTLDevice, history: FrameHistory, load: (Pass.Library?) throws(RenderingError) -> PipelineLibrary) throws(RenderingError) {
        switch pass.operation {
        case .compute(let shader, let arguments, let grid):
            let (pipeline, name): (any MTLComputePipelineState, String) =
                switch shader {
                case .function(let name, let constants, let source, let linkage):
                    (try library(source, holding: name, load).prepared(ComputeRequest(name, constants: constants, linkage: linkage)), name)
                case .compiled(let pipeline): (pipeline, pipeline.label ?? "Compiled compute")
                }
            self.init(name, try .dispatch(pipeline, arguments: arguments, grid: grid, device: device, allowsSpare: pass.allowsSpareArguments), weight: pass.weight, cut: pass.cut)
        case .render(let render, let commands):
            let attachments = try render.attachments(on: device)
            let attempts = commands.map { command in Result { () throws(RenderingError) in try RenderCommand(command, attachments: attachments, device: device, load: load) } }
            let prepared = try attempts.map { attempt throws(RenderingError) in try attempt.get() }
            self.init(render.label, filling: attachments.usages.first?.resource as? any MTLTexture, weight: pass.weight) { graph throws(RenderingError) in
                let tables = try prepared.map { command throws(RenderingError) in try command.tables(in: &graph) }
                try render.descriptor.withLock { descriptor throws(RenderingError) in
                    descriptor.imageblockSampleLength = prepared.reduce(descriptor.imageblockSampleLength) { length, command in max(length, command.pipeline.imageblockSampleLength) }
                    try graph.renderPass(descriptor: descriptor, label: render.label, outputs: attachments.usages) { scope throws(RenderingError) in
                        _ = try zip(prepared, tables).map { command, tables throws(RenderingError) in try command.encode(tables: tables, extent: attachments.extent, into: &scope) }
                    }
                }
            }
        case .copy(let source, let target):
            try RenderingError.require(source.device === device, .sameDevice)
            try RenderingError.require(source.canCopy(to: target), .parameters)
            self.init("Texture copy", .copy(source: source, target: target))
        case .copyBuffer(let source, let sourceOffset, let target, let targetOffset, let size):
            try RenderingError.require(source.device === device && target.device === device, .sameDevice)
            let fits = size >= 0 && sourceOffset >= 0 && targetOffset >= 0 && size <= source.length - sourceOffset && size <= target.length - targetOffset
            try RenderingError.require(fits, .region)
            self.init("Buffer copy", .copyBuffer(source: source, sourceOffset: sourceOffset, target: target, targetOffset: targetOffset, size: size))
        case .fill(let buffer, let range, let value):
            try RenderingError.require(buffer.device === device, .sameDevice)
            try RenderingError.require(range.lowerBound >= 0 && range.upperBound <= buffer.length, .region)
            self.init("Buffer fill", .fill(buffer: buffer, range: range, value: value))
        case .spatial(let source, let target, let mode):
            let scaler = try history.metalFX.spatial(source: source, target: target, mode: mode, device: device)
            self.init("MetalFX spatial", filling: target) { graph throws(RenderingError) in
                (scaler.colorTexture, scaler.outputTexture) = (source, target)
                (scaler.inputContentWidth, scaler.inputContentHeight) = (source.width, source.height)
                defer { (scaler.colorTexture, scaler.outputTexture) = (nil, nil) }
                try graph.encode(scaler)
            }
        case .effect(let label, let encode): self.init(label, encode)
        case .native(let label, let usages, let body): self.init(label) { graph throws(RenderingError) in try graph.computePass(label: label, usages: usages, body) }
        case .model, .plan, .awaited, .fillTransient: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func library(_ source: Pass.Library?, holding function: String, _ load: (Pass.Library?) throws(RenderingError) -> PipelineLibrary) throws(RenderingError) -> PipelineLibrary {
    let stated = try load(source)
    return stated.holds(function) ? stated : try load(.rendering)
}

// --- [COMPUTE]

extension ComputeCommand {
    fileprivate static func dispatch(
        _ pipeline: any MTLComputePipelineState, arguments: [Pass.Binding: Pass.Argument], grid stated: Pass.Grid?, device: any MTLDevice, allowsSpare: Bool
    ) throws(RenderingError) -> Self {
        try RenderingError.require(pipeline.device === device, .sameDevice)
        let bound = try ReflectedArguments(pipeline.reflection.bindings(\.bindings), arguments: arguments, stages: .dispatch, device: device, allowsSpare: allowsSpare)
        try PassResourceUsage.validateTextureBindings(bound.usages)
        let grid: Pass.Grid =
            switch stated ?? bound.outputGrid {
            case let grid?: grid
            case nil: throw .unmet(.requiredInput)
            }
        let indirect: PassResourceUsage? =
            switch grid {
            case .indirect(let buffer, let offset): try PassResourceUsage(arguments: MTLDispatchThreadsIndirectArguments.self, in: buffer, at: offset, stages: .dispatch)
            case .indirectThreadgroups(let buffer, let offset, _): try PassResourceUsage(arguments: MTLDispatchThreadgroupsIndirectArguments.self, in: buffer, at: offset, stages: .dispatch)
            case .threads, .threadgroups, .cooperative: nil
            }
        try bound.threadgroupMemory.fit(in: device, beside: pipeline.staticThreadgroupMemoryLength)
        return .dispatch(pipeline, bound, grid: grid, group: try Renderer.threadgroupSize(for: grid, pipeline: pipeline), indirect: indirect)
    }
}

extension ReflectedArguments {
    fileprivate var outputGrid: Pass.Grid? {
        let outputs = bindings.compactMap { binding -> (index: Int, texture: any MTLTexture)? in
            switch binding.value {
            case .textures(let textures) where textures.count == 1 && binding.usages.first?.access.writeStages.contains(.dispatch) == true: textures[0].map { (binding.index, $0) }
            default: nil
            }
        }
        return outputs.min { first, second in first.index < second.index }.map { _, texture in
            .threads(MTLSize(width: texture.width, height: texture.height, depth: texture.textureType == .type3D ? texture.depth : texture.arrayLength))
        }
    }
}

extension Optional {
    func bindings(_ path: (Wrapped) -> [any MTLBinding]) throws(RenderingError) -> [any MTLBinding] {
        switch self {
        case let reflection?: path(reflection)
        case nil: throw .unmet(.bindingReflection)
        }
    }
}

extension [(index: Int, length: Int)] {
    fileprivate func fit(in device: any MTLDevice, beside held: Int = 0) throws(RenderingError) {
        let total = reduce(held) { total, memory in total + memory.length }
        try RenderingError.require(total <= device.maxThreadgroupMemoryLength, .capacity(total, limit: device.maxThreadgroupMemoryLength))
    }
}

extension Pass.Grid {
    fileprivate func longestAxis(among axes: scheduling_axis_flags, inGroupsOf group: MTLSize) -> (axis: Int, groups: Int)? {
        let groups: SIMD3<Int> =
            switch self {
            case .threads(let threads, _): (threads.sides &+ group.sides &- 1) / group.sides
            case .threadgroups(let groups, _), .cooperative(let groups, _): groups.sides
            case .indirect, .indirectThreadgroups: .zero
            }
        let permitted: [scheduling_axis_flags] = [.x, .y, .z]
        return permitted.indices.filter { axis in axes.contains(permitted[axis]) && groups[axis] > 1 }.max { groups[$0] < groups[$1] }.map { ($0, groups[$0]) }
    }

    fileprivate func part(_ range: Range<Int>, along axis: Int, inGroupsOf group: MTLSize) -> Self {
        func replaced(_ size: MTLSize, by length: Int) -> MTLSize {
            var sides = size.sides
            sides[axis] = length
            return MTLSize(width: sides.x, height: sides.y, depth: sides.z)
        }
        return switch self {
        case .threads(let threads, let stated):
            .threads(replaced(threads, by: min(range.upperBound * group.sides[axis], threads.sides[axis]) - range.lowerBound * group.sides[axis]), threadsPerThreadgroup: stated)
        case .threadgroups(let groups, let stated): .threadgroups(replaced(groups, by: range.count), threadsPerThreadgroup: stated)
        case .cooperative(let groups, let simdgroups): .cooperative(replaced(groups, by: range.count), simdgroups: simdgroups)
        case .indirect, .indirectThreadgroups: self
        }
    }
}

extension Pass.Grid {
    fileprivate func threadCount(inGroupsOf group: MTLSize) -> Double {
        switch self {
        case .threads(let threads, _): threads.count
        case .threadgroups(let groups, _), .cooperative(let groups, _): groups.count * group.count
        case .indirect, .indirectThreadgroups: 1
        }
    }
}

// --- [RENDER]

extension RenderCommand {
    fileprivate init(_ command: Pass.RenderCommand, attachments: RenderAttachments, device: any MTLDevice, load: (Pass.Library?) throws(RenderingError) -> PipelineLibrary) throws(RenderingError) {
        try attachments.validate(command.state)
        let (pipeline, invocation, stages, fetched): (any MTLRenderPipelineState, Invocation, [Pass.RenderCommand.Stage], [PassResourceUsage]) =
            switch command.invocation {
            case .draw(let shader, let draw): (try shader.pipeline(for: attachments, load: load), .draw(draw), [.vertex, .fragment], try draw.usages())
            case .mesh(let shader, let grid, let meshThreads, let objectThreads):
                try Self.mesh(try shader.pipeline(for: attachments, load: load), grid, meshThreads: meshThreads, objectThreads: objectThreads)
            case .tile(let function, let source, let constants, let threads):
                (
                    try library(source, holding: function, load).prepared(
                        RenderRequest(.tile(function), attachments: attachments.formats(), constants: constants, sampleCount: attachments.sampleCount)), .tile(threads), [.tile], []
                )
            }
        try RenderingError.require(pipeline.device === device && command.state.depthStencil.map { $0.device === device } ?? true, .sameDevice)
        let reflected = try stages.map { stage throws(RenderingError) in (stage: stage, bindings: try pipeline.reflection.bindings { stage.bindings(in: $0) }) }
        try command.sharedArguments.validate(in: reflected.flatMap(\.bindings), allowsSpare: command.allowsSpareArguments)
        let arguments = try reflected.map { stage, bindings throws(RenderingError) in
            let bound = try ReflectedArguments(
                bindings, arguments: command.stageArguments[stage] ?? [:], stages: stage.stages.hazards, device: device, shared: command.sharedArguments, allowsSpare: command.allowsSpareArguments)
            return (stage: stage, bindings: bound)
        }
        let bound = arguments.flatMap(\.bindings.usages)
        try PassResourceUsage.validateTextureBindings(bound)
        try RenderingError.require(!StorageIdentity.overlaps(attachments.usages.flatMap(\.storageRegions), bound.flatMap(\.storageRegions)), .disjointStorage)
        self.init(pipeline: pipeline, state: command.state, invocation: invocation, arguments: arguments, usages: fetched + bound)
        try objectMemory.fit(in: device)
    }

    private static func mesh(
        _ pipeline: any MTLRenderPipelineState, _ grid: Pass.MeshGrid, meshThreads: MTLSize?, objectThreads: MTLSize?
    ) throws(RenderingError) -> (any MTLRenderPipelineState, Invocation, [Pass.RenderCommand.Stage], [PassResourceUsage]) {
        func row(_ most: Int) -> MTLSize { MTLSize(width: min(max(most, 1), pipeline.device.maxThreadsPerThreadgroup.width), height: 1, depth: 1) }
        let objectThreads = objectThreads ?? pipeline.requiredThreadsPerObjectThreadgroup.nonempty ?? row(pipeline.maxTotalThreadsPerObjectThreadgroup)
        let meshThreads = meshThreads ?? pipeline.requiredThreadsPerMeshThreadgroup.nonempty ?? row(pipeline.maxTotalThreadsPerMeshThreadgroup)
        let usages = try grid.usages(for: pipeline, meshThreads: meshThreads, objectThreads: objectThreads)
        return (pipeline, .mesh(grid, meshThreads: meshThreads, objectThreads: objectThreads), [.object, .mesh, .fragment], usages)
    }
}

extension RenderAttachments {
    fileprivate func formats(blends: [PipelineBlendMode] = [], masks: [MTLColorWriteMask] = []) -> [RenderRequest.Attachment] {
        colorFormats.enumerated().map { index, format in RenderRequest.Attachment(format, blend: index < blends.count ? blends[index] : .disabled, writeMask: index < masks.count ? masks[index] : .all)
        }
    }
}

extension Pass.RenderShader {
    fileprivate func pipeline(for attachments: RenderAttachments, load: (Pass.Library?) throws(RenderingError) -> PipelineLibrary) throws(RenderingError) -> any MTLRenderPipelineState {
        switch self {
        case .compiled(let state): state
        case .functions(let vertex, let fragment, let source, let constants, let geometry, let linkage, let blends, let masks):
            try library(source, holding: vertex, load).prepared(
                RenderRequest(
                    .vertex(vertex), fragment: fragment, attachments: attachments.formats(blends: blends, masks: masks), constants: constants, geometryConstants: geometry, linkage: linkage,
                    sampleCount: attachments.sampleCount))
        case .mesh(let mesh, let object, let fragment, let source, let constants, let linkage, let blends, let masks):
            try library(source, holding: mesh, load).prepared(
                RenderRequest(
                    .mesh(mesh, object: object), fragment: fragment, attachments: attachments.formats(blends: blends, masks: masks), constants: constants, linkage: linkage,
                    sampleCount: attachments.sampleCount))
        }
    }
}

extension Pass.Draw {
    func usages() throws(RenderingError) -> [PassResourceUsage] {
        func require(_ count: Int = 0, from start: Int = 0) throws(RenderingError) { try RenderingError.require(start >= 0 && count >= 0 && count <= Int(UInt32.max) - start, .parameters) }
        switch self {
        case .primitives(_, let count, let start, let instances, let baseInstance):
            try require(count, from: start)
            try require(instances, from: baseInstance)
            return []
        case .indexed(_, let type, let buffer, let indices, let instances, _, let baseInstance):
            try require(instances, from: baseInstance)
            return [try PassResourceUsage(buffer: buffer, bytes: type.bytes(of: indices, in: buffer), access: .read(stages: .vertex))]
        case .indirect(_, let arguments, let offset): return [try PassResourceUsage(arguments: MTLDrawPrimitivesIndirectArguments.self, in: arguments, at: offset, stages: .vertex)]
        case .indexedIndirect(_, let type, let buffer, let indices, let arguments, let offset):
            return [
                try PassResourceUsage(buffer: buffer, bytes: type.bytes(of: indices, in: buffer), access: .read(stages: .vertex)),
                try PassResourceUsage(arguments: MTLDrawIndexedPrimitivesIndirectArguments.self, in: arguments, at: offset, stages: .vertex)
            ]
        case .batch(let draws): return try draws.map { draw throws(RenderingError) in try draw.usages() }.flatMap(\.self)
        }
    }

    func encode(in encoder: any MTL4RenderCommandEncoder) {
        switch self {
        case .primitives(let primitive, let count, let start, let instances, let baseInstance):
            encoder.drawPrimitives(primitiveType: primitive, vertexStart: start, vertexCount: count, instanceCount: instances, baseInstance: baseInstance)
        case .indexed(let primitive, let type, let buffer, let indices, let instances, let baseVertex, let baseInstance):
            encoder.drawIndexedPrimitives(
                primitiveType: primitive, indexCount: indices.count, indexType: type, indexBuffer: buffer.gpuAddress + UInt64(indices.lowerBound * type.stride),
                indexBufferLength: indices.count * type.stride, instanceCount: instances, baseVertex: baseVertex, baseInstance: baseInstance)
        case .indirect(let primitive, let arguments, let offset): encoder.drawPrimitives(primitiveType: primitive, indirectBuffer: arguments.gpuAddress + UInt64(offset))
        case .indexedIndirect(let primitive, let type, let buffer, let indices, let arguments, let offset):
            encoder.drawIndexedPrimitives(
                primitiveType: primitive, indexType: type, indexBuffer: buffer.gpuAddress + UInt64(indices.lowerBound * type.stride), indexBufferLength: indices.count * type.stride,
                indirectBuffer: arguments.gpuAddress + UInt64(offset))
        case .batch(let draws): draws.forEach { $0.encode(in: encoder) }
        }
    }
}

extension Pass.MeshGrid {
    fileprivate func usages(for pipeline: any MTLRenderPipelineState, meshThreads: MTLSize, objectThreads: MTLSize) throws(RenderingError) -> [PassResourceUsage] {
        let limit = pipeline.device.maxThreadsPerThreadgroup
        let mostObjects = pipeline.maxTotalThreadsPerObjectThreadgroup
        let isCountable =
            switch self {
            case .threads(let threads): Renderer.isCountable(threads)
            case .threadgroups(let groups): Renderer.isCountable(groups, by: objectThreads) && (mostObjects > 0 || groups.count <= Double(pipeline.maxTotalThreadgroupsPerMeshGrid))
            case .indirect: true
            }
        switch self {
        case .indirect: try RenderingError.require(pipeline.device.supportsFamily(.apple9), .deviceFamily(.apple9))
        case .threads, .threadgroups: ()
        }
        let isRequired =
            (pipeline.requiredThreadsPerObjectThreadgroup.nonempty.map { $0.sides == objectThreads.sides } ?? true)
            && (pipeline.requiredThreadsPerMeshThreadgroup.nonempty.map { $0.sides == meshThreads.sides } ?? true)
        let fits = objectThreads.fits(max(mostObjects, 1), within: limit) && meshThreads.fits(pipeline.maxTotalThreadsPerMeshThreadgroup, within: limit)
        try RenderingError.require(isCountable && isRequired && fits, .parameters)
        return switch self {
        case .indirect(let arguments, let offset): [try PassResourceUsage(arguments: MTLDispatchThreadgroupsIndirectArguments.self, in: arguments, at: offset, stages: [.object, .mesh])]
        case .threads, .threadgroups: []
        }
    }
}

// --- [GRIDS]

extension Renderer {
    package static func threadgroupSize(for grid: Pass.Grid, pipeline: any MTLComputePipelineState) throws(RenderingError) -> MTLSize {
        let most = pipeline.maxTotalThreadsPerThreadgroup
        let width = max(min(pipeline.threadExecutionWidth, most), 1)
        let limit = pipeline.device.maxThreadsPerThreadgroup
        let required = pipeline.requiredThreadsPerThreadgroup.nonempty
        let row = MTLSize(width: min(most, limit.width), height: 1, depth: 1)
        let (group, isCountable): (MTLSize?, Bool) =
            switch grid {
            case .threads(let threads, let stated):
                (
                    stated ?? required ?? MTLSize(width: min(width, limit.width), height: min(threads.height, most / width, limit.height), depth: 1),
                    isCountable(threads) && required.map { size in threads.sides % size.sides == .zero } ?? true
                )
            case .threadgroups(let groups, let stated):
                {
                    let threads = stated ?? required ?? row
                    return (threads, isCountable(groups, by: threads))
                }()
            case .cooperative(let groups, let simdgroups):
                {
                    let threads = MTLSize(width: min(simdgroups, most) * pipeline.threadExecutionWidth, height: 1, depth: 1)
                    return (threads, isCountable(groups, by: threads))
                }()
            case .indirectThreadgroups(_, _, let threads): (threads ?? required ?? row, true)
            case .indirect: (required ?? .one, true)
            }
        switch group {
        case let group? where isCountable && group.fits(most, within: limit) && required.map { $0.sides == group.sides } ?? true: return group
        case .some, nil: throw .unmet(.parameters)
        }
    }

    static func isCountable(_ extent: MTLSize, by group: MTLSize = .one) -> Bool {
        all(extent.sides .> .zero) && all(group.sides .> .zero) && all(extent.sides .<= SIMD3(repeating: Int(UInt32.max)) / group.sides)
    }
}

extension MTLSize {
    static let one = Self(width: 1, height: 1, depth: 1)

    var sides: SIMD3<Int> { SIMD3(width, height, depth) }
    fileprivate var count: Double { Double(width) * Double(height) * Double(depth) }
    fileprivate var nonempty: Self? { all(sides .> .zero) ? self : nil }

    fileprivate func fits(_ total: Int, within limit: Self) -> Bool { all(sides .> .zero) && all(sides .<= limit.sides) && width <= total / height / depth }
}
