internal import Effects
internal import Observation
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class CanvasProjection: Observable, Sendable {
    private struct State {
        var viewport: CanvasViewport?
        var presented: CanvasViewport?
        var frames = 0
    }

    private let registrar = ObservationRegistrar()
    private let state = Mutex(State())
    @MainActor private var leaders = 0
    @MainActor private var shown = 0

    var viewport: CanvasViewport? {
        registrar.access(self, keyPath: \.viewport)
        return state.withLock(\.viewport)
    }

    private var presented: CanvasViewport? {
        registrar.access(self, keyPath: \.presented)
        return state.withLock(\.presented)
    }

    func displayed(_ live: CanvasViewport) -> CanvasViewport { presented ?? live }
    func stand(at viewport: CanvasViewport) { registrar.withMutation(of: self, keyPath: \.viewport) { state.withLock { state in state.viewport = viewport } } }

    func frame(of viewport: CanvasViewport) -> SurfaceFrame {
        let order = state.withLock { state in
            state.frames += 1
            return state.frames
        }
        return SurfaceFrame(owner: self, leads: { [weak self] leads in self?.lead(leads) }, present: { [weak self] in self?.present(viewport, order: order) })
    }

    @MainActor private func lead(_ active: Bool) {
        leaders = max(0, leaders + (active ? 1 : -1))
        switch leaders {
        case 0: update(nil)
        default: ()
        }
    }

    @MainActor private func present(_ viewport: CanvasViewport, order: Int) {
        switch order {
        case let next where leaders > 0 && next > shown:
            shown = next
            update(viewport)
        default: ()
        }
    }

    @MainActor private func update(_ viewport: CanvasViewport?) {
        let changed = state.withLock { $0.presented == viewport ? nil : registrar }
        withTransaction(\.disablesAnimations, true) { changed?.withMutation(of: self, keyPath: \.presented) { state.withLock { $0.presented = viewport } } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var canvasProjection: CanvasProjection?

    public var canvasViewport: CanvasViewport? { canvasProjection?.viewport }
}
