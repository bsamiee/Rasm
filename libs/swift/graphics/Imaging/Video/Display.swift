public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct DisplayPictures: Sendable {
    public var prior: (any MTLTexture)? = nil
    public var dose: (any MTLTexture)? = nil
    public var tile: (any MTLTexture)? = nil
    public var wall: (any MTLTexture)? = nil
}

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
        switch self {
        case .tube: .front
        case .panel(let panel): display_panel_view(panel)
        }
    }

    public func fitted(to picture: any MTLTexture) -> Self {
        let (width, height) = (UInt32(picture.width), UInt32(picture.height))
        switch self {
        case .tube(var tube):
            tube.screen.face = display_face_fitted(tube.screen.face, width, height)
            return .tube(tube)
        case .panel(var panel):
            panel.screen.face = display_face_fitted(panel.screen.face, width, height)
            return .panel(panel)
        }
    }

    // --- [PASSES]

    public func passes(from picture: any MTLTexture, into target: any MTLTexture, view: Display_view? = nil, beside pictures: DisplayPictures = .init()) throws(RenderingError) -> [Pass] {
        let lights = [picture] + [pictures.prior].compactMap(\.self)
        try RenderingError.requireCompatible(lights + [pictures.dose, pictures.tile, pictures.wall].compactMap(\.self), target)
        try RenderingError.requireDisjoint(lights, from: target)
        let viewed = Pass.Argument.value(view ?? self.view)
        let halo = try halo(around: picture)
        switch self {
        case .tube(let tube):
            let load = try supply(of: tube, from: halo.reduced)
            let beams = try lights.map { image throws(RenderingError) in try beam(of: tube, from: image, under: load?.texture, across: target.width) }
            let planes = [target, beams.first?.texture, halo.texture, load?.texture, beams.dropFirst().first?.texture, pictures.dose, pictures.tile]
            return halo.passes + [load?.pass].compactMap(\.self) + beams.map(\.pass) + [Pass("imaging_tube_face", bindings: Pass.bindings(planes, buffers: [.value(tube), viewed]), library: .imaging)]
        case .panel(let panel):
            let zones = try zones(of: panel, from: halo.reduced)
            let planes = [target, picture, halo.texture, zones?.texture, pictures.prior, pictures.dose, pictures.wall, pictures.tile]
            return halo.passes + [zones?.pass].compactMap(\.self) + [Pass("imaging_panel_face", bindings: Pass.bindings(planes, buffers: [.value(panel), viewed]), library: .imaging)]
        }
    }

    public static func respond(to picture: any MTLTexture, after prior: (any MTLTexture)? = nil, by response: Display_response = .init(), into state: any MTLTexture) throws(RenderingError) -> Pass {
        let inputs = [picture] + [prior].compactMap(\.self)
        try RenderingError.requireCompatible(inputs, state)
        try RenderingError.requireDisjoint(inputs, from: state)
        try RenderingError.require(prior.map { held in held.width == state.width && held.height == state.height } ?? true, .matchingExtent)
        try RenderingError.require(response.interval >= 0, .parameters)
        return Pass("imaging_display_respond", bindings: Pass.bindings([state, picture, prior], buffers: [.value(response)]), library: .imaging)
    }

    public func wear(from picture: any MTLTexture, for years: Float, after prior: (any MTLTexture)? = nil, into dose: any MTLTexture) throws(RenderingError) -> Pass {
        try RenderingError.requireCompatible([picture] + [prior].compactMap(\.self), dose)
        try RenderingError.require(prior.map { held in held.width == dose.width && held.height == dose.height } ?? true, .matchingExtent)
        return ImageGPU.kernel("imaging_display_wear", into: dose, reading: [picture, prior], buffers: [.value(screen), .value(Display_wear(interval: years))])
    }

    // --- [STAGES]

    private var pictureCount: (columns: Int, rows: Int) {
        let wall = screen.wall
        return wall.repeated != 0 ? (1, 1) : (Int(max(wall.columns, 1)), Int(max(wall.rows, 1)))
    }

    private func beam(of tube: Display_tube, from picture: any MTLTexture, under load: (any MTLTexture)?, across width: Int) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        let lines = Int(tube.lines) * pictureCount.rows
        try RenderingError.require(1...picture.device.maximumTexture2DExtent / 2 ~= lines, .parameters)
        let beam = try ImageGPU.surface(picture, width: width, height: 2 * lines, format: .rgba16Float)
        return (beam, ImageGPU.kernel("imaging_tube_beam", into: beam, reading: [picture, load], buffers: [.value(tube)], grid: .threads(MTLSize(width: width, height: lines, depth: 1))))
    }

    private func supply(of tube: Display_tube, from reduced: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass)? {
        switch tube.swelling > 0 || tube.loosening > 0 {
        case false: return nil
        case true:
            let (columns, rows) = pictureCount
            let load = try ImageGPU.surface(reduced, width: columns, height: reduced.height, format: .rgba16Float)
            let grid = Pass.Grid.threadgroups(MTLSize(width: columns, height: rows, depth: 1), threadsPerThreadgroup: MTLSize(width: Int(display_supply_lanes), height: 1, depth: 1))
            return (load, ImageGPU.kernel("imaging_tube_supply", into: load, reading: [reduced], buffers: [.value(tube)], grid: grid))
        }
    }

    private func zones(of panel: Display_panel, from reduced: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass)? {
        switch (Int(panel.backlight.columns), Int(panel.backlight.rows)) {
        case (0, _), (_, 0): return nil
        case (let columns, let rows):
            let zones = try ImageGPU.surface(reduced, width: columns, height: rows, format: .r16Float)
            return (zones, ImageGPU.kernel("imaging_panel_zones", into: zones, reading: [reduced]))
        }
    }

    private func halo(around picture: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, reduced: any MTLTexture, passes: [Pass]) {
        let screen = screen
        let (face, glass) = (screen.face, screen.face.glass)
        try RenderingError.require(face.size.x > 0 && face.size.x.isFinite && face.size.y > 0 && face.size.y.isFinite, .parameters)
        let size = SIMD2(face.size.x * Float(pictureCount.columns), face.size.y * Float(pictureCount.rows))
        let radius = glass.thickness > 0 && glass.index > 1 ? 2 * glass.thickness / (glass.index * glass.index - 1).squareRoot() : 0
        let width = min(max(8 * size.x / max(radius, size.x / 256), 16), 256).rounded(.up)
        let height = min(max(width * size.y / size.x, 1), 1024).rounded()
        let planes = try (0..<3).map { _ throws(RenderingError) in try ImageGPU.surface(picture, width: Int(width), height: Int(height), format: .rgba16Float) }
        let halvings = Int.bitWidth - (max(picture.width / planes[0].width, picture.height / planes[0].height) / 32).leadingZeroBitCount
        let averaged: (passes: [Pass], texture: any MTLTexture) = halvings > 0 ? try ImagePyramid.level(halvings, of: picture, reduction: .average, format: .rgba16Float) : ([], picture)
        let blurred = zip([UInt32(0), 1], [(planes[0], planes[1]), (planes[1], planes[2])]).map { axis, planes in
            Pass("imaging_display_halo", bindings: Pass.bindings([planes.1, planes.0], buffers: [.value(screen)]), library: .imaging, constants: [Int(display_constant_halo_axis): .uint32(axis)])
        }
        return (planes[2], planes[0], averaged.passes + [try Self.respond(to: averaged.texture, into: planes[0])] + blurred)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display_view { public func advanced(by time: Double, rate: Float) -> Self { display_view_shown(self, rate, time) } }
