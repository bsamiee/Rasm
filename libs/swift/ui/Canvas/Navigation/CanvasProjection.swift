internal import Effects
internal import Observation
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class CanvasProjection {
    private nonisolated let current = Mutex<CanvasViewport?>(nil)
    @ObservationIgnored private var frames = 0
    @ObservationIgnored private var leaders = 0
    @ObservationIgnored private var shown = 0
    private var presented: CanvasViewport?

    nonisolated var viewport: CanvasViewport? {
        access(keyPath: \.viewport)
        return current.withLock { $0 }
    }

    func displayed(_ live: CanvasViewport) -> CanvasViewport { presented ?? live }
    func stand(at viewport: CanvasViewport) { withMutation(keyPath: \.viewport) { current.withLock { $0 = viewport } } }

    func frame(of viewport: CanvasViewport) -> SurfaceFrame {
        frames += 1
        return SurfaceFrame(owner: self, leads: { [weak self] active in self?.lead(active) }, present: { [weak self, frames] in self?.present(viewport, order: frames) })
    }

    private func lead(_ active: Bool) {
        leaders = max(0, leaders + (active ? 1 : -1))
        switch leaders {
        case 0: withTransaction(\.disablesAnimations, true) { presented = nil }
        default: ()
        }
    }

    private func present(_ viewport: CanvasViewport, order: Int) {
        switch order {
        case let next where leaders > 0 && next > shown:
            shown = next
            withTransaction(\.disablesAnimations, true) { presented = viewport }
        default: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var canvasProjection: CanvasProjection?

    public var canvasViewport: CanvasViewport? { canvasProjection?.viewport }
}
