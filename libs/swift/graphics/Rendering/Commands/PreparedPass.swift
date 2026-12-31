internal import Algorithms
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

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

    private init(_ label: String, _ command: ComputeCommand, weight: Double = 1, cut: scheduling_axis_flags = []) {
        self.label = label
        (self.weight, self.cut) = (weight, cut)
        body = .command(command)
        work =
            switch command {
            case .dispatch(let pipeline, _, let launch): CommandCosts.Work(.pipeline(pipeline), weight * launch.amount)
            case .transfer(let transfer, _): CommandCosts.Work(.transfer, transfer.bytes)
            }
    }

    init(_ label: String, amount: Double = 1, _ encode: @escaping @Sendable (inout PassGraph) throws(RenderingError) -> Void) {
        self.label = label
        work = CommandCosts.Work(.pass(label), amount)
        body = .encoded(encode)
        (weight, cut) = (1, [])
    }

    private var command: ComputeCommand? {
        switch body {
        case .command(let command): command
        case .encoded: nil
        }
    }

    // --- [PREPARATION]

    init?(_ pass: Pass, renderer: Renderer, library: Pass.Library) throws(RenderingError) {
        let device = renderer.device
        switch pass.operation {
        case .compute(let shader, let arguments, let grid):
            let (pipeline, records, request): (any MTLComputePipelineState, ReflectedRecords, ComputeRequest?) =
                switch shader {
                case .request(let request, let source): try renderer.prepared(request, in: source ?? library)
                case .compiled(let pipeline): (pipeline, ReflectedRecords(), nil)
                }
            let isWhole: Bool =
                switch grid {
                case .cooperative: true
                default: request?.optimizeForPersistentKernel == true
                }
            let command = try ComputeCommand(pipeline, request: request, records: records, arguments: arguments, grid: grid, pass: pass, device: device)
            self.init(request?.function ?? pipeline.label ?? "Compiled compute", command, weight: pass.weight, cut: isWhole ? [] : pass.cut)
        case .render(let render, let commands):
            let descriptor = try render.snapshot()
            let attachments = try RenderAttachments(descriptor, device: device, stages: commands.map(\.invocation).attachmentStages)
            let area = Double(attachments.extent.x) * Double(attachments.extent.y) * Double(max(1, descriptor.renderTargetArrayLength))
            let prepared = try commands.map { command in Result { () throws(RenderingError) in try RenderCommand(command, attachments: attachments, renderer: renderer, library: library) } }.settled()
            let segments = try RenderCommand.segments(prepared, of: descriptor, label: render.label, outputs: attachments, device: device)
            self.init(render.label, amount: pass.weight * max(area, prepared.reduce(0) { total, command in total + command.amount })) { graph throws(RenderingError) in
                try segments.encodeEach { segment throws(RenderingError) in try segment.encode(into: &graph) }
            }
        case .transfer(let transfer): self.init(transfer.label, try ComputeCommand(transfer, device: device))
        case .recorded(let label, let target, let record):
            try RenderingError.require(target.map { texture in texture.device === device } ?? true, .sameDevice)
            self.init(label, amount: pass.weight * (target.map { texture in texture.wholeSize.count * Double(texture.sliceCount) } ?? 1), record)
        case .prepared(let known): self = known
        case .model, .plan, .transient, .awaited: return nil
        }
    }

    // --- [SPLITTING]

    func split(where fits: (CommandCosts.Work) -> Bool) -> [Self] {
        switch (command, fits(work)) {
        case (.dispatch(let pipeline, let arguments, let launch)?, false):
            let parts = arguments.gridOrigin.flatMap { index, origin in
                launch.longestAxis(among: cut).map { axis, count, width in
                    func part(_ range: Range<Int>) -> Self {
                        var start = origin
                        start[axis] += UInt32(range.lowerBound * width)
                        return Self(label, .dispatch(pipeline, arguments.moved(to: start, at: index), launch.part(range, along: axis)), weight: weight, cut: cut)
                    }
                    let end = (1..<count).partitioningIndex { length in !fits(.init(work.kind, weight * launch.part(0..<length, along: axis).amount)) }
                    let near = max(end - 1, 1)
                    return part(0..<near).split(where: fits) + [part(near..<count)]
                }
            }
            return parts ?? [self]
        case (_, true), (.transfer?, _), (nil, _): return [self]
        }
    }

    // --- [ENCODING]

    static func encode(_ passes: [Self], into graph: inout PassGraph, label: String?, measuring heap: (any MTL4CounterHeap)? = nil) throws(RenderingError) {
        heap.map { heap in graph.writeTimestamp(counterHeap: heap, index: 0) }
        try passes.indices.chunked { first, second in passes[first].command != nil && passes[second].command != nil }.encodeEach { group throws(RenderingError) in
            switch passes[group.startIndex].body {
            case .encoded(let encode): try encode(&graph)
            case .command:
                let usages = passes[group].flatMap { pass in pass.command?.usages ?? [] }
                try graph.computePass(label: label ?? passes[group.startIndex].label, usages: usages) { scope, frame throws(RenderingError) in
                    try group.encodeEach { index throws(RenderingError) in
                        try passes[index].command?.encode(into: &scope, in: &frame)
                        (index == group.endIndex - 1 ? nil : heap).map { heap in scope.writeTimestamp(counterHeap: heap, index: index + 1) }
                    }
                }
            }
            heap.map { heap in graph.writeTimestamp(counterHeap: heap, index: group.endIndex) }
        }
    }
}
