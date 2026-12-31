internal import Effects
internal import Observation
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class CanvasProjection: Observable, Sendable {
    private struct State {
        var viewport: CanvasViewport?
        var presented: CanvasViewport?
        var leaders = 0
        var frames = 0
        var shown = 0
    }

    private let registrar = ObservationRegistrar()
    private let state = Mutex(State())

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
        return SurfaceFrame(
            owner: self,
            leads: { [weak self] leads in
                self?.update { state in
                    state.leaders += leads ? 1 : -1
                    state.presented = state.leaders > 0 ? state.presented : nil
                }
            }, present: { [weak self] in self?.update { state in (state.shown, state.presented) = state.leaders > 0 && state.shown < order ? (order, viewport) : (state.shown, state.presented) } })
    }

    @MainActor private func update(_ change: (inout State) -> Void) {
        let changed = state.withLock { state in
            let previous = state.presented
            change(&state)
            return state.presented == previous ? nil : registrar
        }
        withTransaction(\.disablesAnimations, true) { changed?.withMutation(of: self, keyPath: \.presented) {} }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var canvasProjection: CanvasProjection?

    public var canvasViewport: CanvasViewport? { canvasProjection?.viewport }
}
