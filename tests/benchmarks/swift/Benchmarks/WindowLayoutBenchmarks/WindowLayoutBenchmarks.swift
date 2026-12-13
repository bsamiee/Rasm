internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import Tagged

// --- [CONSTANTS] -----------------------------------------------------------------------

private let displayBounds = CGRect(x: 0, y: 0, width: 3_840, height: 2_160)

// --- [MODELS] --------------------------------------------------------------------------

private struct FillFixture: Sendable { let obstacles: [CGRect] }

private struct StripFixture: Sendable {
    let requests: [AxisSolveRequest]
    let workspace: StripWorkspace<Int>
}

private struct TilingFixture: Sendable {
    let workspace: TilingWorkspace<Int>
    let probePoints: [CGPoint]
    let leafCount: Int
}

private struct ZoneFixture: Sendable {
    let layout: ZoneLayout
    let zoneCount: Int
    let probes: [CGPoint]
}

private struct StashFixture: Sendable {
    let display: DisplayFrame
    let frames: [(id: Int, edge: DisplayDirection, rect: CGRect)]
    let cursors: [CGPoint]
}

private struct DynamicsFixture: Sendable {
    let steps: Int
    let pointers: [CGPoint]
    let times: [Double]
    let progresses: [Double]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func makeFillFixture(for regime: Regime) -> FillFixture {
    let count: Int =
        switch regime {
        case .easy: 8
        case .hard: 64
        }
    var prng = DeterministicPRNG(seed: 0x1A70_0001)
    let obstacles: [CGRect] = (0..<count).map { _ in
        let width = CGFloat.random(in: 180...640, using: &prng)
        let height = CGFloat.random(in: 140...460, using: &prng)
        let x = CGFloat.random(in: 0...(displayBounds.width - width), using: &prng)
        let y = CGFloat.random(in: 0...(displayBounds.height - height), using: &prng)
        return CGRect(x: x, y: y, width: width, height: height)
    }
    return FillFixture(obstacles: obstacles)
}

private func makeStripFixture(for regime: Regime) -> StripFixture {
    let columnCount: Int =
        switch regime {
        case .easy: 4
        case .hard: 32
        }
    var prng = DeterministicPRNG(seed: 0x1A70_0002)
    let requests: [AxisSolveRequest] = (0..<columnCount).map { index in
        let preferred: Double? = index.isMultiple(of: 3) ? Double.random(in: 120...420, using: &prng) : nil
        return AxisSolveRequest(preferred: preferred, min: 80, max: Double.random(in: 300...900, using: &prng), weight: Double.random(in: 0.5...3.0, using: &prng))
    }
    let columns: [StripColumn<Int>] = (0..<columnCount).map { index in
        StripColumn(members: [index * 2, index * 2 + 1], style: index.isMultiple(of: 4) ? .tabbed : .normal, widthPolicy: index.isMultiple(of: 2) ? .fraction(ratio: 0.35) : .points(value: 640))
    }
    return StripFixture(requests: requests, workspace: StripWorkspace(columns: columns))
}

private func makeTilingFixture(for regime: Regime) -> TilingFixture {
    let leafCount: Int =
        switch regime {
        case .easy: 8
        case .hard: 64
        }
    let workspace: TilingWorkspace<Int> = (1...leafCount).reduce(TilingWorkspace<Int>()) { current, id in
        let axis: LayoutAxis = id.isMultiple(of: 2) ? .horizontal : .vertical
        let target: Int? = id > 1 ? ((id / 2) % max(1, id - 1)) + 1 : nil
        return current.inserting(id, beside: target, axis: axis, ratio: 0.48)
    }
    var prng = DeterministicPRNG(seed: 0x1A70_0003)
    let probes: [CGPoint] = (0..<16).map { _ in CGPoint(x: CGFloat.random(in: 40...(displayBounds.width - 40), using: &prng), y: CGFloat.random(in: 40...(displayBounds.height - 40), using: &prng)) }
    return TilingFixture(workspace: workspace, probePoints: probes, leafCount: leafCount)
}

private func makeZoneFixture(for regime: Regime) -> ZoneFixture {
    let zoneCount: Int =
        switch regime {
        case .easy: 4
        case .hard: 32
        }
    let layout = ZoneLayout(name: "bench-\(zoneCount)", kind: .grid(GridZoneModel.priorityGrid(count: zoneCount)), overlappingAlgorithm: .closestCenter)
    var prng = DeterministicPRNG(seed: 0x1A70_0004)
    let probes: [CGPoint] = (0..<32).map { _ in CGPoint(x: CGFloat.random(in: 0...displayBounds.width, using: &prng), y: CGFloat.random(in: 0...displayBounds.height, using: &prng)) }
    return ZoneFixture(layout: layout, zoneCount: zoneCount, probes: probes)
}

private func makeStashFixture(for regime: Regime) -> StashFixture {
    let count: Int =
        switch regime {
        case .easy: 4
        case .hard: 64
        }
    let display = DisplayFrame(id: 1, bounds: displayBounds, isMain: true)
    let edges = DisplayDirection.allCases
    let frames: [(id: Int, edge: DisplayDirection, rect: CGRect)] = (0..<count).map { index in
        let edge = edges[index % edges.count]
        let y = Double((index * 137) % 1_600)
        let x = Double((index * 211) % 3_000)
        return (id: index, edge: edge, rect: CGRect(x: x, y: y, width: 640, height: 420))
    }
    let cursors: [CGPoint] = [CGPoint(x: 4, y: 200), CGPoint(x: displayBounds.maxX - 4, y: 400), CGPoint(x: 1_920, y: 1_080), CGPoint(x: 600, y: 4)]
    return StashFixture(display: display, frames: frames, cursors: cursors)
}

private func makeDynamicsFixture(for regime: Regime) -> DynamicsFixture {
    let steps: Int =
        switch regime {
        case .easy: 16
        case .hard: 512
        }
    let origin = CGPoint(x: 1_920, y: 1_080)
    let pointers: [CGPoint] = (0..<steps).map { index in
        let angle = Double(index) * 0.27
        let radius = 42.0 + Double(index % 4) * 28.0
        return CGPoint(x: origin.x + cos(angle) * radius, y: origin.y + sin(angle) * radius)
    }
    let times: [Double] = (0..<steps).map { index in Double(index) / 120.0 }
    let progresses: [Double] = (0..<steps).map { index in Double(index + 1) / Double(steps + 1) }
    return DynamicsFixture(steps: steps, pointers: pointers, times: times, progresses: progresses)
}

// --- [WORKLOADS]

private func measureHistogramFill(_ fixture: FillFixture) -> Int {
    WindowPlacement.resolve(.fill(avoiding: fixture.obstacles), in: displayBounds.insetBy(dx: 12, dy: 12), padding: PaddingPolicy(windowGap: 8)).map(\.frame).hashValue
}

private func measureStripSolver(_ fixture: StripFixture) -> Int {
    let frames = fixture.workspace.resolveLayout(in: displayBounds, gap: 8, columnGap: 10)
    var digest = Hasher()
    digest.combine(fixture.requests.spans(in: displayBounds.width, gap: 8))
    digest.combine(frames.count)
    digest.combine(frames[0])
    return digest.finalize()
}

private func measureTilingTree(_ fixture: TilingFixture) -> Int {
    let balanced = fixture.workspace.balancing()
    let frames = balanced.root?.resolveFrames(in: displayBounds, gap: 8) ?? [:]
    let neighbor = balanced.neighbor(of: 1, direction: .right, in: displayBounds, gap: 8)
    var digest = Hasher()
    digest.combine(frames.count)
    digest.combine(neighbor ?? -1)
    (1...min(8, fixture.leafCount)).lazy.compactMap { id in frames[id] }.forEach { rect in digest.combine(rect) }
    fixture.probePoints.forEach { point in
        let hit = balanced.root?.splitBoundaryHit(at: point, in: displayBounds, gap: 8)
        digest.combine(hit?.path.count ?? -1)
        digest.combine(hit?.position ?? -1)
    }
    return digest.finalize()
}

private func measureZoneSnapping(_ fixture: ZoneFixture) -> Int {
    let rects = fixture.layout.resolvedZoneRects(in: displayBounds)
    let spanIndices = fixture.layout.combinedZoneRange(from: 0, to: max(0, rects.count - 1), in: displayBounds)
    let combined = fixture.layout.combinedZonesRect(spanIndices, in: displayBounds)
    var digest = Hasher()
    digest.combine(rects.count)
    digest.combine(spanIndices.count)
    switch combined {
    case let selection?: digest.combine(selection)
    case nil: break
    }
    fixture.probes.forEach { point in digest.combine(fixture.layout.selectZone(at: point, in: displayBounds) ?? -1) }
    return digest.finalize()
}

private func measureStashLedger(_ fixture: StashFixture) -> Int {
    let populated = fixture.frames.reduce((ledger: StashLedger<Int>(), evicted: 0)) { state, item in
        let step = state.ledger.stashing(item.id, edge: item.edge, restoredFrame: item.rect, on: fixture.display)
        return (step.ledger, state.evicted + step.evicted.count)
    }
    let orderedIDs = populated.ledger.entries.keys.sorted()
    let revealed = fixture.cursors.reduce(populated.ledger) { ledger, cursor in
        orderedIDs.prefix(4).reduce(ledger) { current, id in current.updatingReveal(for: id, cursor: cursor, in: fixture.display.usableBounds) }
    }
    var digest = Hasher()
    digest.combine(populated.evicted)
    digest.combine(revealed.entries.count)
    orderedIDs.prefix(8).lazy.compactMap { id in revealed.stashedFrame(for: id, in: fixture.display.usableBounds) }.forEach { frame in digest.combine(frame) }
    return digest.finalize()
}

private func measureRadialAndSpringDynamics(_ fixture: DynamicsFixture) -> Int {
    let seed = RadialState(origin: CGPoint(x: 1_920, y: 1_080), slotCount: 8)
    let dynamics = StripDynamicsPolicy(response: 0.35, dampingRatio: 0.85)
    let finalRadial = fixture.pointers.reduce((state: seed, slotSum: 0)) { acc, pointer in
        let stepped = acc.state.moving(to: pointer)
        let contribution: Int =
            switch stepped.outcome {
            case .slot(let index, let ring): index + ring * 16
            case .center: 1
            case .resumeCurrent: 2
            case .cancelled: 3
            }
        return (stepped.state, acc.slotSum &+ contribution)
    }
    let springTotal = fixture.times.reduce(0.0) { total, time in total + dynamics.spring(displacement: -960, velocity: 240, at: time).displacement }
    let overscrollTotal = fixture.progresses.reduce(0.0) { total, progress in total + dynamics.rubberBand(progress * 1_600 - 200, within: 0...1_200) }
    var digest = Hasher()
    digest.combine(finalRadial.slotSum)
    digest.combine(finalRadial.state.unwrappedAngleDegrees)
    digest.combine(springTotal)
    digest.combine(dynamics.springDuration(displacement: -960, velocity: 240))
    digest.combine(overscrollTotal)
    return digest.finalize()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    register("WindowLayout/HistogramFill", over: .regimes, profile: .alloc, maxIterations: 500, build: makeFillFixture) { fixture, _ in measureHistogramFill(fixture) }
    register("WindowLayout/StripAxisSolver", over: .regimes, profile: .alloc, maxIterations: 500, build: makeStripFixture) { fixture, _ in measureStripSolver(fixture) }
    register("WindowLayout/TilingWorkspace", over: .regimes, profile: .alloc, maxIterations: 500, build: makeTilingFixture) { fixture, _ in measureTilingTree(fixture) }
    register("WindowLayout/ZoneSnapping", over: .regimes, profile: .alloc, maxIterations: 500, build: makeZoneFixture) { fixture, _ in measureZoneSnapping(fixture) }
    register("WindowLayout/StashLedger", over: .regimes, profile: .alloc, maxIterations: 500, build: makeStashFixture) { fixture, _ in measureStashLedger(fixture) }
    register("WindowLayout/RadialAndSpring", over: .regimes, profile: .cpu, maxIterations: 1_000, build: makeDynamicsFixture) { fixture, _ in measureRadialAndSpringDynamics(fixture) }
}
