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
        fileprivate let paragraphs: [Range<Int>]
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
        let paragraphs = (0..<subviews.count).chunked { _, next in !subviews[subviews.startIndex + next][FlowLineBreakKey.self] }
        let gaps = paragraphs.flatMap { paragraph in
            let views = subviews[(subviews.startIndex + paragraph.lowerBound)..<(subviews.startIndex + paragraph.upperBound)]
            let distances = views.adjacentPairs().lazy.map { first, second in max(0, spacing ?? first.spacing.distance(to: second.spacing, along: axis)) }
            return chain(distances, CollectionOfOne(CGFloat.zero))
        }
        let distances = lineSizing == .equalCells ? Array(repeating: gaps.max() ?? 0, count: gaps.count) : gaps
        return CacheData(layout: self, ideal: subviews.map { measure($0, in: .unspecified) }, gaps: distances, paragraphs: paragraphs)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize { arrange(in: proposal, subviews: subviews, cache: &cache).size }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        let arrangement = arrange(in: proposal, subviews: subviews, cache: &cache)
        let offset = leadingOffset(for: arrangement, in: bounds)
        zip(subviews, arrangement.placements).forEach { view, placement in
            view.place(at: CGPoint(x: bounds.minX + offset.x + placement.origin.x, y: bounds.minY + offset.y + placement.origin.y), proposal: placement.proposal)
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
        let (x, y) = axis.oriented(alignedPosition(in: slack) ?? 0, 0)
        return CGPoint(x: x, y: y)
    }

    private func alignedPosition(in breadth: CGFloat) -> CGFloat? {
        switch (axis, alignment.horizontal, alignment.vertical) {
        case (.horizontal, .leading, _), (.vertical, _, .top): 0
        case (.horizontal, .center, _), (.vertical, _, .center): breadth / 2
        case (.horizontal, .trailing, _), (.vertical, _, .bottom): breadth
        default: nil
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
        let (breadth, depth) = axis.oriented(proposal.width, proposal.height)
        let available = breadth ?? .infinity
        let ideal = depth.map { value in subviews.map { measure($0, in: proposed(breadth: nil, depth: value)) } } ?? cache.ideal
        let cell = lineSizing == .equalCells ? min(available, ideal.lazy.map(\.breadth).max() ?? 0) : nil
        let fitted =
            cell == nil && !available.isFinite
            ? ideal
            : zip(subviews, ideal).map { view, item in
                let breadth = cell ?? min(item.breadth, available)
                return cell == nil && breadth == item.breadth ? item : measure(view, in: proposed(breadth: breadth, depth: depth))
            }
        let equalBreadth = cell.map { target in max(target, fitted.lazy.map(\.breadth).max() ?? 0) }
        let gaps = cache.gaps
        let prefixes = zip(fitted, gaps).reductions(CGFloat.zero) { offset, item in offset + (equalBreadth ?? item.0.breadth) + item.1 }
        let lineBreadth: (Range<Int>) -> CGFloat = { indices in prefixes[indices.upperBound] - prefixes[indices.lowerBound] - gaps[indices.upperBound - 1] }
        let grows = available.isFinite && (lineSizing == .flexible || lineSizing == .justified)
        let maximum = proposed(breadth: .infinity, depth: depth)
        let lines = cache.paragraphs.flatMap { lineRanges($0, available: available, breadthOf: lineBreadth) }

        let rows = lines.map { indices -> (depth: CGFloat, ascent: CGFloat, guide: CGFloat, breadth: CGFloat, starts: ArraySlice<CGFloat>, spacing: ViewSpacing, items: ArraySlice<Measurement>) in
            let natural = lineBreadth(indices)
            let slack = available - natural
            let sizes = grows && slack > 0 ? expandedBreadths(indices, fitted: fitted, subviews: subviews, maximum: maximum, slack: slack) : [:]
            let items =
                sizes.isEmpty
                ? fitted[indices]
                : ArraySlice(
                    indices.lazy.map { index in sizes[index].map { breadth in measure(subviews[subviews.startIndex + index], in: proposed(breadth: breadth, depth: depth)) } ?? fitted[index] })
            let ascent = items.lazy.map(\.depthGuide).max() ?? 0
            let descent = items.lazy.map { item in item.depth - item.depthGuide }.max() ?? 0
            let lineGaps = gaps[indices.dropLast()]
            let used = sizes.isEmpty ? natural : items.lazy.map(\.breadth).reduce(0, +) + lineGaps.reduce(0, +)
            let extraGap = lineSizing == .justified && available.isFinite && !lineGaps.isEmpty ? max(0, (available - used) / CGFloat(lineGaps.count)) : 0
            let starts = sizes.isEmpty && extraGap == 0 ? prefixes[indices] : zip(items, lineGaps).reductions(CGFloat.zero) { offset, item in offset + item.0.breadth + item.1 + extraGap }[...]
            let origin = starts.first ?? 0
            let breadth = used + extraGap * CGFloat(lineGaps.count)
            let guides = zip(starts, items).lazy.map { start, item in item.breadthGuide.map { start - origin + $0 } }
            let guide = alignedPosition(in: breadth) ?? (axis == .horizontal ? alignment.horizontal.combineExplicit(guides) : alignment.vertical.combineExplicit(guides)) ?? 0
            let lineEdges = lineSpacing == nil && spacing == nil ? indices.reduce(.zero) { aggregate, index in aggregate.union(subviews[subviews.startIndex + index].spacing) } : ViewSpacing.zero
            return (ascent + descent, ascent, guide, breadth, starts, lineEdges, items)
        }

        let leading = rows.lazy.map(\.guide).max() ?? 0
        let trailing = rows.lazy.map { row in row.breadth - row.guide }.max() ?? 0
        let crossAxis: Axis = axis == .horizontal ? .vertical : .horizontal
        let tops = rows.adjacentPairs().reductions(CGFloat.zero) { offset, pair in
            offset + pair.0.depth + max(0, lineSpacing ?? spacing ?? pair.0.spacing.distance(to: pair.1.spacing, along: crossAxis))
        }
        let placements = zip(rows, tops).flatMap { row, top in
            let origin = row.starts.first ?? 0
            return zip(row.starts, row.items).lazy.map { start, item in
                let advance = leading - row.guide + (start - origin)
                let cross = top + row.ascent - item.depthGuide
                let (x, y) = axis.oriented(advance, cross)
                return (origin: CGPoint(x: x, y: y), proposal: item.proposal)
            }
        }
        let (width, height) = axis.oriented(leading + trailing, (tops.last ?? 0) + (rows.last?.depth ?? 0))
        return Arrangement(proposal: proposal, size: CGSize(width: width, height: height), placements: placements)
    }

    private func expandedBreadths(_ indices: Range<Int>, fitted: [Measurement], subviews: Subviews, maximum: ProposedViewSize, slack: CGFloat) -> [Int: CGFloat] {
        let flex = indices.compactMap { index -> (index: Int, capacity: CGFloat, priority: Double)? in
            let view = subviews[subviews.startIndex + index]
            let limit = view.sizeThatFits(maximum)[keyPath: breadthKey]
            let capacity = limit - fitted[index].breadth
            return capacity > 0 ? (index, min(slack, capacity), view.priority) : nil
        }.sorted { left, right in (-left.priority, left.capacity) < (-right.priority, right.capacity) }
        let groups = flex.chunked { first, second in first.priority == second.priority }
        let remaining = groups.reductions(slack) { remaining, group -> CGFloat in
            let capacity = group.reduce(CGFloat.zero) { total, item in total + item.capacity }
            return max(0, remaining - capacity)
        }
        let additions = zip(groups, remaining).lazy.flatMap { group, remaining in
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

    private func proposed(breadth: CGFloat?, depth: CGFloat?) -> ProposedViewSize {
        let (width, height) = axis.oriented(breadth, depth)
        return ProposedViewSize(width: width, height: height)
    }

    // --- [LINE_BREAKS]

    private func lineRanges(_ indices: Range<Int>, available: CGFloat, breadthOf: @escaping (Range<Int>) -> CGFloat) -> [Range<Int>] {
        let terminal = indices.upperBound
        let lineEnd: (Int) -> Int =
            switch lineBreaking {
            case _ where indices.isEmpty || !available.isFinite || breadthOf(indices) <= available: { _ in terminal }
            case .greedy: { start in ((start + 1)..<terminal).first { next in breadthOf(start..<(next + 1)) > available } ?? terminal }
            case .balanced: { [ends = balancedEnds(indices, available: available, breadthOf: breadthOf)] start in ends[terminal - start - 1] }
            }
        return sequence(first: indices.lowerBound) { start in start < terminal ? lineEnd(start) : nil }.adjacentPairs().map { start, end in start..<end }
    }

    private func balancedEnds(_ indices: Range<Int>, available: CGFloat, breadthOf: @escaping (Range<Int>) -> CGFloat) -> [Int] {
        let terminal = indices.upperBound
        return withTemporaryAllocation(of: CGFloat.self, capacity: indices.count + 1) { costs in
            costs.append(0)
            return indices.reversed().map { start in
                let lines = ((start + 1)...terminal).lazy.map { end in (end: end, breadth: breadthOf(start..<end)) }.prefix { line in line.end == start + 1 || line.breadth <= available }
                let best = lines.reduce((cost: CGFloat.infinity, end: start + 1)) { best, line in
                    let slack = max(0, available - line.breadth)
                    let cost = slack * slack + costs.span[terminal - line.end]
                    return cost < best.cost ? (cost, line.end) : best
                }
                costs.append(best.cost)
                return best.end
            }
        }
    }
}

private enum FlowLineBreakKey: LayoutValueKey { static var defaultValue: Bool { false } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func flowLineBreak(_ beginsLine: Bool = true) -> some View { layoutValue(key: FlowLineBreakKey.self, value: beginsLine) } }
