internal import Encoding
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public protocol PassScope: ~Copyable {
    associatedtype Encoder: MTL4CommandEncoder

    static var stages: MTLStages { get }
    static var awaitableStages: MTLStages { get }

    var encoder: Encoder { get }

    mutating func retain(object: any AnyObject & Sendable)
}

extension PassScope where Self: ~Copyable {
    public static var awaitableStages: MTLStages { stages }

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) throws(RenderingError) {
        try RenderingError.require(Self.awaitableStages.isSuperset(of: afterEncoderStages), .encoderStages(Self.awaitableStages))
        try RenderingError.require(Self.stages.isSuperset(of: beforeEncoderStages), .encoderStages(Self.stages))
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public mutating func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) throws(RenderingError) {
        try RenderingError.require(Self.stages.isSuperset(of: afterEncoderStages), .encoderStages(Self.stages))
        try RenderingError.require(encoder.commandBuffer?.device === fence.device, .sameDevice)
        retain(object: fence)
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public mutating func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) throws(RenderingError) {
        try RenderingError.require(Self.stages.isSuperset(of: beforeEncoderStages), .encoderStages(Self.stages))
        try RenderingError.require(encoder.commandBuffer?.device === fence.device, .sameDevice)
        retain(object: fence)
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }
}

protocol RecordingScope: PassScope, ~Copyable { var recording: PassRecording { get set } }

extension RecordingScope where Self: ~Copyable {
    fileprivate mutating func prepare(_ usages: [PassResourceUsage], at stages: MTLStages? = nil) throws(RenderingError) {
        try recording.prepare(usages, in: encoder, stages: stages ?? Self.stages, awaiting: Self.awaitableStages)
    }

    fileprivate mutating func prepareBindings(_ usages: [PassResourceUsage], at stages: MTLStages) throws(RenderingError) {
        try PassResourceUsage.validateTextureBindings(usages)
        try prepare(usages, at: stages)
    }

    mutating func order(_ usages: [PassResourceUsage]) throws(RenderingError) {
        try recording.barriers(for: usages, awaiting: Self.awaitableStages).encode(in: encoder, at: .encoder, fence: recording.fence)
    }

    fileprivate mutating func bind(_ table: (any MTL4ArgumentTable)?, at stages: MTLRenderStages? = nil, _ set: (Encoder) -> Void) {
        attempt { scope throws(RenderingError) in
            try stages?.requireRenderStages()
            switch table {
            case let table? where table.device !== scope.recording.fence.device: throw .unmet(.sameDevice)
            case let table?: scope.recording.residency.retain(table)
            case nil: ()
            }
            set(scope.encoder)
        }
    }

    fileprivate mutating func attempt(on device: (any MTLDevice)? = nil, _ work: (inout Self) throws(RenderingError) -> Void) {
        do throws(RenderingError) {
            try recording.failure?.raise()
            try RenderingError.require(device.map { $0 === recording.fence.device } ?? true, .sameDevice)
            try work(&self)
        } catch { recording.fail(error) }
    }
}

public struct RenderPassScope: ~Copyable, ~Sendable, RecordingScope {
    public enum Attachment: Hashable, Sendable {
        case color(Int)
        case depth, stencil
    }

    public static var stages: MTLStages { [.vertex, .object, .mesh, .fragment, .tile] }
    public static var awaitableStages: MTLStages { [.vertex, .object, .mesh] }

    public let encoder: any MTL4RenderCommandEncoder
    private var pipelineState: (any MTLRenderPipelineState)?
    private var deferredStores: [Attachment: RenderAttachments.Store] = [:]
    var recording: PassRecording

    init(encoder: any MTL4RenderCommandEncoder, recording: consuming PassRecording) {
        self.encoder = encoder
        self.recording = recording
    }

    mutating func record<Value>(_ outputs: RenderAttachments, _ body: (inout Self) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        deferredStores = outputs.deferredStores
        defer {
            deferredStores.forEach { attachment, store in
                let action: MTLStoreAction = store.action == .unknown ? .dontCare : store.action
                switch attachment {
                case .color(let index): encoder.setColorStoreAction(action, index: index)
                case .depth: encoder.setDepthStoreAction(action)
                case .stencil: encoder.setStencilStoreAction(action)
                }
            }
        }
        let value = try body(&self)
        try recording.failure?.raise()
        try RenderingError.require(deferredStores.values.allSatisfy { $0.action != .unknown }, .requiredInput)
        return value
    }

    // --- [CONFIGURATION]

    public mutating func retain(object: any AnyObject & Sendable) { recording.residency.retain(object: object) }

    public mutating func setRenderPipelineState(_ pipelineState: any MTLRenderPipelineState) {
        attempt(on: pipelineState.device) { scope in
            scope.recording.residency.retain(pipelineState)
            scope.pipelineState = pipelineState
            scope.encoder.setRenderPipelineState(pipelineState)
        }
    }

    public mutating func setDepthStencilState(_ state: (any MTLDepthStencilState)?) {
        attempt { scope throws(RenderingError) in
            switch state {
            case let state? where state.device !== scope.recording.fence.device: throw .unmet(.sameDevice)
            case let state?: scope.retain(object: state)
            case nil: ()
            }
            scope.encoder.setDepthStencilState(state)
        }
    }

    public mutating func setStoreAction(_ action: MTLStoreAction, for attachment: Attachment) throws(RenderingError) {
        let store = try RenderingError.require(deferredStores[attachment], or: .unmet(.region))
        try store.require(action, for: attachment)
        deferredStores[attachment]?.action = action
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?, atStages stages: MTLRenderStages) { bind(table, at: stages) { $0.setArgumentTable(table, stages: stages) } }

    // --- [COMMANDS]

    public mutating func draw(_ draw: Pass.Draw, usages: [PassResourceUsage] = []) throws(RenderingError) {
        try prepareBindings(draw.usages() + usages, at: [.vertex, .fragment])
        draw.encode(in: encoder)
    }

    public mutating func drawMesh(_ grid: Pass.MeshGrid, meshThreads: MTLSize? = nil, objectThreads: MTLSize? = nil, usages: [PassResourceUsage]) throws(RenderingError) {
        let pipeline = try RenderingError.require(pipelineState, or: .unmet(.requiredInput))
        let hasObject = pipeline.maxTotalThreadsPerObjectThreadgroup > 0
        let launch = try grid.launch(on: pipeline, mesh: meshThreads, object: objectThreads, hasObject: hasObject)
        try prepareBindings(launch.fetched + usages, at: hasObject ? [.object, .mesh, .fragment] : [.mesh, .fragment])
        grid.encode(launch.groups, in: encoder)
    }

    public mutating func dispatchThreadsPerTile(_ threads: MTLSize? = nil, usages: [PassResourceUsage]) throws(RenderingError) {
        let pipeline = try RenderingError.require(pipelineState, or: .unmet(.requiredInput))
        let group = try pipeline.tileGroup(threads, in: encoder)
        try prepareBindings(usages, at: .tile)
        encoder.dispatchThreadsPerTile(group)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(RenderingError) {
        try prepare([buffer.usage(of: range, access: .read(stages: Self.awaitableStages))] + usages, at: Self.stages.subtracting(.tile))
        encoder.executeCommands(buffer: buffer, range: range)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(RenderingError) {
        let range = try PassResourceUsage(arguments: MTLIndirectCommandBufferExecutionRange.self, in: rangeBuffer, at: rangeOffset, stages: Self.awaitableStages)
        try prepare([PassResourceUsage(resource: buffer, access: .read(stages: Self.awaitableStages)), range] + usages, at: Self.stages.subtracting(.tile))
        encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
    }

    public mutating func writeTimestamp(after stage: MTLRenderStages, counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        attempt { scope throws(RenderingError) in
            try stage.requireRenderStages()
            try counterHeap.requireTimestamp(at: index)
            scope.recording.residency.retain(counterHeap)
            scope.encoder.writeTimestamp(granularity: granularity, after: stage, counterHeap: counterHeap, index: index)
        }
    }
}

public struct ComputePassScope: ~Copyable, ~Sendable, RecordingScope {
    public static var stages: MTLStages { [.dispatch, .blit, .accelerationStructure] }

    public let encoder: any MTL4ComputeCommandEncoder
    private var pipelineState: (any MTLComputePipelineState)?
    var recording: PassRecording

    init(encoder: any MTL4ComputeCommandEncoder, recording: consuming PassRecording) {
        self.encoder = encoder
        self.recording = recording
    }

    // --- [CONFIGURATION]

    public mutating func retain(object: any AnyObject & Sendable) { recording.residency.retain(object: object) }

    public mutating func setComputePipelineState(_ pipelineState: any MTLComputePipelineState) {
        attempt(on: pipelineState.device) { scope in
            scope.recording.residency.retain(pipelineState)
            scope.pipelineState = pipelineState
            scope.encoder.setComputePipelineState(pipelineState)
        }
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) { bind(table) { $0.setArgumentTable(table) } }

    // --- [COMMANDS]

    public mutating func dispatch(_ grid: Pass.Grid, imageblock: SIMD2<Int>? = nil, usages: [PassResourceUsage]) throws(RenderingError) {
        let pipeline = try RenderingError.require(pipelineState, or: .unmet(.requiredInput))
        let launch = try grid.launch(on: pipeline, from: .zero, upperBound: nil, isMultiple: false)
        let configure = try imageblock.map { size throws(RenderingError) in
            try RenderingError.require(all(size .> .zero) && all(size .<= SIMD2(repeating: pipeline.device.maximumTexture2DExtent)), .region)
            let bytes = pipeline.imageblockMemoryLength(forDimensions: MTLSize(width: size.x, height: size.y, depth: 1))
            let limit = pipeline.device.maxThreadgroupMemoryLength - pipeline.staticThreadgroupMemoryLength
            try RenderingError.require(bytes <= limit, .capacity(bytes, limit: limit))
            return { (encoder: any MTL4ComputeCommandEncoder) in encoder.setImageblockSize(width: size.x, height: size.y) }
        }
        try prepareBindings(launch.accesses(including: usages), at: .dispatch)
        configure?(encoder)
        launch.encode(in: encoder)
    }

    public mutating func copy(from source: any MTLBuffer, sourceOffset: Int, to target: any MTLBuffer, destinationOffset: Int, size: Int) {
        perform(.buffer(source, from: sourceOffset, to: target, at: destinationOffset, size: size))
    }

    public mutating func copy(
        from source: any MTLTexture, region: MTLRegion? = nil, sourceLevel: Int = 0, sourceSlice: Int = 0, to target: any MTLTexture, at origin: MTLOrigin? = nil, destinationLevel: Int = 0,
        destinationSlice: Int = 0
    ) { perform(Transfer(copying: source, region: region, level: sourceLevel, slice: sourceSlice, to: target, at: origin, destinationLevel: destinationLevel, destinationSlice: destinationSlice)) }

    public mutating func copy(from source: TensorSlice, to target: TensorSlice) { perform(.tensor(source, to: target)) }
    public mutating func copy(from source: any MTLAccelerationStructure, to target: any MTLAccelerationStructure, compactedSize: Int? = nil, reading resources: [any MTLAllocation] = []) {
        perform(.structure(source, to: target, compactedSize: compactedSize, reading: resources))
    }

    public mutating func writeCompactedSize(of source: any MTLAccelerationStructure, to target: any MTLBuffer, offset: Int = 0, reading resources: [any MTLAllocation] = []) {
        perform(.compactedSize(source, to: target, offset: offset, reading: resources))
    }

    public mutating func copy(
        from source: any MTLBuffer, offset: Int = 0, bytesPerRow: Int, bytesPerImage: Int = 0, to target: any MTLTexture, region: MTLRegion, level: Int = 0, slice: Int = 0, options: MTLBlitOption = []
    ) {
        let rows = Transfer.Rows(buffer: source, offset: offset, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage, options: options)
        perform(.upload(rows, to: Transfer.Place(texture: target, level: level, slice: slice, origin: region.origin), size: region.size))
    }

    public mutating func copy(
        from source: any MTLTexture, region: MTLRegion, level: Int = 0, slice: Int = 0, to target: any MTLBuffer, offset: Int = 0, bytesPerRow: Int, bytesPerImage: Int = 0, options: MTLBlitOption = []
    ) {
        let rows = Transfer.Rows(buffer: target, offset: offset, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage, options: options)
        perform(.read(Transfer.Place(texture: source, level: level, slice: slice, origin: region.origin), to: rows, size: region.size))
    }

    public mutating func fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8) { perform(.fill(buffer, range: range, value: value)) }
    public mutating func generateMipmaps(for texture: any MTLTexture) { perform(.mipmaps(texture)) }

    public mutating func optimizeContents(of texture: any MTLTexture, for access: Pass.TextureAccess, subresource: (slice: Int, level: Int)? = nil) {
        perform(.optimize(texture, for: access, subresource: subresource))
    }

    public mutating func resetCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>) { perform(.resetCommands(buffer, range)) }

    public mutating func copyCommands(sourceBuffer: any MTLIndirectCommandBuffer, sourceRange: Range<Int>, destinationBuffer: any MTLIndirectCommandBuffer, destinationIndex: Int) {
        perform(.copyCommands(sourceBuffer, sourceRange, to: destinationBuffer, at: destinationIndex))
    }

    public mutating func optimizeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>) { perform(.optimizeCommands(buffer, range)) }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(RenderingError) {
        try prepare([buffer.usage(of: range, access: .read(stages: .dispatch))] + usages, at: .dispatch)
        encoder.executeCommands(buffer: buffer, range: range)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(RenderingError) {
        let range = try PassResourceUsage(arguments: MTLIndirectCommandBufferExecutionRange.self, in: rangeBuffer, at: rangeOffset, stages: .dispatch)
        try prepare([PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)), range] + usages, at: .dispatch)
        encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
    }

    mutating func perform(_ transfer: Transfer) {
        attempt { scope throws(RenderingError) in
            let (transfer, usages) = try transfer.prepared()
            switch usages.first {
            case nil: ()
            case .some:
                try scope.prepare(usages)
                transfer.encode(in: scope.encoder)
            }
        }
    }

    // --- [TIMESTAMPS]

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        attempt { scope throws(RenderingError) in
            try counterHeap.requireTimestamp(at: index)
            switch (granularity, scope.encoder.stages().contains(.dispatch)) {
            case (.precise, false): try scope.prime()
            default: ()
            }
            scope.recording.residency.retain(counterHeap)
            scope.encoder.writeTimestamp(granularity: granularity, counterHeap: counterHeap, index: index)
        }
    }

    private mutating func prime() throws(RenderingError) {
        let renderer = try recording.renderer.orShared(for: recording.fence.device)
        let primer = try renderer.pipelineLibrary().prepared(ComputeRequest("rendering_timestamp_primer", reflects: false))
        recording.residency.retain(primer)
        encoder.setComputePipelineState(primer)
        encoder.dispatchThreadgroups(threadgroupsPerGrid: .one, threadsPerThreadgroup: .one)
        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: [.device])
        pipelineState.map(encoder.setComputePipelineState)
    }
}

public struct MachineLearningPassScope: ~Copyable, ~Sendable, RecordingScope {
    public static var stages: MTLStages { .machineLearning }

    public let encoder: any MTL4MachineLearningCommandEncoder
    private var intermediatesHeapSize: Int?
    var recording: PassRecording

    init(encoder: any MTL4MachineLearningCommandEncoder, recording: consuming PassRecording) {
        self.encoder = encoder
        self.recording = recording
    }

    public mutating func retain(object: any AnyObject & Sendable) { recording.residency.retain(object: object) }

    public mutating func setPipelineState(_ pipelineState: any MTL4MachineLearningPipelineState) {
        attempt(on: pipelineState.device) { scope in
            scope.recording.residency.retain(pipelineState)
            scope.intermediatesHeapSize = pipelineState.intermediatesHeapSize
            scope.encoder.setPipelineState(pipelineState)
        }
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) { bind(table) { $0.setArgumentTable(table) } }

    public mutating func dispatchNetwork(intermediatesHeap heap: any MTLHeap, usages: [PassResourceUsage] = []) {
        attempt { scope throws(RenderingError) in
            let required = try RenderingError.require(scope.intermediatesHeapSize, or: .unmet(.requiredInput))
            try RenderingError.require(heap.size >= required, .capacity(required, limit: heap.size))
            let scratch = PassResourceUsage(resource: heap, access: .readWrite(stages: .machineLearning))
            try RenderingError.require(!usages.contains { usage in StorageIdentity.overlaps(usage.storageRegions, scratch.storageRegions) }, .disjointStorage)
            try scope.prepare(usages + [scratch])
            scope.encoder.dispatchNetwork(intermediatesHeap: heap)
        }
    }
}

struct PassRecording: ~Copyable {
    var residency: RecordingResidency
    let renderer: Renderer?
    let fence: any MTLFence
    private let attachments: [StorageIdentity.Region]
    private(set) var queue: BarrierTracker
    private(set) var accesses: BarrierTracker.Accesses
    private(set) var failure: RenderingError?
    private var commands = BarrierTracker()
    private var command = BarrierTracker.Accesses()

    init(residency: consuming RecordingResidency, renderer: Renderer?, queue: BarrierTracker, fence: any MTLFence, accesses: BarrierTracker.Accesses, attachments: [StorageIdentity.Region]) {
        self.residency = residency
        (self.renderer, self.queue, self.fence, self.accesses, self.attachments) = (renderer, queue, fence, accesses, attachments)
    }

    fileprivate mutating func barriers(for usages: [PassResourceUsage], awaiting stages: MTLStages) throws(RenderingError) -> BarrierTracker.Barriers {
        command.replace(with: usages)
        let earlier = commands.barriers(for: command)
        try RenderingError.require(stages.isSuperset(of: earlier.producers), .encoderStages(stages))
        commands.record(command)
        return earlier
    }

    fileprivate mutating func prepare(_ usages: [PassResourceUsage], in encoder: any MTL4CommandEncoder, stages: MTLStages, awaiting producers: MTLStages) throws(RenderingError) {
        do throws(RenderingError) {
            try failure?.raise()
            try PassResourceUsage.validate(usages, stages: stages, device: fence.device)
            try RenderingError.require(attachments.isEmpty || !usages.contains { usage in StorageIdentity.overlaps(usage.storageRegions, attachments) }, .disjointStorage)
            let earlier = try barriers(for: usages, awaiting: producers)
            usages.forEach { usage in
                residency.retain(usage.resource)
                queue.mapPages(of: usage.resource)
            }
            queue.barriers(for: accesses.include(command)).encode(in: encoder, at: .queue, fence: fence)
            earlier.encode(in: encoder, at: .encoder, fence: fence)
        } catch {
            fail(error)
            throw error
        }
    }

    fileprivate mutating func fail(_ error: RenderingError) { failure = failure ?? error }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLRenderStages {
    fileprivate func requireRenderStages() throws(RenderingError) {
        try RenderingError.require(!isEmpty && isSubset(of: [.vertex, .fragment, .object, .mesh, .tile]), .encoderStages(RenderPassScope.stages))
    }
}

extension MTL4CounterHeap { fileprivate func requireTimestamp(at index: Int) throws(RenderingError) { try RenderingError.require(type == .timestamp && (0..<count).contains(index), .region) } }

extension MTLIndexType {
    var stride: Int { self == .uint16 ? MemoryLayout<UInt16>.stride : MemoryLayout<UInt32>.stride }

    func bytes(of indices: Range<Int>, in buffer: any MTLBuffer) throws(RenderingError) -> Range<Int> {
        try RenderingError.require(indices.lowerBound >= 0 && indices.upperBound <= buffer.length / stride && buffer.gpuAddress.isMultiple(of: UInt64(stride)), .region)
        try RenderingError.require(UInt64(indices.upperBound * stride) <= .max - buffer.gpuAddress, .region)
        return (indices.lowerBound * stride)..<(indices.upperBound * stride)
    }
}

extension MTLIndirectCommandBuffer {
    func usage(of range: Range<Int>, access: ResourceAccess) throws(RenderingError) -> PassResourceUsage {
        try RenderingError.require(range.lowerBound >= 0 && range.upperBound <= size, .capacity(range.upperBound, limit: size))
        return PassResourceUsage(resource: self, access: access)
    }
}
