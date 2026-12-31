internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import ReconstructionLayout
internal import Rendering
internal import TestSupport
internal import Testing
internal import simd

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ViewReconstructionTests {
    private let device: any MTLDevice
    private let target: any MTLTexture
    private let view: reconstruction_frame_motion
    private let history: reconstruction_frame_history

    init() throws {
        device = try GPU.current.device
        target = try device.output(.rgba32, 2, 1)
        view = try reconstruction_frame_motion(#require(Camera(clipFromScene: matrix_identity_float4x4)), covering: target)
        var history = reconstruction_frame_history.still
        history.accumulation.certainty = .infinity
        history.rounds = 0
        self.history = history
    }

    private func light(_ value: Float) throws -> any MTLTexture { try device.texture(.rgba32, 2, 1) { _, _ in SIMD4<Float>(value, value, value, 1) } }

    private func depth(_ second: Float = 0.2) throws -> any MTLTexture { try device.texture(.r32, 2, 1) { x, _ in x == 0 ? 0.2 : second } }

    @Test func aStillViewIsTheMeanOfItsSamplesAndAMovedSurfaceStartsAgain() async throws {
        let stream = Pass.Plan.Stream()
        let passes = try [(Float(0.25), try depth()), (1, try depth()), (0.5, try depth(0.9))].map { color, depth in
            try Pass.plan(history.plan(seeing: view, reading: [.light: try light(color), .depth: depth], writing: [.picture: target], following: stream))
        }
        _ = try await Renderer.shared(for: device).run(passes)
        let drawn = try target.raster(.rgba32)
        #expect(abs(drawn[0, 0].x - 1.75 / 3) < 1e-5)
        #expect(drawn[1, 0].x == 0.5)
    }

    @Test(arguments: [false, true]) func anObjectThatShowsAnewForgetsItsLightWhileTheOneBesideItKeepsIts(isPacked: Bool) async throws {
        let (stream, depth) = (Pass.Plan.Stream(), try depth())
        let numbers = isPacked ? try device.texture(.rgba32UInt, 2, 1) { x, _ in SIMD4(UInt32(x), UInt32(9 - x), 0, 0) } : try device.texture(.r32UInt, 2, 1) { x, _ in UInt32(x) }
        let objects = [(UInt32(1), Float(0)), (0, 1)].map { number, reactivity in
            reconstruction_object_motion(number..<number + 1, previousFromCurrent: matrix_identity_float4x4, reactivity: reactivity)
        }
        let passes = try [Float(0.25), 0.75].map { color in
            try Pass.plan(history.plan(seeing: view, reading: [.light: try light(color), .depth: depth, .identifiers: numbers], moved: objects, writing: [.picture: target], following: stream))
        }
        _ = try await Renderer.shared(for: device).run(passes)
        let drawn = try target.raster(.rgba32)
        #expect(abs(drawn[0, 0].x - 0.75) < 1e-5)
        #expect(abs(drawn[1, 0].x - 0.5) < 1e-5)
    }

    @Test(
        arguments: [
            ([], false, nil), ([(0, 1)], true, nil), ([(2, 2), (0, 2)], true, nil), ([(.max, 1)], true, nil), ([(0, 1)], false, .unmet(.requiredInput)), ([(5, 0)], true, .unmet(.parameters)),
            ([(2, 3), (0, 3)], true, .unmet(.parameters)), ([(.max, 2)], true, .unmet(.parameters))
        ] as [([(UInt32, UInt32)], Bool, RenderingError?)]) func objectsHoldNumbersOfTheirOwnThatAPictureNames(ranges: [(UInt32, UInt32)], isNamed: Bool, refusal: RenderingError?) throws
    {
        let numbers = isNamed ? try device.texture(.r32UInt, 2, 1) { x, _ in UInt32(x) } : nil
        let (light, depth) = (try light(1), try depth())
        let objects = ranges.map { first, count in
            var object = reconstruction_object_motion(first..<first, previousFromCurrent: matrix_identity_float4x4)
            object.count = count
            return object
        }
        let planned = Result { () throws(RenderingError) in try history.plan(seeing: view, reading: [.light: light, .depth: depth, .identifiers: numbers], moved: objects) }
        let refused: RenderingError? =
            switch planned {
            case .success: nil
            case .failure(let error): error
            }
        #expect(refused == refusal)
    }
}
