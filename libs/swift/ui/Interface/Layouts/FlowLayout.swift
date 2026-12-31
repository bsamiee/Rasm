internal import Algorithms
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FlowLayout: Layout, Equatable {
    public enum LineBreaking: Hashable, Sendable {
        case greedy
        case balanced
    }

    public enum LineSizing: Hashable, Sendable {
        case natural
        case flexible
        case justified
        case equalCells
    }

    fileprivate struct Measurement: Sendable {
        let breadth: CGFloat
        let depth: CGFloat
        let breadthGuide: CGFloat?
        let depthGuide: CGFloat
        let proposal: ProposedViewSize
    }

    fileprivate struct Arrangement: Sendable {
        let proposal: ProposedViewSize
        let size: CGSize
        let placements: [(origin: CGPoint, proposal: ProposedViewSize)]
    }

    public struct CacheData: Sendable {
        fileprivate let layout: FlowLayout
        fileprivate let ideal: [Measurement]
        fileprivate let gaps: [CGFloat]
        fileprivate let breaks: [Int]
        fileprivate var arrangement: Arrangement?
    }

    public var axis: Axis = .horizontal
    public var horizontalAlignment: HorizontalAlignment? = nil
    public var verticalAlignment: VerticalAlignment? = nil
    public var spacing: CGFloat? = nil
    public var lineSpacing: CGFloat? = nil
    public var lineBreaking: LineBreaking = .greedy
    public var lineSizing: LineSizing = .natural

    private var breadthKey: KeyPath<CGSize, CGFloat> { axis == .horizontal ? \.width : \.height }

    private var alignment: Alignment {
        switch axis {
        case .horizontal: Alignment(horizontal: horizontalAlignment ?? .leading, vertical: verticalAlignment ?? .center)
        case .vertical: Alignment(horizontal: horizontalAlignment ?? .center, vertical: verticalAlignment ?? .top)
        }
    }

    // --- [LAYOUT]

    public func makeCache(subviews: Subviews) -> CacheData {
        CacheData(
            layout: self, ideal: subviews.map { measure($0, in: .unspecified) },
            gaps: subviews.adjacentPairs().map { first, second in max(0, spacing ?? first.spacing.distance(to: second.spacing, along: axis)) },
            breaks: subviews.indices.dropFirst().filter { subviews[$0][FlowLineBreakKey.self] })
    }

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

    private func leadingOffset(for arrangement: Arrangement, in bounds: CGRect) -> CGPoint {
        let slack = max(0, bounds.size[keyPath: breadthKey] - arrangement.size[keyPath: breadthKey])
        return switch (axis, alignment.horizontal, alignment.vertical) {
        case (.horizontal, .center, _): CGPoint(x: slack / 2, y: 0)
        case (.horizontal, .trailing, _): CGPoint(x: slack, y: 0)
        case (.vertical, _, .center): CGPoint(x: 0, y: slack / 2)
        case (.vertical, _, .bottom): CGPoint(x: 0, y: slack)
        default: .zero
        }
    }

    // --- [ARRANGEMENT]

    private func arrange(in proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> Arrangement {
        func limited(_ length: CGFloat?) -> CGFloat? { length.flatMap { length in length.isFinite ? max(0, length) : nil } }
        let normalized = ProposedViewSize(width: limited(proposal.width), height: limited(proposal.height))
        cache = cache.layout == self && cache.ideal.count == subviews.count ? cache : makeCache(subviews: subviews)
        let arrangement = cache.arrangement.flatMap { previous in previous.proposal == normalized ? previous : nil } ?? flow(in: normalized, subviews: subviews, cache: cache)
        cache.arrangement = arrangement
        return arrangement
    }

    private func flow(in proposal: ProposedViewSize, subviews: Subviews, cache: CacheData) -> Arrangement {
        let (breadth, depth) = oriented(proposal.width, proposal.height)
        let available = breadth ?? .infinity
        let ideal = depth.map { value in subviews.map { measure($0, in: proposed(breadth: nil, depth: value)) } } ?? cache.ideal
        let cell = lineSizing == .equalCells ? min(available, ideal.lazy.map(\.breadth).max() ?? 0) : nil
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

        let rows = lines.map { indices -> (depth: CGFloat, ascent: CGFloat, guide: CGFloat, breadth: CGFloat, starts: [CGFloat], spacing: ViewSpacing, items: [Measurement]) in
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
                switch (axis, alignment.horizontal, alignment.vertical) {
                case (.horizontal, .leading, _), (.vertical, _, .top): 0
                case (.horizontal, .center, _), (.vertical, _, .center): breadth / 2
                case (.horizontal, .trailing, _), (.vertical, _, .bottom): breadth
                case (.horizontal, _, _): alignment.horizontal.combineExplicit(zip(starts, items).lazy.map { start, item in item.breadthGuide.map { start + $0 } }) ?? 0
                case (.vertical, _, _): alignment.vertical.combineExplicit(zip(starts, items).lazy.map { start, item in item.breadthGuide.map { start + $0 } }) ?? 0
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
                let (x, y) = oriented(advance, cross)
                return (origin: CGPoint(x: x, y: y), proposal: item.proposal)
            }
        }
        let (width, height) = oriented(leading + trailing, tops.last ?? 0)
        return Arrangement(proposal: proposal, size: CGSize(width: width, height: height), placements: placements)
    }

    private func expandedBreadths(_ indices: Range<Int>, fitted: [Measurement], subviews: Subviews, maximum: ProposedViewSize, slack: CGFloat) -> [Int: CGFloat] {
        let flex = indices.compactMap { index -> (index: Int, capacity: CGFloat, priority: Double)? in
            let limit = subviews[index].sizeThatFits(maximum)[keyPath: breadthKey]
            let capacity = min(slack, limit - fitted[index].breadth)
            return limit > fitted[index].breadth ? (index, capacity, subviews[index].priority) : nil
        }.sorted { left, right in (-left.priority, left.capacity) < (-right.priority, right.capacity) }
        let groups = flex.chunked(on: \.priority).map(\.1)
        let remaining = groups.reductions(slack) { remaining, group -> CGFloat in
            let capacity = group.reduce(CGFloat.zero) { total, item in total + item.capacity }
            return max(0, remaining - capacity)
        }
        let additions = zip(groups, remaining).flatMap { group, remaining in
            let free = group.lazy.reductions(remaining) { remainder, item in max(0, remainder - item.capacity) }
            let share = zip((1...group.count).reversed(), free).lazy.map { count, unlocked in unlocked / CGFloat(count) }.max() ?? 0
            return group.compactMap { item -> (Int, CGFloat)? in
                let addition = min(item.capacity, share)
                return addition > 0 ? (item.index, fitted[item.index].breadth + addition) : nil
            }
        }
        return Dictionary(uniqueKeysWithValues: additions)
    }

    private func measure(_ view: LayoutSubview, in proposal: ProposedViewSize) -> Measurement {
        let dimensions = view.dimensions(in: proposal)
        return switch axis {
        case .horizontal:
            Measurement(breadth: dimensions.width, depth: dimensions.height, breadthGuide: dimensions[explicit: alignment.horizontal], depthGuide: dimensions[alignment.vertical], proposal: proposal)
        case .vertical:
            Measurement(breadth: dimensions.height, depth: dimensions.width, breadthGuide: dimensions[explicit: alignment.vertical], depthGuide: dimensions[alignment.horizontal], proposal: proposal)
        }
    }

    private func oriented<Length>(_ breadth: Length, _ depth: Length) -> (Length, Length) { axis == .horizontal ? (breadth, depth) : (depth, breadth) }

    private func proposed(breadth: CGFloat?, depth: CGFloat?) -> ProposedViewSize {
        let (width, height) = oriented(breadth, depth)
        return ProposedViewSize(width: width, height: height)
    }

    // --- [LINE_BREAKS]

    private func lineRanges(_ indices: Range<Int>, available: CGFloat, breadthOf: @escaping (Range<Int>) -> CGFloat) -> [Range<Int>] {
        let terminal = indices.upperBound
        let isWhole = indices.isEmpty || !available.isFinite || breadthOf(indices) <= available
        let lineEnd: (Int) -> Int =
            switch (lineBreaking, isWhole) {
            case (_, true): { _ in terminal }
            case (.greedy, false): { start in ((start + 1)..<terminal).first { next in breadthOf(start..<(next + 1)) > available } ?? terminal }
            case (.balanced, false): { [ends = balancedEnds(indices, available: available, breadthOf: breadthOf)] start in ends[start - indices.lowerBound] }
            }
        return sequence(first: indices.lowerBound) { start in start < terminal ? lineEnd(start) : nil }.adjacentPairs().map { start, end in start..<end }
    }

    private func balancedEnds(_ indices: Range<Int>, available: CGFloat, breadthOf: @escaping (Range<Int>) -> CGFloat) -> [Int] {
        let terminal = indices.upperBound
        let choices = indices.reversed().reduce(into: Array(repeating: (cost: CGFloat.zero, end: terminal), count: indices.count + 1)) { choices, start in
            let lines = ((start + 1)...terminal).lazy.map { end in (end: end, breadth: breadthOf(start..<end)) }.prefix { line in line.end == start + 1 || line.breadth <= available }
            choices[start - indices.lowerBound] = lines.reduce((cost: .infinity, end: start + 1)) { best, line in
                let slack = max(0, available - line.breadth)
                let cost = slack * slack + choices[line.end - indices.lowerBound].cost
                return cost < best.cost ? (cost, line.end) : best
            }
        }
        return choices.map(\.end)
    }
}

private enum FlowLineBreakKey: LayoutValueKey { static var defaultValue: Bool { false } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func flowLineBreak(_ beginsLine: Bool = true) -> some View { layoutValue(key: FlowLineBreakKey.self, value: beginsLine) } }
