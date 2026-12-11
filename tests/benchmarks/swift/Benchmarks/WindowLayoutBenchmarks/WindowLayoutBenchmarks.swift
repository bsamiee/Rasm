internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Foundation
internal import WindowLayout

// --- [CONSTANTS] -----------------------------------------------------------------------

private let displayBounds = CGRect(x: 0, y: 0, width: 3_840, height: 2_160)

// --- [MODELS] --------------------------------------------------------------------------

private struct FillFixture: Sendable {
    let obstacles: [CGRect]
}

private struct StripFixture: Sendable {
    let requests: [AxisSolveRequest]
    let workspace: StripWorkspace<Int>
    let memo: [UUID: AxisSolveMemo]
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
    let frames: [(id: Int, edge: LayoutEdge, rect: CGRect)]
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
        let width = prng.nextDouble(in: 180...640)
        let height = prng.nextDouble(in: 140...460)
        let x = prng.nextDouble(in: 0...(displayBounds.width - width))
        let y = prng.nextDouble(in: 0...(displayBounds.height - height))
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
        let preferred: Double? = index.isMultiple(of: 3) ? prng.nextDouble(in: 120...420) : nil
        return AxisSolveRequest(
            preferred: preferred,
            min: 80,
            max: prng.nextDouble(in: 300...900),
            weight: prng.nextDouble(in: 0.5...3.0),
        )
    }
    let columns: [StripColumn<Int>] = (0..<columnCount).map { index in
        StripColumn(
            members: [index * 2, index * 2 + 1],
            style: index.isMultiple(of: 4) ? .tabbed : .normal,
            widthPolicy: index.isMultiple(of: 2) ? .fraction(ratio: 0.35) : .points(value: 640),
        )
    }
    let workspace = StripWorkspace(columns: columns)
    let initial = workspace.resolveLayout(in: displayBounds, reusing: [:], gap: 8, columnGap: 10)
    return StripFixture(requests: requests, workspace: workspace, memo: initial.memo)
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
    let probes: [CGPoint] = (0..<16).map { _ in
        CGPoint(
            x: prng.nextDouble(in: 40...(displayBounds.width - 40)),
            y: prng.nextDouble(in: 40...(displayBounds.height - 40)),
        )
    }
    return TilingFixture(workspace: workspace, probePoints: probes, leafCount: leafCount)
}

private func makeZoneFixture(for regime: Regime) -> ZoneFixture {
    let zoneCount: Int =
        switch regime {
            case .easy: 4
            case .hard: 32
        }
    let layout = ZoneLayout(
        name: "bench-\(zoneCount)",
        kind: .grid(GridZoneModel.priorityGrid(count: zoneCount)),
        overlappingAlgorithm: .closestCenter,
    )
    var prng = DeterministicPRNG(seed: 0x1A70_0004)
    let probes: [CGPoint] = (0..<32).map { _ in
        CGPoint(
            x: prng.nextDouble(in: 0...displayBounds.width),
            y: prng.nextDouble(in: 0...displayBounds.height),
        )
    }
    return ZoneFixture(layout: layout, zoneCount: zoneCount, probes: probes)
}

private func makeStashFixture(for regime: Regime) -> StashFixture {
    let count: Int =
        switch regime {
            case .easy: 4
            case .hard: 64
        }
    let display = DisplayFrame(id: 1, bounds: displayBounds, isMain: true)
    let edges = LayoutEdge.allCases
    let frames: [(id: Int, edge: LayoutEdge, rect: CGRect)] = (0..<count).map { index in
        let edge = edges[index % edges.count]
        let y = Double((index * 137) % 1_600)
        let x = Double((index * 211) % 3_000)
        return (id: index, edge: edge, rect: CGRect(x: x, y: y, width: 640, height: 420))
    }
    let cursors: [CGPoint] = [
        CGPoint(x: 4, y: 200),
        CGPoint(x: displayBounds.maxX - 4, y: 400),
        CGPoint(x: 1_920, y: 1_080),
        CGPoint(x: 600, y: 4),
    ]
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

private func measureHistogramFill(_ fixture: FillFixture) -> Digest {
    let padding = PlacementPadding(outer: .uniform(12), windowGap: 8)
    let resolved = WindowPlacement.resolve(.fill(avoiding: fixture.obstacles), in: displayBounds, padding: padding)
    return Digest.compute { digest in
        digest.combine(resolved != nil)
        if let frame = resolved?.frame {
            digest.combine(frame)
        }
    }
}

private func measureStripSolver(_ fixture: StripFixture) -> Digest {
    let spans = StripAxisSolver.solve(fixture.requests, availableSpace: displayBounds.width, gap: 8, isTabbed: false)
    let cold = fixture.workspace.resolveLayout(in: displayBounds, reusing: [:], gap: 8, columnGap: 10)
    let warm = fixture.workspace.resolveLayout(in: displayBounds, reusing: fixture.memo, gap: 8, columnGap: 10)
    verifyCondition(cold.frames.count == warm.frames.count, label: "Strip memoization parity")
    return Digest.compute { digest in
        digest.combine(spans.count)
        for span in spans {
            digest.combine(span)
        }
        digest.combine(warm.frames.count)
        if let first = warm.frames[0] {
            digest.combine(first)
        }
    }
}

private func measureTilingTree(_ fixture: TilingFixture) -> Digest {
    let balanced = fixture.workspace.balancing()
    let frames = balanced.root?.resolveFrames(in: displayBounds, gap: 8) ?? [:]
    let neighbor = balanced.neighbor(of: 1, direction: .right, in: displayBounds, gap: 8)
    return Digest.compute { digest in
        digest.combine(frames.count)
        digest.combine(neighbor ?? -1)
        for id in 1...min(8, fixture.leafCount) {
            if let rect = frames[id] {
                digest.combine(rect)
            }
        }
        for point in fixture.probePoints {
            let hit = balanced.root?.splitBoundaryHit(at: point, in: displayBounds, gap: 8)
            digest.combine(hit?.path.count ?? -1)
            digest.combine(hit?.position ?? -1)
        }
    }
}

private func measureZoneSnapping(_ fixture: ZoneFixture) -> Digest {
    let rects = fixture.layout.resolvedZoneRects(in: displayBounds)
    let spanIndices = fixture.layout.combinedZoneRange(from: 0, to: max(0, rects.count - 1), in: displayBounds)
    let combined = fixture.layout.combinedZonesRect(spanIndices, in: displayBounds)
    return Digest.compute { digest in
        digest.combine(rects.count)
        digest.combine(spanIndices.count)
        if let combined {
            digest.combine(combined)
        }
        for point in fixture.probes {
            digest.combine(fixture.layout.selectZone(at: point, in: displayBounds) ?? -1)
        }
    }
}

private func measureStashLedger(_ fixture: StashFixture) -> Digest {
    let populated = fixture.frames.reduce((ledger: StashLedger<Int>(), evicted: 0)) { state, item in
        let step = state.ledger.stashingWithEvictions(item.id, edge: item.edge, restoredFrame: item.rect, on: fixture.display)
        return (step.ledger, state.evicted + step.evicted.count)
    }
    let revealed = fixture.cursors.reduce(populated.ledger) { ledger, cursor in
        populated.ledger.entries.keys.prefix(4).reduce(ledger) { current, id in
            current.updatingReveal(for: id, cursor: cursor, in: fixture.display.usableBounds)
        }
    }
    return Digest.compute { digest in
        digest.combine(populated.evicted)
        digest.combine(revealed.entries.count)
        for id in revealed.entries.keys.sorted().prefix(8) {
            if let frame = revealed.stashedFrame(for: id, in: fixture.display.usableBounds) {
                digest.combine(frame)
            }
        }
    }
}

private func measureRadialAndSpringDynamics(_ fixture: DynamicsFixture) -> Digest {
    let seed = RadialState(origin: CGPoint(x: 1_920, y: 1_080), slotCount: 8)
    let oscillator = SpringOscillator(value: 0, target: 960, velocity: 240, response: 0.35, dampingRatio: 0.85)
    let bezier = CubicBezierCurve.easeInOut
    let finalRadial = fixture.pointers.reduce((state: seed, slotSum: 0)) { acc, pointer in
        let stepped = RadialGeometry.step(acc.state, pointer: pointer)
        let contribution: Int =
            switch stepped.outcome {
                case .slot(let index, let ring): index + ring * 16
                case .center: 1
                case .resumeCurrent: 2
                case .cancelled: 3
            }
        return (stepped.state, acc.slotSum &+ contribution)
    }
    let springTotal = fixture.times.reduce(0.0) { total, time in total + oscillator.position(at: time) }
    let bezierTotal = fixture.progresses.reduce(0.0) { total, progress in total + bezier.value(atProgress: progress) }
    return Digest.compute { digest in
        digest.combine(finalRadial.slotSum)
        digest.combine(finalRadial.state.unwrappedAngleDegrees)
        digest.combine(springTotal)
        digest.combine(oscillator.settlingDuration())
        digest.combine(bezierTotal)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    registerRegimes(
        "WindowLayout/HistogramFill",
        profile: .alloc,
        maxIterations: 500,
        build: makeFillFixture,
        measure: measureHistogramFill,
    )
    registerRegimes(
        "WindowLayout/StripAxisSolver",
        profile: .alloc,
        maxIterations: 500,
        build: makeStripFixture,
        measure: measureStripSolver,
    )
    registerRegimes(
        "WindowLayout/TilingWorkspace",
        profile: .alloc,
        maxIterations: 500,
        build: makeTilingFixture,
        measure: measureTilingTree,
    )
    registerRegimes(
        "WindowLayout/ZoneSnapping",
        profile: .alloc,
        maxIterations: 500,
        build: makeZoneFixture,
        measure: measureZoneSnapping,
    )
    registerRegimes(
        "WindowLayout/StashLedger",
        profile: .alloc,
        maxIterations: 500,
        build: makeStashFixture,
        measure: measureStashLedger,
    )
    registerRegimes(
        "WindowLayout/RadialAndSpring",
        profile: .cpu,
        maxIterations: 1_000,
        build: makeDynamicsFixture,
        measure: measureRadialAndSpringDynamics,
    )
}
