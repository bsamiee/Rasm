public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageDisplay: Sendable {
    case tube(Display_tube = .pvm20m4u)
    case panel(Display_panel = .desktopLcd)

    public var screen: Display_screen {
        switch self {
        case .tube(let tube): tube.screen
        case .panel(let panel): panel.screen
        }
    }

    public var view: Display_view {
        var view = Display_view.front
        switch self {
        case .panel(let panel) where panel.emission <= 0 && max(panel.reflector.x, panel.reflector.y, panel.reflector.z) > 0:
            view.ambient = 1 / max(panel.reflector.x, panel.reflector.y, panel.reflector.z)
        case .tube, .panel: ()
        }
        return view
    }

    public func fitted(to picture: any MTLTexture) -> Self {
        let aspect = Float(picture.width) / Float(picture.height)
        switch self {
        case .tube(var tube):
            tube.screen.face.size.x = tube.screen.face.size.y * aspect
            return .tube(tube)
        case .panel(var panel):
            panel.screen.face.size.x = panel.screen.face.size.y * aspect
            return .panel(panel)
        }
    }

    // --- [PASSES]

    public func passes(from picture: any MTLTexture, into target: any MTLTexture, view: Display_view? = nil, prior: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        let pictures = [picture] + [prior].compactMap(\.self)
        let viewed = Pass.Argument.value(view ?? self.view)
        try ImageGPU.requireCompatible(pictures, target)
        try ImageGPU.requireDisjoint(pictures, from: target)
        let halo = try halo(around: picture)
        switch self {
        case .tube(let tube):
            let beams = try pictures.map { image throws(RenderingError) in try Self.beam(of: tube, from: image, across: target.width) }
            let planes = [target, beams.first?.texture, halo.texture, beams.dropFirst().first?.texture]
            return halo.passes + beams.map(\.pass) + [Pass("tube_face", bindings: Pass.bindings(planes, buffers: [.value(tube), viewed]), library: .rendering)]
        case .panel(let panel): return halo.passes + [Pass("panel_face", bindings: Pass.bindings([target, picture, halo.texture, prior], buffers: [.value(panel), viewed]), library: .rendering)]
        }
    }

    public static func respond(to picture: any MTLTexture, after prior: (any MTLTexture)? = nil, by response: Display_response = .init(), into state: any MTLTexture) throws(RenderingError) -> Pass {
        let inputs = [picture] + [prior].compactMap(\.self)
        try ImageGPU.requireCompatible(inputs, state)
        try ImageGPU.requireDisjoint(inputs, from: state)
        try RenderingError.require(prior.map { held in held.width == state.width && held.height == state.height } ?? true, .matchingExtent)
        try RenderingError.require(response.interval >= 0, .parameters)
        return Pass("display_respond", bindings: Pass.bindings([state, picture, prior], buffers: [.value(response)]), library: .rendering)
    }

    private static func beam(of tube: Display_tube, from picture: any MTLTexture, across width: Int) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        let lines = Int(tube.lines)
        try RenderingError.require(1...picture.device.maximumTexture2DExtent / 2 ~= lines, .parameters)
        let error = (1 + tube.misconvergence) * max(abs(tube.red.x), abs(tube.blue.x))
        let spread = (max(tube.spot.x, tube.spot.y) + 2 * error) / tube.screen.face.size.x * Float(picture.width)
        let reach = Int(min(max(1, spread.rounded(.up)), Float(picture.width)))
        let beam = try ImageGPU.surface(picture, width: width, height: 2 * lines, format: .rgba16Float)
        try ImageGPU.requireWork(reach * (1 + picture.height / lines), into: beam)
        return (beam, ImageGPU.kernel("tube_beam", into: beam, reading: [picture], buffers: [.value(tube)], grid: .threads(MTLSize(width: width, height: lines, depth: 1))))
    }

    private func halo(around picture: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        let face = screen.face
        let glass = face.glass
        try RenderingError.require(
            face.size.x > 0 && face.size.x.isFinite && face.size.y > 0 && face.size.y.isFinite && glass.thickness >= 0 && glass.thickness.isFinite && glass.index > 1, .parameters)
        let radius = 2 * glass.thickness / (glass.index * glass.index - 1).squareRoot()
        let width = min(max(8 * face.size.x / radius, 16), 256).rounded(.up)
        let height = min(max(width * face.size.y / face.size.x, 1), 1024).rounded()
        let planes = try (0..<2).map { _ throws(RenderingError) in try ImageGPU.surface(picture, width: Int(width), height: Int(height), format: .rgba16Float) }
        let halvings = Int.bitWidth - (max(picture.width / planes[0].width, picture.height / planes[0].height) / 32).leadingZeroBitCount
        let reduced: (passes: [Pass], texture: any MTLTexture) = halvings > 0 ? try ImagePyramid.level(halvings, of: picture, reduction: .average, format: .rgba16Float) : ([], picture)
        let blurred = [
            try Self.respond(to: reduced.texture, into: planes[0]), ImageGPU.kernel("display_halo_across", into: planes[1], reading: [planes[0]], buffers: [.value(face)]),
            ImageGPU.kernel("display_halo_down", into: planes[0], reading: [planes[1]], buffers: [.value(face)])
        ]
        return (planes[0], reduced.passes + blurred)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display_view {
    public func advanced(by time: Double, rate: Float) -> Self {
        var view = self
        view.opening = Float((Double(opening) + time).truncatingRemainder(dividingBy: 1 / Double(rate)))
        return view
    }
}
