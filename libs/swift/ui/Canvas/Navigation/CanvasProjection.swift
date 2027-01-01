internal import Effects
internal import Observation
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class CanvasProjection {
    private nonisolated let current = Mutex<CanvasViewport?>(nil)
    @ObservationIgnored private var frames = 0
    @ObservationIgnored private var group = 0...0
    @ObservationIgnored private var leaders = 0
    @ObservationIgnored private var shown = 0
    private(set) var presented: CanvasViewport?

    nonisolated var viewport: CanvasViewport? {
        access(keyPath: \.viewport)
        return current.withLock { $0 }
    }

    func displayed(_ live: CanvasViewport) -> CanvasViewport { presented ?? live }
    func stand(at viewport: CanvasViewport) { withMutation(keyPath: \.viewport) { current.withLock { $0 = viewport } } }

    func frame(of viewport: CanvasViewport) -> SurfaceFrame {
        frames += 1
        return SurfaceFrame(owner: self, leads: { [weak self, frames] active in self?.lead(active, order: frames) }, present: { [weak self, frames] in self?.present(viewport, order: frames) })
    }

    private func lead(_ active: Bool, order: Int) {
        switch leaders {
        case _ where order < group.lowerBound || leaders == 0 && !active: return
        case 0: (group, leaders) = (order...order, 1)
        case 1 where !active:
            let next = max(order, shown, group.upperBound) + 1
            (group, leaders) = (next...next, 0)
            withTransaction(\.disablesAnimations, true) { presented = nil }
        default:
            group = group.lowerBound...max(order, group.upperBound)
            leaders += active ? 1 : -1
        }
    }

    private func present(_ viewport: CanvasViewport, order: Int) {
        switch order {
        case group.lowerBound... where leaders > 0 && order > shown:
            shown = order
            withTransaction(\.disablesAnimations, true) { presented = viewport }
        default: return
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var canvasProjection: CanvasProjection?

    public var canvasViewport: CanvasViewport? { canvasProjection?.viewport }
}
