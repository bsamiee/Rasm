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

    static let companions = [Self.before, .after, .below]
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
    var openSize: CGSize? { didSet { openSize = openSize.flatMap { $0.isPositiveFinite ? $0 : nil } } }
    var bleed: CGFloat = 0
    var style = SurfaceStyle.Notch()
    var spacing = SpacingScale.regular.sm { didSet { spacing = spacing.nonnegativeFinite ?? 0 } }
    var isRightToLeft = false

    var barHeight: CGFloat { max(geometry.notchHeight, geometry.menuBarHeight).rounded(.up) }
    var flare: CGFloat { geometry.hasHardwareNotch ? max(0, -style.concaveTopCornerRadius) : 0 }
    var isFolded: Bool { strip.arrangement == .folded }

    // --- [STRIP]

    private var margin: CGFloat { max(flare, spacing) }

    private var strip: (arrangement: NotchArrangement, left: CGRect, right: CGRect, bounds: CGRect?) {
        func width(_ slot: NotchSlot) -> CGFloat { sizes[slot]?.width.positiveFinite.map { $0 + spacing } ?? 0 }
        let (leading, trailing) = (width(.leading), width(.trailing))
        let (left, right) = isRightToLeft ? (trailing, leading) : (leading, trailing)
        let (leftRoom, rightRoom, center) =
            geometry.hasHardwareNotch
            ? (max(0, geometry.leftWingWidth - margin), max(0, geometry.rightWingWidth - margin), geometry.notchCenterX)
            : (CGFloat.infinity, CGFloat.infinity, geometry.notchCenterX + (left - right) * 0.5)
        let housing = CGRect(x: center - geometry.notchWidth * 0.5, y: 0, width: geometry.notchWidth, height: barHeight)
        let arrangement = NotchArrangement(left: left, right: right, leftRoom: leftRoom, rightRoom: rightRoom)
        func slot(_ x: CGFloat, _ width: CGFloat, _ edge: CGRectEdge) -> CGRect {
            CGRect(x: x, y: 0, width: width, height: housing.height).divided(atDistance: min(spacing, width), from: edge).remainder
        }
        let (leftFit, rightFit) = (min(left, leftRoom), min(right, rightRoom))
        let (first, last) =
            switch arrangement {
            case .split, .folded: (slot(housing.minX - leftFit, leftFit, .maxXEdge), slot(housing.maxX, rightFit, .minXEdge))
            case .gathered(.leading): (slot(housing.minX - right - left, left, .maxXEdge), slot(housing.minX - right, right, .maxXEdge))
            case .gathered(.trailing): (slot(housing.maxX, left, .minXEdge), slot(housing.maxX + left, right, .minXEdge))
            }
        let bounds = left + right > 0 ? housing.union(first).union(last).insetBy(dx: -margin, dy: 0) : nil
        return (arrangement, first, last, bounds)
    }

    func span(of slot: NotchSlot) -> CGRect { (slot == .leading) != isRightToLeft ? strip.left : strip.right }

    // --- [FRAMES]

    var envelope: CGRect {
        let stages: [NotchStage] = peek == nil ? [.closed, .open] : [.closed, .peeking, .open]
        let reach = style.exteriorShadow.reach
        let whole = stages.reduce(CGRect.null) { bounds, stage in
            let region = frame(in: stage)
            return companions(in: stage, around: region).reduce(bounds.union(region)) { envelope, companion in envelope.union(companion) }
        }
        return whole.insetBy(dx: -reach.width, dy: -reach.height).intersection(geometry.screenFrame).pixelAligned(scale: geometry.backingScaleFactor)
    }

    func frame(in stage: NotchStage) -> CGRect {
        let strip = self.strip
        lazy var closed =
            (strip.arrangement == .folded ? nil : strip.bounds).map { geometry.hanging(from: $0.minX, to: $0.maxX, height: barHeight) }
            ?? geometry.sized(openSize ?? geometry.expandedSize).collapsedFrame()
        switch stage {
        case .closed: return closed
        case .peeking:
            let half = max(closed.width, (peek?.width ?? 0) + 2 * margin) * 0.5
            return geometry.hanging(from: closed.midX - half, to: closed.midX + half, height: barHeight + (peek?.height ?? 0) + spacing)
        case .open:
            let size = openSize ?? naturalSize(of: .body).map { CGSize(width: $0.width + 2 * margin, height: barHeight + $0.height + 2 * spacing) }
            let open = geometry.sized(size ?? geometry.expandedSize).expandedFrame(bleed: bleed)
            return strip.bounds.map { geometry.hanging(from: min(open.minX, $0.minX), to: max(open.maxX, $0.maxX), height: open.height) } ?? open
        }
    }

    private func naturalSize(of slot: NotchSlot) -> CGSize? { sizes[slot].flatMap { $0.isPositiveFinite ? $0 : nil } }

    func frame(of slot: NotchSlot, in stage: NotchStage, around region: CGRect) -> CGRect? {
        naturalSize(of: slot).map { natural in
            let scale = min(1, barHeight / natural.height)
            let fitted = CGSize(width: natural.width * scale, height: natural.height * scale)
            let (size, depth) = stage == .open ? (natural, natural.height) : (fitted, (barHeight + fitted.height) * 0.5)
            let y = region.maxY - depth
            return switch (slot, (slot == .before) != isRightToLeft) {
            case (.below, _): CGRect(origin: CGPoint(x: region.midX - natural.width * 0.5, y: region.minY - spacing - natural.height), size: natural)
            case (_, true): CGRect(origin: CGPoint(x: region.minX - spacing - size.width, y: y), size: size)
            case (_, false): CGRect(origin: CGPoint(x: region.maxX + spacing, y: y), size: size)
            }
        }
    }

    func companions(in stage: NotchStage, around region: CGRect? = nil) -> [CGRect] {
        let region = region ?? frame(in: stage)
        return NotchSlot.companions.compactMap { frame(of: $0, in: stage, around: region) }
    }

    func shape(in stage: NotchStage) -> NotchIslandShape {
        let bottom =
            switch stage {
            case .closed where !geometry.hasHardwareNotch: barHeight * 0.5
            case .peeking: style.peekCornerRadius
            case .closed, .open: style.bottomCornerRadius
            }
        return NotchIslandShape(topCornerRadius: geometry.hasHardwareNotch ? style.concaveTopCornerRadius : bottom, bottomCornerRadius: bottom)
    }

    // --- [WINDOW]

    var datum: CGRect { CGRect(x: geometry.notchCenterX, y: geometry.screenFrame.maxY, width: 0, height: 0) }

    func contains(_ point: CGPoint, in stage: NotchStage, of window: CGRect) -> Bool {
        let region = frame(in: stage)
        return window.isFiniteNonEmpty
            && (shape(in: stage).path(in: region.flippedTopLeft(in: window)).contains(point) || companions(in: stage, around: region).contains { $0.flippedTopLeft(in: window).contains(point) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry var notchSlot = NotchSlot.body }

extension View { public func notchSlot(_ slot: NotchSlot) -> some View { containerValue(\.notchSlot, slot) } }
