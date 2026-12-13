internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import Tagged

// --- [CONSTANTS] -----------------------------------------------------------------------

private let displayBounds = CGRect(x: 0, y: 0, width: 3_840, height: 2_160)
private let probes: [CGPoint] = (0..<32).map { index in
    let turn = Double(index) * 0.618_033_988_75
    return CGPoint(x: 40 + (displayBounds.width - 80) * turn.truncatingRemainder(dividingBy: 1), y: 40 + (displayBounds.height - 80) * (turn * 1.7).truncatingRemainder(dividingBy: 1))
}
private let frameTimes: [Double] = (1...240).map { frame in Double(frame) / 120 }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func obstacles(_ count: Int) -> [CGRect] {
    (0..<count).map { index in
        let size = CGSize(width: 180 + Double(index * 97 % 460), height: 140 + Double(index * 61 % 320))
        return CGRect(
            origin: CGPoint(
                x: Double(index * 211).truncatingRemainder(dividingBy: displayBounds.width - size.width), y: Double(index * 137).truncatingRemainder(dividingBy: displayBounds.height - size.height)),
            size: size)
    }
}

private func requests(_ count: Int) -> [AxisSolveRequest] {
    (0..<count).map { index in
        AxisSolveRequest(preferred: index.isMultiple(of: 3) ? 120 + Double(index * 53 % 300) : nil, min: 80, max: 300 + Double(index * 89 % 600), weight: 0.5 + Double(index % 5) * 0.5)
    }
}

private func strip(_ count: Int) -> StripWorkspace<Int> {
    StripWorkspace(
        columns: (0..<count).map { index in
            StripColumn(members: [index * 2, index * 2 + 1], style: index.isMultiple(of: 4) ? .tabbed : .normal, widthPolicy: index.isMultiple(of: 2) ? .fraction(ratio: 0.35) : .points(value: 640))
        })
}

private func tiling(_ count: Int) -> TilingWorkspace<Int> {
    (1...count).reduce(TilingWorkspace<Int>()) { workspace, id in workspace.inserting(id, beside: id > 1 ? id / 2 : nil, axis: id.isMultiple(of: 2) ? .horizontal : .vertical, ratio: 0.48) }
}

private func zones(_ count: Int) -> ZoneLayout { ZoneLayout(name: "zones-\(count)", kind: .grid(GridZoneModel.priorityGrid(count: count)), overlappingAlgorithm: .closestCenter) }

private func stashed(_ count: Int) -> [(id: Int, edge: DisplayDirection, frame: CGRect)] {
    let directions = DisplayDirection.allCases
    let size = CGSize(width: 640, height: 380)
    let spacing = StashPolicy.standard.coexistenceGap + 1
    return (0..<count).map { index in
        let slot = Double(index / directions.count)
        return (id: index, edge: directions[index % directions.count], frame: .init(origin: CGPoint(x: slot * (size.width + spacing), y: slot * (size.height + spacing)), size: size))
    }
}

private func stash(_ windows: some Collection<(id: Int, edge: DisplayDirection, frame: CGRect)>, on display: DisplayFrame) -> StashLedger<Int> {
    let ledger = windows.reduce(StashLedger<Int>()) { ledger, window in ledger.stashing(window.id, edge: window.edge, restoredFrame: window.frame, on: display).ledger }
    precondition(ledger.entries.count == windows.count, "Stash fixtures must coexist at their declared size")
    return ledger
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    let display = DisplayFrame(id: 1, bounds: displayBounds, isMain: true)
    [8, 64].forEach { count in
        Benchmark("WindowPlacement.resolve", configuration: .init(tags: ["action": "fill", "obstacles": "\(count)"])) { _, avoided in
            blackHole(WindowPlacement.resolve(.fill(avoiding: avoided), in: displayBounds, padding: PaddingPolicy(windowGap: 8)))
        } setup: {
            obstacles(count)
        }
    }
    [4, 32].forEach { count in
        let tags = ["columns": "\(count)"]
        Benchmark("AxisSolveRequest.spans", configuration: .init(tags: tags)) { _, input in
            blackHole(input.spans(in: displayBounds.width, gap: 8))
        } setup: {
            requests(count)
        }
        Benchmark("StripWorkspace.resolveLayout", configuration: .init(tags: tags)) { _, workspace in
            blackHole(workspace.resolveLayout(in: displayBounds, gap: 8, columnGap: 10))
        } setup: {
            strip(count)
        }
    }
    [8, 64].forEach { count in
        let tags = ["leaves": "\(count)"]
        Benchmark("TilingWorkspace.inserting", configuration: .init(tags: tags)) { _, workspace in
            blackHole(workspace.inserting(count + 1, beside: count / 2, axis: .horizontal))
        } setup: {
            tiling(count)
        }
        Benchmark("TilingWorkspace.balancing", configuration: .init(tags: tags)) { _, workspace in
            blackHole(workspace.balancing())
        } setup: {
            tiling(count)
        }
        Benchmark("TilingWorkspace.neighbor", configuration: .init(tags: tags)) { _, workspace in
            blackHole(DisplayDirection.allCases.map { direction in workspace.neighbor(of: count / 2, direction: direction, in: displayBounds, gap: 8) })
        } setup: {
            tiling(count).balancing()
        }
        Benchmark("TilingNode.resolveFrames", configuration: .init(tags: tags)) { _, root in
            blackHole(root?.resolveFrames(in: displayBounds, gap: 8))
        } setup: {
            tiling(count).balancing().root
        }
        Benchmark("TilingNode.splitBoundaryHit", configuration: .init(tags: tags.merging(["probes": "\(probes.count)"]) { _, stated in stated })) { _, root in
            blackHole(probes.map { point in root?.splitBoundaryHit(at: point, in: displayBounds, gap: 8) })
        } setup: {
            tiling(count).balancing().root
        }
    }
    [4, 32].forEach { count in
        let tags = ["zones": "\(count)"]
        Benchmark("ZoneLayout.resolvedZoneRects", configuration: .init(tags: tags)) { _, layout in
            blackHole(layout.resolvedZoneRects(in: displayBounds))
        } setup: {
            zones(count)
        }
        Benchmark("ZoneLayout.selectZone", configuration: .init(tags: tags.merging(["probes": "\(probes.count)"]) { _, stated in stated })) { _, layout in
            blackHole(probes.map { point in layout.selectZone(at: point, in: displayBounds) })
        } setup: {
            zones(count)
        }
        Benchmark("ZoneLayout.combinedZonesRect", configuration: .init(tags: tags)) { _, selection in
            blackHole(selection.layout.combinedZonesRect(selection.indices, in: displayBounds))
        } setup: {
            let layout = zones(count)
            let indices = layout.combinedZoneRange(from: 0, to: count - 1, in: displayBounds)
            precondition(!indices.isEmpty, "The benchmark must combine real zones")
            return (layout: layout, indices: indices)
        }
    }
    [4, 16].forEach { count in
        let tags = ["windows": "\(count)"]
        Benchmark("StashLedger.stashing", configuration: .init(tags: tags)) { _, fixture in
            blackHole(fixture.ledger.stashing(count, edge: fixture.incoming.edge, restoredFrame: fixture.incoming.frame, on: display))
        } setup: {
            let windows = stashed(count)
            return (ledger: stash(windows, on: display), incoming: windows[0])
        }
        Benchmark("StashLedger.updatingReveal", configuration: .init(tags: tags.merging(["probes": "\(probes.count)"]) { _, stated in stated })) { _, fixture in
            blackHole(probes.reduce(fixture.ledger) { current, cursor in fixture.ids.reduce(current) { revealed, id in revealed.updatingReveal(for: id, cursor: cursor, in: display.usableBounds) } })
        } setup: {
            let ledger = stash(stashed(count), on: display)
            return (ledger: ledger, ids: ledger.entries.keys.sorted())
        }
    }
    Benchmark("RadialState.moving", configuration: .init(tags: ["frames": "\(frameTimes.count)"])) { _, pointers in
        blackHole(pointers.reduce(RadialState(origin: CGPoint(x: displayBounds.midX, y: displayBounds.midY))) { state, pointer in state.moving(to: pointer).state })
    } setup: {
        frameTimes.map { time in CGPoint(x: displayBounds.midX + cos(time * 32) * (42 + 28 * time), y: displayBounds.midY + sin(time * 32) * (42 + 28 * time)) }
    }
    Benchmark("StripDynamicsPolicy.spring", configuration: .init(tags: ["frames": "\(frameTimes.count)"])) { _, policy in
        blackHole(frameTimes.map { time in policy.spring(displacement: -960, velocity: 240, at: time) })
    } setup: {
        StripDynamicsPolicy(response: 0.35, dampingRatio: 0.85)
    }
    Benchmark("StripDynamicsPolicy.rubberBand", configuration: .init(tags: ["frames": "\(frameTimes.count)"])) { _, policy in
        blackHole(frameTimes.map { time in policy.rubberBand(time * 800 - 200, within: 0...1_200) })
    } setup: {
        StripDynamicsPolicy(response: 0.35, dampingRatio: 0.85)
    }
}
