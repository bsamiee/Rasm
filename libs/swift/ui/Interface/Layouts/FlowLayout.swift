internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FlowLineBreaking: Hashable, Sendable {
    case greedy
    case balanced
}

public enum FlowLineSizing: Hashable, Sendable {
    case natural
    case flexible
    case justified
    case equalCells
}

private enum FlowLineBreakKey: LayoutValueKey { static var defaultValue: Bool { false } }

// --- [MODELS] --------------------------------------------------------------------------

private struct FlowMeasurement: Sendable {
    let breadth: CGFloat
    let depth: CGFloat
    let breadthGuide: CGFloat?
    let depthGuide: CGFloat
    let proposal: ProposedViewSize
}

private struct FlowPlacement: Sendable {
    let origin: CGPoint
    let proposal: ProposedViewSize
}

private struct FlowArrangement: Sendable {
    let proposal: ProposedViewSize
    let size: CGSize
    let placements: [FlowPlacement]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func flowLineBreak(_ beginsLine: Bool = true) -> some View { layoutValue(key: FlowLineBreakKey.self, value: beginsLine) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FlowLayout: Layout, Equatable {
    // --- [CACHE]

    public struct CacheData: Sendable {
        fileprivate let layout: FlowLayout
        fileprivate let ideal: [FlowMeasurement]
        fileprivate let gaps: [CGFloat]
        fileprivate let breaks: [Int]
        fileprivate var arrangement: FlowArrangement?
    }

    // --- [CONFIGURATION]

    public let horizontalAlignment: HorizontalAlignment
    public let verticalAlignment: VerticalAlignment
    public let spacing: CGFloat?
    public let lineSpacing: CGFloat?
    public let lineBreaking: FlowLineBreaking
    public let lineSizing: FlowLineSizing

    private let axis: Axis

    public static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .horizontal
        return properties
    }

    public init(
        horizontalAlignment: HorizontalAlignment = .leading, verticalAlignment: VerticalAlignment = .center, spacing: CGFloat? = nil, lineSpacing: CGFloat? = nil,
        lineBreaking: FlowLineBreaking = .greedy, lineSizing: FlowLineSizing = .natural
    ) {
        self.init(
            axis: .horizontal, horizontalAlignment: horizontalAlignment, verticalAlignment: verticalAlignment, spacing: spacing, lineSpacing: lineSpacing, lineBreaking: lineBreaking,
            lineSizing: lineSizing)
    }

    private init(
        axis: Axis, horizontalAlignment: HorizontalAlignment, verticalAlignment: VerticalAlignment, spacing: CGFloat?, lineSpacing: CGFloat?, lineBreaking: FlowLineBreaking, lineSizing: FlowLineSizing
    ) {
        self.axis = axis
        self.horizontalAlignment = horizontalAlignment
        self.verticalAlignment = verticalAlignment
        self.spacing = spacing.flatMap { value in value.isFinite ? max(0, value) : nil }
        self.lineSpacing = lineSpacing.flatMap { value in value.isFinite ? max(0, value) : nil }
        self.lineBreaking = lineBreaking
        self.lineSizing = lineSizing
    }

    // --- [LAYOUT]

    public func makeCache(subviews: Subviews) -> CacheData {
        CacheData(
            layout: self, ideal: subviews.map { measure($0, in: .unspecified) },
            gaps: subviews.adjacentPairs().map { first, second in max(0, spacing ?? first.spacing.distance(to: second.spacing, along: axis)) },
            breaks: subviews.indices.dropFirst().filter { subviews[$0][FlowLineBreakKey.self] })
    }

    public func updateCache(_ cache: inout CacheData, subviews: Subviews) { cache = makeCache(subviews: subviews) }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize { arrange(in: proposal, subviews: subviews, cache: &cache).size }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        let arrangement = arrange(in: proposal, subviews: subviews, cache: &cache)
        let offset = leadingOffset(for: arrangement, in: bounds)
        zip(subviews, arrangement.placements).forEach { view, placement in
            view.place(at: CGPoint(x: bounds.minX + offset.x + placement.origin.x, y: bounds.minY + offset.y + placement.origin.y), anchor: .topLeading, proposal: placement.proposal)
        }
    }

    public func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGFloat? {
        guide.combineExplicit(guidePositions(in: bounds, proposal: proposal, subviews: subviews, cache: &cache, along: \.x) { $0[explicit: guide] })
    }

    public func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGFloat? {
        guide.combineExplicit(guidePositions(in: bounds, proposal: proposal, subviews: subviews, cache: &cache, along: \.y) { $0[explicit: guide] })
    }

    private func guidePositions(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData, along coordinate: @escaping (CGPoint) -> CGFloat, _ read: @escaping (ViewDimensions) -> CGFloat?
    ) -> some Sequence<CGFloat?> {
        let arrangement = arrange(in: proposal, subviews: subviews, cache: &cache)
        let offset = coordinate(leadingOffset(for: arrangement, in: bounds))
        return zip(subviews, arrangement.placements).lazy.map { view, placement in read(view.dimensions(in: placement.proposal)).map { offset + coordinate(placement.origin) + $0 } }
    }

    // --- [MEASUREMENT]

    private var breadthKey: KeyPath<CGSize, CGFloat> { axis == .horizontal ? \.width : \.height }

    private func proposed(breadth: CGFloat?, depth: CGFloat?) -> ProposedViewSize {
        axis == .horizontal ? ProposedViewSize(width: breadth, height: depth) : ProposedViewSize(width: depth, height: breadth)
    }

    private func measure(_ view: LayoutSubview, in proposal: ProposedViewSize) -> FlowMeasurement {
        let dimensions = view.dimensions(in: proposal)
        return switch axis {
        case .horizontal:
            FlowMeasurement(breadth: dimensions.width, depth: dimensions.height, breadthGuide: dimensions[explicit: horizontalAlignment], depthGuide: dimensions[verticalAlignment], proposal: proposal)
        case .vertical:
            FlowMeasurement(breadth: dimensions.height, depth: dimensions.width, breadthGuide: dimensions[explicit: verticalAlignment], depthGuide: dimensions[horizontalAlignment], proposal: proposal)
        }
    }

    private func leadingOffset(for arrangement: FlowArrangement, in bounds: CGRect) -> CGPoint {
        let slack = max(0, bounds.size[keyPath: breadthKey] - arrangement.size[keyPath: breadthKey])
        return switch (axis, horizontalAlignment, verticalAlignment) {
        case (.horizontal, .center, _): CGPoint(x: slack / 2, y: 0)
        case (.horizontal, .trailing, _): CGPoint(x: slack, y: 0)
        case (.vertical, _, .center): CGPoint(x: 0, y: slack / 2)
        case (.vertical, _, .bottom): CGPoint(x: 0, y: slack)
        default: .zero
        }
    }

    private func arrange(in proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> FlowArrangement {
        let normalized = ProposedViewSize(
            width: proposal.width.flatMap { value in value.isFinite ? max(0, value) : nil }, height: proposal.height.flatMap { value in value.isFinite ? max(0, value) : nil })
        switch (cache.layout == self, cache.ideal.count == subviews.count) {
        case (true, true): break
        default: cache = makeCache(subviews: subviews)
        }
        let arrangement = cache.arrangement.flatMap { previous in previous.proposal == normalized ? previous : nil } ?? flow(in: normalized, subviews: subviews, cache: cache)
        cache.arrangement = arrangement
        return arrangement
    }

    // --- [PLACEMENT]

    private func flow(in proposal: ProposedViewSize, subviews: Subviews, cache: CacheData) -> FlowArrangement {
        let available = (axis == .horizontal ? proposal.width : proposal.height) ?? .infinity
        let depth = axis == .horizontal ? proposal.height : proposal.width
        let ideal = depth.map { value in subviews.map { measure($0, in: proposed(breadth: nil, depth: value)) } } ?? cache.ideal
        let cell = lineSizing == .equalCells ? min(available, ideal.map(\.breadth).max() ?? 0) : nil
        let fitted = zip(subviews, ideal).map { view, item in
            let breadth = cell ?? min(item.breadth, available)
            return cell == nil && breadth == item.breadth ? item : measure(view, in: proposed(breadth: breadth, depth: depth))
        }
        let equalBreadth = cell.map { target in max(target, fitted.lazy.map(\.breadth).max() ?? 0) }
        let breadths = fitted.map { item in max(item.breadth, equalBreadth ?? 0) }
        let equalGap = cell.flatMap { _ in
            let separatingBreaks = Set(cache.breaks)
            return cache.gaps.indexed().lazy.filter { index, _ in !separatingBreaks.contains(index + 1) }.map(\.element).max()
        }
        let gaps = (equalGap.map { gap in Array(repeating: gap, count: cache.gaps.count) } ?? cache.gaps) + [0]
        let prefixes = zip(breadths, gaps).reductions(CGFloat.zero) { offset, item in offset + item.0 + item.1 }
        let lineBreadth: (Range<Int>) -> CGFloat = { indices in prefixes[indices.upperBound] - prefixes[indices.lowerBound] - gaps[indices.upperBound - 1] }
        let grows = available.isFinite && (lineSizing == .flexible || lineSizing == .justified)
        let maximum = proposed(breadth: .infinity, depth: depth)
        let lines = ([0] + cache.breaks + [fitted.count]).adjacentPairs().flatMap { start, end in lineRanges(start..<end, available: available, breadthOf: lineBreadth) }

        let rows = lines.map { indices -> (depth: CGFloat, ascent: CGFloat, guide: CGFloat, breadth: CGFloat, starts: [CGFloat], spacing: ViewSpacing, items: [FlowMeasurement]) in
            let slack = available - lineBreadth(indices)
            let sizes = grows && slack > 0 ? expandedBreadths(indices, fitted: fitted, subviews: subviews, maximum: maximum, slack: slack) : [:]
            let items = indices.map { index in sizes[index].map { breadth in measure(subviews[index], in: proposed(breadth: breadth, depth: depth)) } ?? fitted[index] }
            let ascent = items.lazy.map(\.depthGuide).max() ?? 0
            let descent = items.lazy.map { item in item.depth - item.depthGuide }.max() ?? 0
            let actual = items.map { item in max(item.breadth, equalBreadth ?? 0) }
            let lineGaps = gaps[indices.dropLast()]
            let used = actual.reduce(0, +) + lineGaps.reduce(0, +)
            let extraGap = lineSizing == .justified && available.isFinite && indices.count > 1 ? max(0, (available - used) / CGFloat(indices.count - 1)) : 0
            let starts = zip(actual, lineGaps).reductions(CGFloat.zero) { offset, item in offset + item.0 + item.1 + extraGap }
            let breadth = used + extraGap * CGFloat(indices.count - 1)
            let guide: CGFloat =
                switch (axis, horizontalAlignment, verticalAlignment) {
                case (.horizontal, .leading, _), (.vertical, _, .top): 0
                case (.horizontal, .center, _), (.vertical, _, .center): breadth / 2
                case (.horizontal, .trailing, _), (.vertical, _, .bottom): breadth
                case (.horizontal, _, _): horizontalAlignment.combineExplicit(zip(starts, items).lazy.map { start, item in item.breadthGuide.map { start + $0 } }) ?? 0
                case (.vertical, _, _): verticalAlignment.combineExplicit(zip(starts, items).lazy.map { start, item in item.breadthGuide.map { start + $0 } }) ?? 0
                }
            let lineEdges = lineSpacing == nil && spacing == nil ? indices.reduce(.zero) { aggregate, index in aggregate.union(subviews[index].spacing) } : ViewSpacing.zero
            return (ascent + descent, ascent, guide, breadth, starts, lineEdges, items)
        }

        let leading = rows.lazy.map(\.guide).max() ?? 0
        let trailing = rows.lazy.map { row in row.breadth - row.guide }.max() ?? 0
        let crossAxis: Axis = axis == .horizontal ? .vertical : .horizontal
        let crossGaps = rows.adjacentPairs().map { first, second in max(0, lineSpacing ?? spacing ?? first.spacing.distance(to: second.spacing, along: crossAxis)) }
        let tops = zip(rows, crossGaps + [0]).reductions(CGFloat.zero) { offset, row in offset + row.0.depth + row.1 }
        let placements = zip(rows, tops).flatMap { row, top in
            zip(row.starts, row.items).map { start, item in
                let advance = leading - row.guide + start
                let cross = top + row.ascent - item.depthGuide
                let origin = axis == .horizontal ? CGPoint(x: advance, y: cross) : CGPoint(x: cross, y: advance)
                return FlowPlacement(origin: origin, proposal: item.proposal)
            }
        }
        let crossExtent = tops.last ?? 0
        let size = axis == .horizontal ? CGSize(width: leading + trailing, height: crossExtent) : CGSize(width: crossExtent, height: leading + trailing)
        return FlowArrangement(proposal: proposal, size: size, placements: placements)
    }

    private func expandedBreadths(_ indices: Range<Int>, fitted: [FlowMeasurement], subviews: Subviews, maximum: ProposedViewSize, slack: CGFloat) -> [Int: CGFloat] {
        let flex = indices.compactMap { index -> (index: Int, capacity: CGFloat, priority: Double)? in
            let limit = subviews[index].sizeThatFits(maximum)[keyPath: breadthKey]
            let capacity = min(slack, limit - fitted[index].breadth)
            return limit > fitted[index].breadth ? (index, capacity, subviews[index].priority) : nil
        }.sorted { left, right in left.priority > right.priority }
        let groups = flex.chunked(on: \.priority).map(\.1)
        let remaining = groups.reductions(slack) { remaining, group -> CGFloat in
            let capacity = group.reduce(CGFloat.zero) { total, item in total + item.capacity }
            return max(0, remaining - capacity)
        }
        let additions = zip(groups, remaining).flatMap { group, remaining in
            let ascending = group.sorted { lhs, rhs in lhs.capacity < rhs.capacity }
            let free = ascending.reductions(remaining) { remainder, item in max(0, remainder - item.capacity) }
            let shares = zip(ascending.indices, free).map { index, unlocked in unlocked / CGFloat(ascending.count - index) }
            let share = shares.max() ?? 0
            return ascending.compactMap { item -> (Int, CGFloat)? in
                let addition = min(item.capacity, share)
                return addition > 0 ? (item.index, fitted[item.index].breadth + addition) : nil
            }
        }
        return Dictionary(uniqueKeysWithValues: additions)
    }

    // --- [LINE_BREAKS]

    private func lineRanges(_ indices: Range<Int>, available: CGFloat, breadthOf: @escaping (Range<Int>) -> CGFloat) -> [Range<Int>] {
        switch (indices.isEmpty, available.isFinite, lineBreaking) {
        case (true, _, _): []
        case (false, false, _): [indices]
        case (false, true, _) where breadthOf(indices) <= available: [indices]
        case (false, true, .greedy):
            Array(
                sequence(state: indices.lowerBound) { start -> Range<Int>? in
                    let line = (start..<indices.upperBound).first.map { first in
                        let outside = ((first + 2)..<(indices.upperBound + 1)).first { end in breadthOf(first..<end) > available }
                        return first..<(outside.map { $0 - 1 } ?? indices.upperBound)
                    }
                    start = line?.upperBound ?? indices.upperBound
                    return line
                })
        case (false, true, .balanced): balancedLines(indices, available: available, breadthOf: breadthOf)
        }
    }

    private func balancedLines(_ indices: Range<Int>, available: CGFloat, breadthOf: @escaping (Range<Int>) -> CGFloat) -> [Range<Int>] {
        let terminal = indices.upperBound
        let choices = indices.reversed().reduce(into: Array(repeating: (cost: CGFloat.zero, end: terminal), count: indices.count + 1)) { choices, start in
            let next = ((start + 1)...terminal).lazy.map { end in (end, breadthOf(start..<end)) }.prefix { end, breadth in end == start + 1 || breadth <= available }
            choices[start - indices.lowerBound] = next.reduce((cost: .infinity, end: start + 1)) { best, candidate in
                let (end, breadth) = candidate
                let slack = max(0, available - breadth)
                let cost = slack * slack * (end == terminal ? 0.05 : 1) + choices[end - indices.lowerBound].cost
                return cost < best.cost ? (cost, end) : best
            }
        }
        return Array(
            sequence(state: indices.lowerBound) { start -> Range<Int>? in
                let line = (start..<terminal).first.map { $0..<choices[$0 - indices.lowerBound].end }
                start = line?.upperBound ?? terminal
                return line
            })
    }

    // --- [VERTICAL]

    public struct Vertical: Layout {
        private let flow: FlowLayout

        public static var layoutProperties: LayoutProperties {
            var properties = LayoutProperties()
            properties.stackOrientation = .vertical
            return properties
        }

        public init(
            horizontalAlignment: HorizontalAlignment = .center, verticalAlignment: VerticalAlignment = .top, spacing: CGFloat? = nil, lineSpacing: CGFloat? = nil,
            lineBreaking: FlowLineBreaking = .greedy, lineSizing: FlowLineSizing = .natural
        ) {
            flow = FlowLayout(
                axis: .vertical, horizontalAlignment: horizontalAlignment, verticalAlignment: verticalAlignment, spacing: spacing, lineSpacing: lineSpacing, lineBreaking: lineBreaking,
                lineSizing: lineSizing)
        }

        public func makeCache(subviews: Subviews) -> CacheData { flow.makeCache(subviews: subviews) }

        public func updateCache(_ cache: inout CacheData, subviews: Subviews) { flow.updateCache(&cache, subviews: subviews) }

        public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize { flow.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache) }

        public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
            flow.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
        }

        public func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGFloat? {
            flow.explicitAlignment(of: guide, in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
        }

        public func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGFloat? {
            flow.explicitAlignment(of: guide, in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
        }
    }
}
