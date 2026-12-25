internal import CoreGraphics
internal import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum NotchSlot: Hashable, CaseIterable, Sendable {
    case leading
    case trailing
    case body
    case before
    case after
    case below
}

public enum NotchStage: Hashable, Sendable {
    case closed
    case peeking
    case open
}

enum NotchArrangement: Equatable, Sendable {
    case split
    case gathered(HorizontalEdge)
    case folded

    init(left: CGFloat, right: CGFloat, leftRoom: CGFloat, rightRoom: CGFloat) {
        self =
            switch (left <= leftRoom && right <= rightRoom, left + right <= rightRoom, left + right <= leftRoom) {
            case (true, _, _): .split
            case (false, true, _): .gathered(.trailing)
            case (false, false, true): .gathered(.leading)
            case (false, false, false): .folded
            }
    }
}

struct NotchScene: Equatable, Sendable {
    var geometry = NotchGeometry()
    var sizes: [NotchSlot: CGSize] = [:]
    var peek: CGSize?
    var openSize: CGSize?
    var bleed: CGFloat = 0
    var style = SurfaceStyle.Notch()
    var spacing: CGFloat = 8
    var isRightToLeft = false

    var barHeight: CGFloat { max(geometry.notchHeight, geometry.menuBarHeight).rounded(.up) }
    var flare: CGFloat { geometry.hasHardwareNotch ? max(0, -style.concaveTopCornerRadius) : 0 }
    var isFolded: Bool { arrangement == .folded }

    // --- [STRIP]

    private var margin: CGFloat { max(flare, spacing) }

    private func width(of slot: NotchSlot) -> CGFloat { sizes[slot].map { $0.width > 0 ? $0.width + spacing : 0 } ?? 0 }

    private var widths: (left: CGFloat, right: CGFloat) {
        let (leading, trailing) = (width(of: .leading), width(of: .trailing))
        return isRightToLeft ? (trailing, leading) : (leading, trailing)
    }

    private var rooms: (left: CGFloat, right: CGFloat) { geometry.hasHardwareNotch ? (max(0, geometry.leftWingWidth - margin), max(0, geometry.rightWingWidth - margin)) : (.infinity, .infinity) }

    private var housing: (start: CGFloat, end: CGFloat) {
        let center = geometry.notchCenterX + (geometry.hasHardwareNotch ? 0 : (widths.left - widths.right) * 0.5)
        return (center - geometry.notchWidth * 0.5, center + geometry.notchWidth * 0.5)
    }

    private var arrangement: NotchArrangement { NotchArrangement(left: widths.left, right: widths.right, leftRoom: rooms.left, rightRoom: rooms.right) }

    func span(of slot: NotchSlot) -> (minX: CGFloat, width: CGFloat) {
        let ((left, right), (start, end)) = (widths, housing)
        let isLeft = (slot == .leading) != isRightToLeft
        let (minX, width) =
            switch (arrangement, isLeft) {
            case (.split, true), (.folded, true): (start - min(left, rooms.left), min(left, rooms.left))
            case (.split, false), (.folded, false): (end + spacing, min(right, rooms.right))
            case (.gathered(.leading), true): (start - right - left, left)
            case (.gathered(.leading), false): (start - right, right)
            case (.gathered(.trailing), true): (end + spacing, left)
            case (.gathered(.trailing), false): (end + spacing + left, right)
            }
        return (minX, max(0, width - spacing))
    }

    private var strip: (minX: CGFloat, maxX: CGFloat)? {
        let spans = [NotchSlot.leading, .trailing].filter { width(of: $0) > 0 }.map(span)
        return spans.isEmpty ? nil : (min(housing.start, spans.map(\.minX).min() ?? .infinity) - margin, max(housing.end, spans.map { $0.minX + $0.width }.max() ?? -.infinity) + margin)
    }

    // --- [FRAMES]

    func frame(in stage: NotchStage) -> CGRect {
        let closed = (isFolded ? nil : strip).map { geometry.hanging(from: $0.minX, to: $0.maxX, height: barHeight) } ?? geometry.collapsedFrame()
        switch stage {
        case .closed: return closed
        case .peeking:
            let half = max(closed.width, (peek?.width ?? 0) + 2 * margin) * 0.5
            return geometry.hanging(from: closed.midX - half, to: closed.midX + half, height: barHeight + (peek?.height ?? 0) + spacing)
        case .open:
            let natural = sizes[.body].flatMap { $0.isPositiveFinite ? CGSize(width: $0.width + 2 * margin, height: barHeight + $0.height + 2 * spacing) : nil }
            let open = geometry.sized(openSize.flatMap { $0.isPositiveFinite ? $0 : nil } ?? natural ?? geometry.expandedSize).expandedFrame(bleed: bleed)
            return strip.map { geometry.hanging(from: min(open.minX, $0.minX), to: max(open.maxX, $0.maxX), height: open.height) } ?? open
        }
    }

    func frame(of slot: NotchSlot, in stage: NotchStage) -> CGRect? {
        sizes[slot].flatMap { $0.isPositiveFinite ? $0 : nil }.map { natural in
            let region = frame(in: stage)
            let scale = stage == .open ? 1 : min(1, barHeight / natural.height)
            let size = slot == .below ? natural : CGSize(width: natural.width * scale, height: natural.height * scale)
            let y = stage == .open ? region.maxY - size.height : region.maxY - (barHeight + size.height) * 0.5
            return switch (slot, (slot == .before) != isRightToLeft) {
            case (.below, _): CGRect(x: region.midX - size.width * 0.5, y: region.minY - spacing - size.height, width: size.width, height: size.height)
            case (_, true): CGRect(x: region.minX - spacing - size.width, y: y, width: size.width, height: size.height)
            case (_, false): CGRect(x: region.maxX + spacing, y: y, width: size.width, height: size.height)
            }
        }
    }

    func companions(in stage: NotchStage) -> [CGRect] { [NotchSlot.before, .after, .below].compactMap { frame(of: $0, in: stage) } }

    var envelope: CGRect {
        let stages: [NotchStage] = peek == nil ? [.closed, .open] : [.closed, .peeking, .open]
        let reach = style.exteriorShadow.radius * 3 + abs(style.exteriorShadow.yOffset)
        let whole = stages.flatMap { [frame(in: $0)] + companions(in: $0) }.reduce(CGRect.null) { joined, next in joined.union(next) }
        return whole.insetBy(dx: -reach, dy: -reach).intersection(geometry.screenFrame).pixelAligned(scale: geometry.backingScaleFactor)
    }

    func shape(in stage: NotchStage) -> NotchIslandShape {
        switch (geometry.hasHardwareNotch, stage) {
        case (true, .peeking): NotchIslandShape(topCornerRadius: style.concaveTopCornerRadius, bottomCornerRadius: style.peekCornerRadius)
        case (true, .closed), (true, .open): NotchIslandShape(topCornerRadius: style.concaveTopCornerRadius, bottomCornerRadius: style.bottomCornerRadius)
        case (false, .closed): NotchIslandShape(topCornerRadius: barHeight * 0.5, bottomCornerRadius: barHeight * 0.5)
        case (false, .peeking): NotchIslandShape(topCornerRadius: style.peekCornerRadius, bottomCornerRadius: style.peekCornerRadius)
        case (false, .open): NotchIslandShape(topCornerRadius: style.bottomCornerRadius, bottomCornerRadius: style.bottomCornerRadius)
        }
    }

    // --- [WINDOW]

    var origin: CGPoint { CGPoint(x: geometry.notchCenterX, y: geometry.screenFrame.maxY) }

    func contains(_ point: CGPoint, in stage: NotchStage, of window: CGRect) -> Bool {
        let corner = CGPoint(x: window.minX, y: window.maxY)
        return shape(in: stage).path(in: frame(in: stage).below(corner)).contains(point) || companions(in: stage).contains { $0.below(corner).contains(point) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect { func below(_ corner: CGPoint) -> CGRect { CGRect(x: minX - corner.x, y: corner.y - maxY, width: width, height: height) } }

extension ContainerValues { @Entry var notchSlot = NotchSlot.body }

extension View { public func notchSlot(_ slot: NotchSlot) -> some View { containerValue(\.notchSlot, slot) } }
