internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import Vector
internal import VectorLayout

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct VectorDepositTests {
    private static let deposit = VectorDeposit(medium: .pencil_2b, page: vector_page(), color: SIMD4(0.1, 0.2, 0.3, 1))

    private let device: any MTLDevice
    private let ring: FrameRing

    init() throws {
        device = try GPU.current.device
        ring = try FrameRing(device: device)
    }

    @Test(arguments: [false, true], [false, true])
    func aStrokeMakesTheLayersAskedForAtTheSizeOfItsPlaces(contacts: Bool, deposits: Bool) async throws {
        let choices: [vector_deposit_role?] = [contacts ? .contacts : nil, deposits ? .deposits : nil]
        let asked = choices.compactMap(\.self)
        let made = asked.isEmpty ? [.picture] : asked
        let coverage = try device.texture(.r8, 4, 3) { _, _ in .max }
        let places = try device.texture(.rgba32, 8, 6) { _, _ in SIMD4(0, 0, 1, 0) }
        let plan = try Self.deposit.plan(VectorDeposit.Stroke(coverage: coverage, places: places), making: Set(asked))
        let (first, second) = (try await plan.run(label: "Deposit", on: ring), try await plan.run(label: "Deposit", on: ring))
        let layers: [vector_deposit_role] = [.picture, .contacts, .deposits]
        expectNoDifference(layers.filter { role in first[role]?.texture != nil }, made)
        try made.forEach { role in
            let (texture, other) = (try #require(first[role]?.texture), try #require(second[role]?.texture))
            #expect(texture !== other)
            #expect(texture.pixelFormat == .rgba32Float)
            expectNoDifference([texture.width, texture.height], [8, 6])
        }
    }

    @Test func coverageOfOneChannelPressesInFullAndLeavesWhatItMissesAsItWas() async throws {
        let covered: [Float16] = [0, 0.5, 1]
        let earlier = Raster(width: covered.count, height: 1) { x, _ in SIMD4<Float>(0.25, 0.5, 0.75, 1) * Float(x + 1) / 4 }
        let ground = try device.texture(.rgba32, earlier)
        let places = try device.texture(.rgba32, covered.count, 1) { x, _ in SIMD4(Float(x), 0, 1, 0) }
        let coverages = [try device.texture(.r16, covered.count, 1) { x, _ in covered[x] }, try device.texture(.rgba16, covered.count, 1) { x, _ in SIMD4(covered[x], 1, 0, 0) }]
        let outputs = try coverages.map { _ in try device.output(.rgba32, covered.count, 1) }
        let plans = try zip(coverages, outputs).map { coverage, output in
            Pass.plan(try Self.deposit.plan(VectorDeposit.Stroke(coverage: coverage, places: places), over: ground, into: [.deposits: output]))
        }
        _ = try await Renderer.shared(for: device).run(plans)
        let (alone, expanded) = (try outputs[0].raster(.rgba32), try outputs[1].raster(.rgba32))
        expectNoDifference(alone, expanded)
        expectNoDifference(alone[0, 0], earlier[0, 0])
        #expect(alone[1, 0] != earlier[1, 0])
        #expect(alone[2, 0] != earlier[2, 0])
    }
}
