public import AppKit
public import CoreGraphics
internal import Foundation
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public struct CanvasWheelPolicy: Equatable, Sendable {
    public enum ZoomDirection: Equatable, Sendable {
        case scrolling
        case physical
    }

    public static let standard = Self()

    public let zoomModifiers: NSEvent.ModifierFlags
    public let panPointsPerLine: CGSize
    public let zoomPointsPerLine: CGFloat
    public let zoomDistance: CGFloat
    public let zoomDirection: ZoomDirection

    public init(
        zoomModifiers: NSEvent.ModifierFlags = [.command, .control], panPointsPerLine: CGSize = CGSize(width: 10, height: 10), zoomPointsPerLine: CGFloat = 10, zoomDistance: CGFloat = 100,
        zoomDirection: ZoomDirection = .physical
    ) {
        self.zoomModifiers = zoomModifiers
        self.panPointsPerLine = CGSize(width: panPointsPerLine.width.isFinite ? max(0, panPointsPerLine.width) : 0, height: panPointsPerLine.height.isFinite ? max(0, panPointsPerLine.height) : 0)
        self.zoomPointsPerLine = zoomPointsPerLine.isFinite ? max(0, zoomPointsPerLine) : 0
        self.zoomDistance = zoomDistance.isFinite && zoomDistance > 0 ? zoomDistance : Self.standard.zoomDistance
        self.zoomDirection = zoomDirection
    }
}

enum CanvasWheelMode: Equatable, Sendable {
    case pan
    case zoom(anchor: CGPoint)

    init(_ sample: WheelEvent, at anchor: CGPoint, policy: CanvasWheelPolicy) { self = sample.modifiers.isDisjoint(with: policy.zoomModifiers) ? .pan : .zoom(anchor: anchor) }

    func applying(_ sample: WheelEvent, to viewport: CanvasViewport, policy: CanvasWheelPolicy) -> CanvasViewport {
        switch (self, sample.hasMotion && !sample.timing.phase.contains(.cancelled)) {
        case (.pan, true):
            let delta = sample.points(lineSize: policy.panPointsPerLine)
            return viewport.translated(by: CGSize(width: delta.dx, height: delta.dy))
        case (.zoom(let anchor), true) where !sample.timing.isMomentum:
            let delta = sample.unit == .points ? sample.delta.dy : sample.delta.dy * policy.zoomPointsPerLine
            let direction = policy.zoomDirection == .physical && sample.isDirectionInvertedFromDevice ? -delta : delta
            let multiplier = exp(direction / policy.zoomDistance)
            let scale = multiplier == 0 ? viewport.scaleRange.lowerBound : viewport.scale * multiplier
            return viewport.transformed(to: scale, anchoredAt: anchor)
        case (.pan, false), (.zoom, _): return viewport
        }
    }
}

struct CanvasScroll {
    let mode: CanvasWheelMode
    let policy: CanvasWheelPolicy
    var position: CanvasViewport
    var applied: CanvasViewport

    var navigation: CanvasNavigation {
        switch mode {
        case .pan: [.wheel, .pan]
        case .zoom: [.wheel, .magnify]
        }
    }

    func continues(after stage: WheelEvent.Timing.Stage) -> Bool {
        switch (stage, mode) {
        case (.gesture(.cancelled), _), (.momentum(.ended), _), (.momentum(.cancelled), _), (.gesture(.ended), .zoom): false
        case (.ignored, _), (.preview, _), (.impulse, _), (.gesture, _), (.momentum, _): true
        }
    }
}
