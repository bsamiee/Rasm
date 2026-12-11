internal import Color
internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Foundation
internal import Search
internal import WindowLayout

// --- [CONSTANTS] -----------------------------------------------------------------------

private let canvasBounds = CGRect(x: 0, y: 0, width: 3_840, height: 2_160)

// --- [MODELS] --------------------------------------------------------------------------

private struct SearchItem: Sendable {
    let id: Int
    let title: String
    let keywords: [String]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func makeSearchItems(count: Int) -> [SearchItem] {
    let domains = ["window", "layout", "shader", "overlay", "contrast", "motion", "desktop", "render"]
    return (0..<count).map { index in
        let domain = domains[index % domains.count]
        return SearchItem(
            id: index,
            title: "\(domain.capitalized) Action \(index)",
            keywords: [domain, "bucket-\(index % 16)"],
        )
    }
}

private func makeAxisRequests(count: Int) -> [AxisSolveRequest] {
    var prng = DeterministicPRNG(seed: 0x5CA1_0001)
    return (0..<count).map { index in
        AxisSolveRequest(
            preferred: index.isMultiple(of: 4) ? prng.nextDouble(in: 100...400) : nil,
            min: 60,
            max: prng.nextDouble(in: 240...800),
            weight: prng.nextDouble(in: 0.5...4.0),
        )
    }
}

private func makeTilingTree(leafCount: Int) -> TilingNode<Int> {
    let workspace = (1...max(1, leafCount)).reduce(TilingWorkspace<Int>()) { current, id in
        let axis: LayoutAxis = id.isMultiple(of: 2) ? .horizontal : .vertical
        let target: Int? = id > 1 ? ((id / 2) % max(1, id - 1)) + 1 : nil
        return current.inserting(id, beside: target, axis: axis, ratio: 0.5)
    }
    return workspace.root ?? .leaf(members: [1], mruOrder: [1], activeIndex: 0)
}

private func makeObstacles(count: Int) -> [CGRect] {
    var prng = DeterministicPRNG(seed: 0x5CA1_0002)
    return (0..<count).map { _ in
        let width = prng.nextDouble(in: 160...520)
        let height = prng.nextDouble(in: 120...400)
        let x = prng.nextDouble(in: 0...(canvasBounds.width - width))
        let y = prng.nextDouble(in: 0...(canvasBounds.height - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

private func makeColorPairs(count: Int) -> [(PerceptualColor, PerceptualColor)] {
    var prng = DeterministicPRNG(seed: 0x5CA1_0003)
    return (0..<count).map { _ in
        (
            PerceptualColor(oklchLightness: prng.nextDouble(in: 0.15...0.9), chroma: prng.nextDouble(in: 0.02...0.22), hue: prng.nextDouble(in: 0...360)),
            PerceptualColor(oklchLightness: prng.nextDouble(in: 0.15...0.9), chroma: prng.nextDouble(in: 0.02...0.22), hue: prng.nextDouble(in: 0...360)),
        )
    }
}

// --- [WORKLOADS]

private func measureScalingSearch(_ items: [SearchItem]) -> Digest {
    let matcher = SearchMatcher("window act", locale: Locale(identifier: "en_US_POSIX"))
    let ranked = matcher.ranked(items, limit: 25) { item in
        (title: item.title, keywords: item.keywords, subtitle: nil)
    }
    return Digest.compute { digest in
        digest.combine(ranked.count)
        for item in ranked.prefix(8) {
            digest.combine(item.id)
        }
    }
}

private func measureScalingStripAxis(_ requests: [AxisSolveRequest]) -> Digest {
    let spans = StripAxisSolver.solve(requests, availableSpace: canvasBounds.width, gap: 4, isTabbed: false)
    return Digest.compute { digest in
        digest.combine(spans.count)
        for span in spans.prefix(16) {
            digest.combine(span)
        }
    }
}

private func measureScalingTiling(_ root: TilingNode<Int>) -> Digest {
    let frames = root.resolveFrames(in: canvasBounds, gap: 6)
    return Digest.compute { digest in
        digest.combine(frames.count)
        for id in frames.keys.sorted().prefix(16) {
            if let rect = frames[id] {
                digest.combine(rect)
            }
        }
    }
}

private func measureScalingFill(_ obstacles: [CGRect]) -> Digest {
    let resolved = WindowPlacement.resolve(.fill(avoiding: obstacles), in: canvasBounds)
    return Digest.compute { digest in
        digest.combine(resolved != nil)
        if let rect = resolved?.frame {
            digest.combine(rect)
        }
    }
}

private func measureScalingDeltaE(_ pairs: [(PerceptualColor, PerceptualColor)]) -> Digest {
    Digest.compute { digest in
        for (lhs, rhs) in pairs {
            digest.combine(lhs.deltaE(to: rhs, method: .cie2000))
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    registerScaling(
        "Scaling/SearchMatcherRanked",
        sizes: ScalingSchedule.linear,
        profile: .alloc,
        maxIterations: 200,
        build: makeSearchItems,
        measure: measureScalingSearch,
    )
    registerScaling(
        "Scaling/StripAxisSolver",
        sizes: [16, 64, 256, 1_024],
        profile: .alloc,
        maxIterations: 200,
        build: makeAxisRequests,
        measure: measureScalingStripAxis,
    )
    registerScaling(
        "Scaling/TilingNodeResolveFrames",
        sizes: [8, 16, 32, 64, 128],
        profile: .alloc,
        maxIterations: 200,
        build: makeTilingTree,
        measure: measureScalingTiling,
    )
    registerScaling(
        "Scaling/WindowPlacementFill",
        sizes: ScalingSchedule.quadratic,
        profile: .alloc,
        maxIterations: 200,
        build: makeObstacles,
        measure: measureScalingFill,
    )
    registerScaling(
        "Scaling/PerceptualColorDeltaE2000",
        sizes: ScalingSchedule.linear,
        profile: .cpu,
        maxIterations: 200,
        build: makeColorPairs,
        measure: measureScalingDeltaE,
    )
}
