internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import Rendering
internal import ShadingLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SkyTests {
    private static let frame = EffectFrame(size: CGSize(width: 4, height: 4))

    private static func picture(_ name: String) -> FieldPicture { .file(URL(filePath: "/\(name).png")) }

    @Test func paintedCloudsOwnTheirColorsThroughEditsAndCoding() throws {
        let painted = unsafe Clouds.Deck(.poster)
        try #require(!painted.inks.isEmpty)
        let stored = try JSONEncoder().encode(painted)
        let read = try JSONDecoder().decode(Clouds.Deck.self, from: stored)
        expectNoDifference(read.inks, painted.inks)
        var bare = unsafe Clouds.Deck(.poster, inks: [])
        #expect(bare.inks.isEmpty)
        unsafe bare.form = .poster
        unsafe bare.form.seed &+= 1
        expectNoDifference(bare.inks, painted.inks)
        #expect(Clouds([bare]).refusals.isEmpty)
    }

    @Test func anOtherwiseStillSkyTracksDelayedAndStaggeredBirths() {
        var deck = unsafe Clouds.Deck(.poster)
        unsafe deck.form.wind = .zero
        unsafe deck.form.edge.boiling = 0
        unsafe deck.form.life = .init()
        var sky = Clouds([deck])
        unsafe sky.drawing.half_life = 0
        #expect(!sky.drivers.contains(.clock))
        unsafe sky.decks[0].form.life.begun = 1
        #expect(sky.drivers.contains(.clock))
        unsafe sky.decks[0].form.life = effect_cloud_life(begun: 0, staggered: 2, growing: 0, lasting: 0, renewed: 0)
        #expect(sky.drivers.contains(.clock))
    }

    @Test func aSkyKeepsEachPictureAtItsPlaceAndTakesEight() throws {
        var textures = try SkyTextures(bound: ["first", "first", "third"].map(Self.picture))
        let known = [try textures.number(of: Self.picture("third")), try textures.number(of: Self.picture("first"))]
        let added = try (4...8).map { place in try textures.number(of: Self.picture("\(place)")) }
        expectNoDifference(known, [3, 1])
        expectNoDifference(added, [4, 5, 6, 7, 8])
        #expect(throws: RenderingError.unmet(.capacity(9, limit: 8))) { try textures.number(of: Self.picture("ninth")) }
    }

    @Test func everyBodyHasALampEvenBelowTheHorizonAndAFifthHasNone() throws {
        var below = effect_sky_body.sun
        below.direction = packed_float3(SIMD3(0, -1, 0))
        let view = try EffectScene().views(of: SIMD2(4, 4), in: Self.frame).seen
        let counts = try ([[], [.sun, below]] as [[effect_sky_body]]).map { bodies in try Sky(bodies: bodies.map { body in Sky.Body(body) }).lamps(seen: view).count }
        expectNoDifference(counts, [0, 2])
        let error = #expect(throws: RenderingError.self) { try Sky(bodies: Array(repeating: Sky.Body(.sun), count: 5)).lamps(seen: view) }
        expectNoDifference(error?.refusal?.place, "bodies")
    }

    @Test func aFogThatFollowsThePictureReadsAllOfIt() throws {
        var fog = Sky.Fog(in: Self.picture("fog"))
        fog.follows = .highlights
        #expect(try Sky(fogs: [fog]).reach(in: Self.frame) == .whole)
    }
}
