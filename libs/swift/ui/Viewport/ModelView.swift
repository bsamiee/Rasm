internal import AppKit
internal import Concurrency
public import Effects
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Pointer
@unsafe @preconcurrency internal import QuartzCore
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ModelView: View {
    private struct Shown: Equatable, Sendable {
        let model: ModelRenderer
        let style: ModelStyle
        let camera: CameraPose
    }

    private struct HeldDrag {
        let start: CameraPose
        let movement: CameraMovement
    }

    private struct Aim {
        let location: CGPoint
        var camera: CameraPose
        var point: SIMD3<Double>
    }

    @Binding private var camera: CameraPose
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isEnabled) private var isEnabled
    @State private var size = CGSize(width: 1, height: 1)
    @State private var held: HeldDrag?
    @State private var pinched: CameraPose?
    @State private var aim: Aim?
    private let model: ModelRenderer
    private let style: ModelStyle
    private let navigation: ModelNavigation
    private let onSelection: ((Result<ModelHit?, RenderingError>) -> Void)?

    public init(
        _ model: ModelRenderer, camera: Binding<CameraPose>, style: ModelStyle = ModelStyle(), navigation: ModelNavigation = ModelNavigation(),
        onSelection: ((Result<ModelHit?, RenderingError>) -> Void)? = nil
    ) {
        _camera = camera
        self.model = model
        self.style = style
        self.navigation = navigation
        self.onSelection = onSelection
    }

    private var aspect: Double { size.width / size.height }

    // --- [PRESENTATION]

    public var body: some View {
        let program: MetalSurfaceProgram<Shown> = .background(
            .session { graph, drawable, extent, _, shown, context, budget, session throws(RenderingError) in
                let textures = EffectTextures(destination: drawable.texture, session: session)
                try shown.model.encode(shown.style, from: shown.camera, into: textures, in: EffectFrame(size: extent, context: context, budget: budget), graph: &graph)
            })
        let surface = MetalSurface(MetalSurfaceContent(state: Shown(model: model, style: style, camera: camera), program: program, cadence: .demand, device: model.device))
        surface.contentShape(Rectangle()).onGeometryChange(for: CGSize.self, of: \.size) { measured in size = measured.width > 0 && measured.height > 0 ? measured : size }.pointerDrag(
            isEnabled: isEnabled
        ) { transition in receive(transition, as: transition.sample?.modifiers.contains(.shift) == true ? navigation.shiftedDrag : navigation.drag) }.pointerDrag(
            .init(button: .right), isEnabled: isEnabled
        ) { transition in receive(transition, as: navigation.secondaryDrag) }.onWheelScroll(scroll).simultaneousGesture(pinch, isEnabled: isEnabled && navigation.pinch).simultaneousGesture(
            selection, isEnabled: isEnabled && onSelection != nil
        ).focusable(isEnabled && navigation.keyboard, interactions: .edit).onKeyPress(action: press).accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(.dolly, SIMD2(0, 1))
            case .decrement: step(.dolly, SIMD2(0, -1))
            @unknown default: ()
            }
        }
    }

    // --- [GESTURES]

    private func receive(_ transition: Drag.Transition, as movement: CameraMovement?) {
        switch (transition.phase, transition.sample, held) {
        case (.active, let sample?, let started?): move(started.movement, by: heights(sample.translation), from: started.start, toward: aim?.point)
        case (.active, let sample?, nil):
            held = movement.map { movement in HeldDrag(start: camera, movement: movement) }
            seek(sample.startLocation)
        case (.ended, _, _): (held, aim) = (nil, nil)
        case (.cancelled, _, let started?): (camera, held, aim) = (started.start, nil, nil)
        case (.idle, _, _), (.pending, _, _), (.active, nil, _), (.cancelled, _, nil): ()
        }
    }

    private func scroll(_ event: NSEvent, at location: CGPoint) -> Bool {
        let wheel = WheelEvent(event).flatMap { wheel in wheel.hasMotion ? wheel : nil }
        let movement = wheel.flatMap { wheel in wheel.unit == .lines ? navigation.wheel : navigation.scroll }
        switch (wheel, movement) {
        case (let wheel?, let movement?) where isEnabled:
            let points = wheel.points(lineSize: CGSize(width: 24, height: 24))
            seek(location)
            move(movement, by: heights(CGSize(width: points.dx, height: points.dy)), from: camera, toward: aim?.point)
            return true
        default: return false
        }
    }

    private var pinch: some Gesture {
        MagnifyGesture().onChanged { value in
            let start = pinched ?? camera
            pinched = start
            seek(value.startLocation)
            camera = start.dollied(by: 1 / max(value.magnification, 0.01), toward: aim?.point)
            aim?.camera = camera
        }.onEnded { _ in (pinched, aim) = (nil, nil) }
    }

    private var selection: some Gesture {
        SpatialTapGesture().onEnded { value in
            Task {
                let found = await hit(at: value.location)
                onSelection?(found)
            }
        }
    }

    private func move(_ movement: CameraMovement, by offset: SIMD2<Double>, from start: CameraPose, toward point: SIMD3<Double>? = nil) {
        camera = start.moved(movement, by: offset, vertical: navigation.vertical, toward: point)
        aim?.camera = camera
    }

    private func seek(_ location: CGPoint) {
        switch aim {
        case let held? where held.location == location && held.camera == camera: ()
        case nil, .some:
            aim = Aim(location: location, camera: camera, point: camera.point(at: place(of: location), aspect: aspect))
            Task {
                switch await hit(at: location) {
                case .success(let found?) where aim?.location == location: aim?.point = found.position
                case .success, .failure: ()
                }
            }
        }
    }

    private func hit(at location: CGPoint) async -> Result<ModelHit?, RenderingError> {
        let (width, height) = (Int((size.width * displayScale).rounded()), Int((size.height * displayScale).rounded()))
        return await Result { () async throws(RenderingError) in try await model.hit(at: place(of: location), from: camera, width: max(1, width), height: max(1, height), section: style.section) }
    }

    // --- [KEYS]

    private func press(_ key: KeyPress) -> KeyPress.Result {
        let shifted = key.modifiers.contains(.shift)
        let turned: CameraMovement = shifted ? .pan : .orbit(around: .target)
        let direction: (movement: CameraMovement, offset: SIMD2<Double>)? =
            switch key.key {
            case .leftArrow: (turned, SIMD2(-1, 0))
            case .rightArrow: (turned, SIMD2(1, 0))
            case .upArrow: (turned, SIMD2(0, -1))
            case .downArrow: (turned, SIMD2(0, 1))
            case "+", "=": (.dolly, SIMD2(0, 1))
            case "-": (.dolly, SIMD2(0, -1))
            default: nil
            }
        switch (direction, key.key) {
        case (let direction?, _):
            step(direction.movement, direction.offset)
            return .handled
        case (nil, .home):
            camera = camera.fitted(to: model.bounds, aspect: aspect)
            return .handled
        case (nil, _): return .ignored
        }
    }

    private func step(_ movement: CameraMovement, _ direction: SIMD2<Double>) { move(movement, by: direction / 12, from: camera) }

    // --- [PLACES]

    private func heights(_ offset: CGSize) -> SIMD2<Double> { SIMD2(offset.width, offset.height) / size.height }

    private func place(of location: CGPoint) -> SIMD2<Double> { SIMD2(location.x / size.width, location.y / size.height) }
}
