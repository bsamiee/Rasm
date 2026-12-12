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
        return SearchItem(id: index, title: "\(domain.capitalized) Action \(index)", keywords: [domain, "bucket-\(index % 16)"])
    }
}

private func makeAxisRequests(count: Int) -> [AxisSolveRequest] {
    var prng = DeterministicPRNG(seed: 0x5CA1_0001)
    return (0..<count).map { index in
        AxisSolveRequest(
            preferred: index.isMultiple(of: 4) ? Double.random(in: 100...400, using: &prng) : nil, min: 60, max: Double.random(in: 240...800, using: &prng),
            weight: Double.random(in: 0.5...4.0, using: &prng))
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
        let width = CGFloat.random(in: 160...520, using: &prng)
        let height = CGFloat.random(in: 120...400, using: &prng)
        let x = CGFloat.random(in: 0...(canvasBounds.width - width), using: &prng)
        let y = CGFloat.random(in: 0...(canvasBounds.height - height), using: &prng)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

private func makeColorPairs(count: Int) -> [(PerceptualColor, PerceptualColor)] {
    var prng = DeterministicPRNG(seed: 0x5CA1_0003)
    return (0..<count).map { _ in
        (
            PerceptualColor(oklchLightness: Double.random(in: 0.15...0.9, using: &prng), chroma: Double.random(in: 0.02...0.22, using: &prng), hue: Double.random(in: 0...360, using: &prng)),
            PerceptualColor(oklchLightness: Double.random(in: 0.15...0.9, using: &prng), chroma: Double.random(in: 0.02...0.22, using: &prng), hue: Double.random(in: 0...360, using: &prng))
        )
    }
}

// --- [WORKLOADS]

private func measureScalingSearch(_ items: [SearchItem]) -> Int {
    let matcher = SearchMatcher("window act", locale: Locale(identifier: "en_US_POSIX"))
    let ranked = matcher.ranked(items, limit: 25) { item in (title: item.title, keywords: item.keywords, subtitle: nil) }
    var digest = Hasher()
    digest.combine(ranked.count)
    for item in ranked.prefix(8) { digest.combine(item.id) }
    return digest.finalize()
}

private func measureScalingStripAxis(_ requests: [AxisSolveRequest]) -> Int {
    let spans = StripAxisSolver.solve(requests, availableSpace: canvasBounds.width, gap: 4, isTabbed: false)
    var digest = Hasher()
    digest.combine(spans.count)
    for span in spans.prefix(16) { digest.combine(span) }
    return digest.finalize()
}

private func measureScalingTiling(_ root: TilingNode<Int>) -> Int {
    let frames = root.resolveFrames(in: canvasBounds, gap: 6)
    var digest = Hasher()
    digest.combine(frames.count)
    for id in frames.keys.sorted().prefix(16) { if let rect = frames[id] { digest.combine(rect) } }
    return digest.finalize()
}

private func measureScalingFill(_ obstacles: [CGRect]) -> Int {
    let resolved = WindowPlacement.resolve(.fill(avoiding: obstacles), in: canvasBounds)
    var digest = Hasher()
    digest.combine(resolved != nil)
    if let rect = resolved?.frame { digest.combine(rect) }
    return digest.finalize()
}

private func measureScalingDeltaE(_ pairs: [(PerceptualColor, PerceptualColor)]) -> Int {
    var digest = Hasher()
    for (lhs, rhs) in pairs { digest.combine(lhs.deltaE(to: rhs, method: .cie2000)) }
    return digest.finalize()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    register("Scaling/SearchMatcherRanked", over: .linear, profile: .alloc, maxIterations: 200, build: makeSearchItems) { fixture, _ in measureScalingSearch(fixture) }
    register("Scaling/StripAxisSolver", over: .sizes([16, 64, 256, 1_024]), profile: .alloc, maxIterations: 200, build: makeAxisRequests) { fixture, _ in measureScalingStripAxis(fixture) }
    register("Scaling/TilingNodeResolveFrames", over: .sizes([8, 16, 32, 64, 128]), profile: .alloc, maxIterations: 200, build: makeTilingTree) { fixture, _ in measureScalingTiling(fixture) }
    register("Scaling/WindowPlacementFill", over: .quadratic, profile: .alloc, maxIterations: 200, build: makeObstacles) { fixture, _ in measureScalingFill(fixture) }
    register("Scaling/PerceptualColorDeltaE2000", over: .linear, profile: .cpu, maxIterations: 200, build: makeColorPairs) { fixture, _ in measureScalingDeltaE(fixture) }
}
