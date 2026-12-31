internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import ShadingLayout
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct SceneLampTests {
    private let device: any MTLDevice
    private let pictures: [any MTLTexture]

    init() throws {
        let device = try GPU.current.device
        self.device = device
        pictures = try (0..<3).map { _ in try device.output(.rgba8, 2, 2) }
    }

    @Test func everyPictureOfALampAndItsMasksIsBoundAtItsOwnPlace() throws {
        let masks = [LightMask(shading_light_mask()), LightMask(shading_light_mask(), picture: .texture(pictures[2]))]
        let (light, reaching) = try SceneLamp(shading_light(), picture: .texture(pictures[0]), profile: .texture(pictures[1]), masks: masks).binding(on: device)
        let handles = pictures.map(\.gpuResourceID.handle)
        let row = try #require(reaching.last as? any MTLBuffer)
        let stride = MemoryLayout<shading_light_mask>.stride
        let bound = [0, stride].map { place in unsafe row.contents().load(fromByteOffset: place, as: shading_light_mask.self).picture.handle }
        expectNoDifference(reaching.map { resource in ObjectIdentifier(resource) }, pictures.map { picture in ObjectIdentifier(picture) } + [ObjectIdentifier(row)])
        expectNoDifference([light.picture.handle, light.profile.handle, light.masks], [handles[0], handles[1], row.gpuAddress])
        expectNoDifference(bound, [0, handles[2]])
        expectNoDifference(light.mask_count, 2)
    }

    @Test func aLampWithoutMasksHoldsNoAddress() throws {
        let (light, reaching) = try SceneLamp(shading_light()).binding(on: device)
        expectNoDifference([light.picture.handle, light.profile.handle, light.masks, UInt64(light.mask_count)], [0, 0, 0, 0])
        #expect(reaching.isEmpty)
    }

    @Test func aLampIsRefusedAtTheMemberThatCannotBeBound() throws {
        let unread = try FieldPicture.texture(device.texture(.rgba8Unorm, 2, 2, usage: .shaderWrite))
        var owned = shading_light()
        owned.picture.handle = 7
        let lamps = [
            SceneLamp(owned), SceneLamp(shading_light(), masks: Array(repeating: LightMask(shading_light_mask()), count: Int(shading_light_most_masks) + 1)),
            SceneLamp(shading_light(), profile: unread), SceneLamp(shading_light(), masks: [LightMask(shading_light_mask()), LightMask(shading_light_mask(), picture: unread)])
        ]
        let refusals = lamps.map { lamp in #expect(throws: RenderingError.self) { try lamp.binding(on: device) }?.refusal }
        expectNoDifference(refusals.map { refusal in refusal?.place }, ["picture", "masks", "profile", "masks[1].picture"])
        expectNoDifference(refusals.map { refusal in refusal?.reason }, [.invalid, .invalid, .unfit, .unfit])
    }
}
