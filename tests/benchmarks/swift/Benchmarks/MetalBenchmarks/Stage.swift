internal import CoreGraphics
internal import Darwin
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct Stage: Sendable {
    enum Subject: Sendable { case photograph, cutout, gradient }

    static let fullHD = SIMD2(1_920, 1_080)
    private static let clipping = 0.1...100.0

    static var defaultDevice: any MTLDevice {
        get throws(RenderingError) {
            switch MTLCreateSystemDefaultDevice() {
            case let device?: device
            case nil: throw .unavailable(.device)
            }
        }
    }

    let size: SIMD2<Int>
    let renderer: Renderer
    private let photographs: [2 of any MTLTexture]
    let output: any MTLTexture

    init(_ size: SIMD2<Int>, showing subject: Subject) async throws(any Error) {
        self.size = size
        renderer = try Renderer(device: Self.defaultDevice)
        photographs = try await [renderer.photograph(of: subject, size, warm: false), renderer.photograph(of: subject, size, warm: true)]
        output = try renderer.device.output(.rgba16, size.x, size.y, storage: .private)
        try await clear()
    }

    var device: any MTLDevice { renderer.device }
    var canvas: CGSize { CGSize(width: size.x, height: size.y) }

    static func time(at step: Int) -> Double { Double(step) / 60 }

    // --- [PICTURES]

    func photograph(at step: Int) -> any MTLTexture { photographs[step % photographs.count] }

    func clear() async throws(any Error) {
        let blank = try device.texture(.rgba16, size.x, size.y, usage: .shaderRead) { _, _ in SIMD4(repeating: .nan) }
        _ = try await renderer.run([.copy(from: blank, to: output)])
    }

    func target<Value>(_ texels: Texels<Value>, storage: MTLStorageMode = .private) throws(AllocationError) -> any MTLTexture { try device.output(texels, size.x, size.y, storage: storage) }

    func picture<Value>(_ texels: Texels<Value>, _ size: SIMD2<Int>? = nil, _ value: (_ place: SIMD2<Float>) -> Value) async throws(any Error) -> any MTLTexture {
        try await renderer.picture(texels, size ?? self.size, value)
    }

    func waves(_ size: SIMD2<Int>? = nil, from phase: Float = 0.2) async throws(any Error) -> any MTLTexture {
        try await picture(.r16, size) { place in
            let turn: SIMD2<Float> = 2 * .pi * (place + phase)
            return Float16(0.5 + 0.45 * sin(turn.x) * cos(turn.y))
        }
    }

    func expansion() async throws(any Error) -> any MTLTexture { try await picture(.rg16) { place in SIMD2<Float16>(0.02 * (place - 0.5)) } }
    func vortex(turning way: Float = 1) async throws(any Error) -> any MTLTexture { try await picture(.rg16) { place in SIMD2<Float16>(way * SIMD2(0.5 - place.y, place.x - 0.5)) } }

    func shear(side: Int = 32) async throws(any Error) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat, descriptor.width, descriptor.height, descriptor.depth) = (.type3D, .rgba16Float, side, side, side)
        (descriptor.storageMode, descriptor.usage) = (.private, [.shaderRead, .shaderWrite])
        let volume =
            switch device.makeTexture(descriptor: descriptor) {
            case let volume?: volume
            case nil: throw RenderingError.unavailable(.texture(width: side, height: side))
            }
        let shear = Field.ramp(from: .zero, to: SIMD3(0, 1, 0)).combined(.product, with: .value(SIMD4(1, 0.2, 0.1, 1)))
        _ = try await renderer.run(Pass.fields([FieldTarget(shear, into: volume)], over: FieldBox(SIMD3(repeating: 1))).passes)
        return volume
    }

    func distances() async throws(any Error) -> any MTLTexture { try await picture(.r32) { place in 0.15 + 0.275 * (place.x + place.y) } }

    func normalMap(_ size: SIMD2<Int>? = nil) async throws(any Error) -> any MTLTexture { try await picture(.rgba16, size) { place in SIMD4<Float16>(SIMD4(0.5 * (Self.normal(place) + 1), 1)) } }

    func disc(_ value: (_ distance: Float) -> SIMD4<Float16>) async throws(any Error) -> any MTLTexture {
        let extent = SIMD2<Float>(size)
        return try await picture(.rgba16) { place in value(simd_distance(place * extent, extent / 2) - 0.3 * extent.min()) }
    }

    // --- [SCENE]

    func camera(moved: Double = 0) throws(RenderingError) -> Camera {
        let (near, far, focal) = (Self.clipping.lowerBound, Self.clipping.upperBound, 3.0.squareRoot())
        let across = focal * Double(size.y) / Double(size.x)
        let depth: SIMD2<Double> = SIMD2(far, near * far) / (near - far)
        let columns: [SIMD4<Double>] = [SIMD4(across, 0, 0, 0), SIMD4(0, focal, 0, 0), SIMD4(0, 0, depth.x, -1), SIMD4(-moved * across, 0, depth.y, 0)]
        return switch Camera(clipFromWorld: simd_double4x4(columns)) {
        case let camera?: camera
        case nil: throw .unmet(.parameters)
        }
    }

    func depths(_ distance: (_ place: SIMD2<Float>) -> Float = Self.hills) async throws(any Error) -> any MTLTexture {
        let near = Float(Self.clipping.lowerBound)
        let scale = 1 - near / Float(Self.clipping.upperBound)
        return try await picture(.r32) { place in (1 - near / distance(place)) / scale }
    }

    static func normal(_ place: SIMD2<Float>) -> SIMD3<Float> {
        let turn: SIMD2<Float> = 6 * place - 3
        return simd_normalize(SIMD3(0.35 * sin(turn.x), 0.35 * cos(turn.y), 1))
    }

    static func hills(_ place: SIMD2<Float>) -> Float {
        let turn: SIMD2<Float> = 5 * place - 2.5
        return 3 + 1.5 * sin(turn.x) * cos(turn.y)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Renderer {
    func reading(_ picture: any MTLTexture) async throws(any Error) -> Raster<SIMD4<Float16>> {
        let copy = try device.texture(picture.pixelFormat, picture.width, picture.height)
        _ = try await run([.copy(from: picture, to: copy)])
        return try copy.raster(.rgba16)
    }

    fileprivate func picture<Value>(_ texels: Texels<Value>, _ size: SIMD2<Int>, _ value: (_ place: SIMD2<Float>) -> Value) async throws(any Error) -> any MTLTexture {
        let written = try device.texture(texels, size.x, size.y, usage: .shaderRead) { x, y in value((SIMD2(Float(x), Float(y)) + 0.5) / SIMD2<Float>(size)) }
        let kept = try device.output(texels, size.x, size.y, storage: .private)
        _ = try await run([.copy(from: written, to: kept)])
        return kept
    }

    fileprivate func photograph(of subject: Stage.Subject, _ size: SIMD2<Int>, warm isWarm: Bool) async throws(any Error) -> any MTLTexture {
        var random = SeededGenerator(seed: isWarm ? 1 : 0)
        let extent = SIMD2<Float>(size)
        let radius: Float = (isWarm ? 0.36 : 0.42) * extent.y
        return try await picture(.rgba16, size) { place in
            let ramp: SIMD3<Float> = SIMD3(0.4, 0.4, 0.8) + SIMD3(0.6, 0.6, -0.5) * SIMD3(place.x, place.y, place.x)
            let pixel = place * extent
            func photographed() -> SIMD3<Float> {
                let cell: SIMD2<Float> = (pixel / 16).rounded(.down)
                let parity = cell.sum().truncatingRemainder(dividingBy: 2)
                let square: Float = parity == 0 ? 0.65 : 0.25
                return ramp * SIMD3(square, square, 1) + SIMD3.random(in: 0..<0.2, using: &random)
            }
            let color = subject == .gradient ? (200 * ramp).rounded(.down) / 200 : photographed()
            let cover: Float = subject == .cutout ? simd_clamp(radius - simd_distance(pixel, extent / 2) + 0.5, 0, 1) : 1
            return SIMD4<Float16>(cover * SIMD4(isWarm ? SIMD3(color.z, color.y, color.x) : color, 1))
        }
    }
}

extension Raster<SIMD4<Float16>> {
    var isFinite: Bool { !values.isEmpty && values.allSatisfy { texel in texel.x.isFinite && texel.y.isFinite && texel.z.isFinite && texel.w.isFinite } }

    var light: Double {
        let sum = values.reduce(SIMD4<Double>.zero) { total, texel in total + SIMD4<Double>(texel) }
        return (sum.x + sum.y + sum.z) / Double(3 * values.count)
    }

    var detail: Double {
        func difference(_ first: Int, _ second: Int) -> Double {
            let delta: SIMD4<Float> = simd_abs(SIMD4<Float>(values[first]) - SIMD4<Float>(values[second]))
            return Double(delta.x + delta.y + delta.z)
        }
        let across = stride(from: 0, to: values.count, by: width).reduce(0.0) { total, row in (row..<(row + width - 1)).reduce(total) { sum, index in sum + difference(index, index + 1) } }
        let verticalPairs = values.count - width
        let down = (0..<verticalPairs).reduce(0.0) { sum, index in sum + difference(index, index + width) }
        let pairs = values.count - height + verticalPairs
        return (across + down) / Double(3 * pairs)
    }

    func changed(from other: Self) -> Double {
        let count = zip(values, other.values).count { own, held in
            let apart: SIMD4<Float> = simd_abs(SIMD4<Float>(own) - SIMD4<Float>(held))
            return apart.max() > 1 / 255
        }
        return Double(count) / Double(values.count)
    }
}
