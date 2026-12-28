internal import AppKit
internal import Concurrency
public import Effects
internal import Foundation
internal import IdentifiedCollections
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Pointer
@unsafe @preconcurrency internal import QuartzCore
public import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ModelView: View {
    private struct Shown: Equatable, Sendable {
        let scene: ModelScene
        let style: ModelStyle
        let camera: CameraPose
    }

    private struct HeldDrag {
        let start: CameraPose
        let movement: CameraMovement
    }

    private struct Aim {
        enum Surface {
            case sought((CameraPose, SIMD3<Double>) -> CameraPose)
            case found(SIMD3<Double>)
        }

        let location: CGPoint
        var shown: Shown
        var surface: Surface
    }

    private static let step = 1.0 / 12

    @Binding private var camera: CameraPose
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isEnabled) private var isEnabled
    @State private var size = CGSize(width: 1, height: 1)
    @State private var held: HeldDrag?
    @State private var pinched: CameraPose?
    @State private var aim: Aim?
    private let scene: ModelScene
    private let style: ModelStyle
    private let navigation: ModelNavigation
    private let onSelection: ((Result<[ModelHit], RenderingError>) -> Void)?

    public init(
        _ scene: ModelScene, camera: Binding<CameraPose>, style: ModelStyle = ModelStyle(), navigation: ModelNavigation = ModelNavigation(),
        onSelection: ((Result<[ModelHit], RenderingError>) -> Void)? = nil
    ) {
        _camera = camera
        self.scene = scene
        self.style = style
        self.navigation = navigation
        self.onSelection = onSelection
    }

    private var aspect: Double { size.width / size.height }

    private var middle: CGPoint { CGPoint(x: size.width / 2, y: size.height / 2) }

    private func shown(from pose: CameraPose) -> Shown { Shown(scene: scene, style: style, camera: pose) }

    // --- [PRESENTATION]

    public var body: some View {
        described.pointerDrag(isEnabled: isEnabled) { transition in receive(transition, as: movement(holding: transition.sample?.modifiers ?? [])) }.pointerDrag(
            .init(button: .right), isEnabled: isEnabled
        ) { transition in receive(transition, as: navigation.secondaryDrag) }.pointerDrag(.init(button: .center), isEnabled: isEnabled) { transition in receive(transition, as: navigation.wheelDrag) }
            .onWheelScroll(scroll).onSmartMagnify(frameObject).simultaneousGesture(pinch, isEnabled: isEnabled && navigation.pinch).simultaneousGesture(
                selection, isEnabled: isEnabled && onSelection != nil
            ).focusable(isEnabled && navigation.keyboard, interactions: .edit).onKeyPress(action: press)
    }

    private var surface: some View {
        let program: MetalSurfaceProgram<Shown> = .encoder(on: .sharedRunLoop()) { graph, drawing throws(RenderingError) in
            try drawing.state.scene.encode(drawing.state.style, from: drawing.state.camera, into: drawing.textures, in: drawing.frame, graph: &graph)
        }
        return MetalSurface(MetalSurfaceContent(state: shown(from: camera), program: program, cadence: .demand, device: scene.device)).fallback { status in
            switch status {
            case .faulted(let error), .unavailable(let error): MaterialFailure(error: error, isBrief: true)
            case .idle, .preparing, .active, .paused: EmptyView()
            }
        }.contentShape(Rectangle()).onGeometryChange(
            for: CGSize.self, of: \.size
        ) { measured in size = measured.width > 0 && measured.height > 0 ? measured : size }
    }

    private var described: some View {
        let across = Measurement(value: camera.visibleHeight * aspect, unit: UnitLength.meters)
        return surface.accessibilityElement(children: .ignore).accessibilityLabel(Text("3D model", bundle: .module)).accessibilityValue(
            Text("\(across, format: .measurement(width: .wide)) across", bundle: .module)
        ).accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move(.dolly, by: SIMD2(0, Self.step), about: middle)
            case .decrement: move(.dolly, by: SIMD2(0, -Self.step), about: middle)
            @unknown default: ()
            }
        }.accessibilityZoomAction { zoom in move(.dolly, by: SIMD2(0, zoom.direction == .zoomIn ? Self.step : -Self.step), about: zoom.point) }.accessibilityScrollAction(turnPage).accessibilityActions {
            Button(LocalizedStringResource("Turn left", bundle: .module)) { move(.orbit(around: .target), by: SIMD2(-Self.step, 0), about: middle) }
            Button(LocalizedStringResource("Turn right", bundle: .module)) { move(.orbit(around: .target), by: SIMD2(Self.step, 0), about: middle) }
            Button(LocalizedStringResource("Turn up", bundle: .module)) { move(.orbit(around: .target), by: SIMD2(0, -Self.step), about: middle) }
            Button(LocalizedStringResource("Turn down", bundle: .module)) { move(.orbit(around: .target), by: SIMD2(0, Self.step), about: middle) }
            Button(LocalizedStringResource("Show whole model", bundle: .module)) { camera = camera.fitted(to: scene.bounds, aspect: aspect) }
            onSelection.map { _ in Button(LocalizedStringResource("Select at center", bundle: .module)) { select(at: middle) } }
        }
    }

    // --- [GESTURES]

    private func movement(holding modifiers: EventModifiers) -> CameraMovement? {
        switch (modifiers.contains(.shift), modifiers.contains(.option)) {
        case (true, _): navigation.shiftedDrag
        case (false, true): navigation.optionDrag
        case (false, false): navigation.drag
        }
    }

    private func receive(_ transition: Drag.Transition, as movement: CameraMovement?) {
        switch (transition.phase, transition.sample, held ?? movement.map { movement in HeldDrag(start: camera, movement: movement) }) {
        case (.active, let sample?, let drag?):
            held = drag
            move(drag.movement, by: heights(sample.translation), about: sample.startLocation, from: drag.start)
        case (.ended, let sample?, let drag?) where held != nil:
            held = nil
            move(drag.movement, by: heights(sample.translation), about: sample.startLocation, from: drag.start)
        case (.cancelled, _, let drag?) where held != nil: (camera, held, aim) = (drag.start, nil, nil)
        case (.ended, _, _), (.cancelled, _, _): held = nil
        case (.idle, _, _), (.pending, _, _), (.active, _, _): ()
        }
    }

    private func scroll(_ event: NSEvent, at location: CGPoint) -> Bool {
        let wheel = WheelEvent(event).flatMap { wheel in wheel.hasMotion ? wheel : nil }
        let movement = wheel.flatMap { wheel in wheel.unit == .lines ? navigation.wheel : navigation.scroll }
        switch (wheel, movement) {
        case (let wheel?, let movement?) where isEnabled:
            let points = wheel.points(lineSize: CGSize(width: 24, height: 24))
            move(movement, by: heights(CGSize(width: points.dx, height: points.dy)), about: location)
            return true
        default: return false
        }
    }

    private var pinch: some Gesture {
        MagnifyGesture().onChanged { value in
            let start = pinched ?? camera
            pinched = start
            travel(about: value.startLocation, restarting: true) { _, point in start.dollied(by: 1 / max(value.magnification, 0.01), toward: point) }
        }.onEnded { _ in pinched = nil }
    }

    private var selection: some Gesture { SpatialTapGesture().onEnded { value in select(at: value.location) } }

    private func select(at location: CGPoint) {
        Task {
            let found = await hits(at: location)
            onSelection?(found)
        }
    }

    // --- [MOVEMENT]

    private func move(_ movement: CameraMovement, by offset: SIMD2<Double>, about location: CGPoint, from start: CameraPose? = nil) {
        let vertical = navigation.vertical
        switch movement {
        case .orbit(around: .target), .look: camera = (start ?? camera).moved(movement, by: offset, vertical: vertical)
        case .orbit(around: .pointer), .pan, .dolly:
            travel(about: location, restarting: start != nil) { pose, point in (start ?? pose).moved(movement, by: offset, vertical: vertical, toward: point) }
        }
    }

    private func travel(about location: CGPoint, restarting: Bool = false, _ step: @escaping (CameraPose, SIMD3<Double>) -> CameraPose) {
        let isHeld = aim.map { held in held.location == location && held.shown == shown(from: camera) } ?? false
        switch (isHeld, aim?.surface) {
        case (true, .found(let point)?): arrive(at: step(camera, point), about: location, over: point)
        case (true, .sought(let earlier)?): aim?.surface = .sought(restarting ? step : { pose, point in step(earlier(pose, point), point) })
        case (true, nil), (false, _):
            aim = Aim(location: location, shown: shown(from: camera), surface: .sought(step))
            Task { await seek(location) }
        }
    }

    private func seek(_ location: CGPoint) async {
        let found = await hits(at: location)
        switch (aim?.location == location, aim?.surface) {
        case (true, .sought(let step)?):
            let surface: SIMD3<Double>? =
                switch found {
                case .success(let hits): hits.first?.position
                case .failure: nil
                }
            let point = surface ?? camera.point(at: place(of: location), aspect: aspect)
            arrive(at: step(camera, point), about: location, over: point)
        case (true, .found?), (true, nil), (false, _): ()
        }
    }

    private func arrive(at pose: CameraPose, about location: CGPoint, over point: SIMD3<Double>) {
        camera = pose
        aim = Aim(location: location, shown: shown(from: pose), surface: .found(point))
    }

    private func turnPage(toward edge: Edge) {
        let offset: SIMD2<Double> =
            switch edge {
            case .top: SIMD2(0, 0.5)
            case .bottom: SIMD2(0, -0.5)
            case .leading: SIMD2(0.5, 0)
            case .trailing: SIMD2(-0.5, 0)
            }
        move(.pan, by: offset, about: middle)
    }

    private func frameObject(at location: CGPoint) -> Bool {
        switch isEnabled && navigation.smartZoom {
        case false: return false
        case true:
            Task {
                let object: ModelObject? =
                    switch await hits(at: location) {
                    case .success(let hits): hits.first.flatMap { hit in scene.objects[id: hit.object] }
                    case .failure: nil
                    }
                let closer = camera.fitted(to: object?.bounds ?? scene.bounds, aspect: aspect)
                let moved: Double = simd_distance(closer.target, camera.target) / closer.visibleHeight
                let grown: Double = abs(closer.visibleHeight / camera.visibleHeight - 1)
                camera = max(moved, grown) < 1e-3 ? camera.fitted(to: scene.bounds, aspect: aspect) : closer
            }
            return true
        }
    }

    // --- [KEYS]

    private func press(_ key: KeyPress) -> KeyPress.Result {
        let turned: CameraMovement = key.modifiers.contains(.shift) ? .pan : .orbit(around: .target)
        let direction: (movement: CameraMovement, offset: SIMD2<Double>)? =
            switch key.key {
            case .leftArrow: (turned, SIMD2(-Self.step, 0))
            case .rightArrow: (turned, SIMD2(Self.step, 0))
            case .upArrow: (turned, SIMD2(0, -Self.step))
            case .downArrow: (turned, SIMD2(0, Self.step))
            case "+", "=": (.dolly, SIMD2(0, Self.step))
            case "-": (.dolly, SIMD2(0, -Self.step))
            default: nil
            }
        switch (direction, key.key) {
        case (let direction?, _):
            move(direction.movement, by: direction.offset, about: middle)
            return .handled
        case (nil, .home):
            camera = camera.fitted(to: scene.bounds, aspect: aspect)
            return .handled
        case (nil, _): return .ignored
        }
    }

    // --- [PLACES]

    private func heights(_ offset: CGSize) -> SIMD2<Double> { SIMD2(Double(offset.width), Double(offset.height)) / Double(size.height) }

    private func place(of location: CGPoint) -> SIMD2<Double> { SIMD2(Double(location.x), Double(location.y)) / SIMD2(Double(size.width), Double(size.height)) }

    private func hits(at location: CGPoint) async -> Result<[ModelHit], RenderingError> {
        let (width, height) = (Int((size.width * displayScale).rounded(.up)), Int((size.height * displayScale).rounded(.up)))
        return await Result { () async throws(RenderingError) in try await scene.hits(at: place(of: location), from: camera, width: max(1, width), height: max(1, height), through: style) }
    }
}
