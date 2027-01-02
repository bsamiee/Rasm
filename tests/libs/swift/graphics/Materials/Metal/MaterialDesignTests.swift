internal import CustomDump
internal import Foundation
internal import MaterialsLayout
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

@testable internal import Materials

// --- [FIXTURES] ------------------------------------------------------------------------

extension MaterialDesign.Control {
    fileprivate var lanes: [Double]? {
        switch value {
        case .numbers(let numbers): numbers
        default: nil
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct MaterialDesignTests {
    private let library: MaterialLibrary

    init() throws { library = try .built() }

    // --- [FOLLOWERS]

    @Test func aFollowerStoppedInAVariantResumesItsSourceWithTheResponseGivenSince() throws {
        let curve = FieldResponse(knots: [.init(0, 0.25), .init(1, 0.75)], blend: .step, measure: .area)
        let base = try library.sheet()
        let stopped = try base.applying(
            .follow(sheetRoughness, "across", response: curve).within(variant: "worn"), .set(sheetRoughness, 0.5).within(variant: "worn"),
            .respond(sheetRoughness, FieldResponse()).within(variant: "worn"))
        let resumed = try stopped.applying(.resume(sheetRoughness).within(variant: "worn"))
        #expect(base.control(at: sheetRoughness)?.following == [])
        try [(stopped, true), (resumed, false)].forEach { design, isHeld in
            let shown = try design.showing(variant: "worn")
            let control = try #require(shown.control(at: sheetRoughness))
            let following = try #require(control.following.first)
            #expect(following.isHeld == isHeld)
            #expect(following.response == FieldResponse())
            #expect(shown.fields[following.field].name == "across")
            #expect(control.lanes == [0.5])
        }
    }

    @Test func aStoppedFollowerReopensWithTheNewLaneAndReach() throws {
        let original = try library.sheet(.follow(sheetRoughness, "across"))
        let paused = try original.applying(.set(sheetRoughness, 0.25), .source(sheetRoughness, lane: .y), .source(sheetRoughness, reach: .surface))
        let reopened = try MaterialDesign(paused.text, in: library)
        let resumed = try reopened.applying(.resume(sheetRoughness))
        try [(reopened, true), (resumed, false)].forEach { design, isHeld in
            let source = try #require(design.control(at: sheetRoughness)?.following.first)
            #expect(source.isHeld == isHeld)
            #expect(source.lane == .y)
            #expect(source.reach == .surface)
            #expect(design.fields[source.field].name == "across")
        }
        #expect(original.control(at: sheetRoughness)?.following.first?.isHeld == false)
    }

    @Test(arguments: [1.5, nil]) func invalidEditsIdentifyTheControlAndValue(value: Double?) throws {
        let edit = value.map { MaterialDesign.Edit.set(sheetRoughness, $0) } ?? .resume(sheetRoughness)
        let refused = try #require(throws: RenderingError.self) { try library.sheet(edit) }.refusal
        #expect(refused?.reason == (value == nil ? .absent : .outside(0...1)))
        #expect(refused?.value == value)
        #expect(refused?.place == sheetRoughness)
    }

    // --- [LISTINGS]

    @Test func independentListingsKeepTheirOwnProfilesAndOnlyIdenticalClaimsMerge() throws {
        func profile(_ suffix: String, at index: Int) throws -> Listing {
            let content = #"{"profiles":{"ink":[{"suffix":"\#(suffix)","channels":["base.0"]}]}}"#
            return try Listing(.bytes(Data(content.utf8)), at: index)
        }
        let empty = try Listing(.bytes(Data("{}".utf8)), at: 0)
        let first = try profile("red", at: 1)
        let other = try profile("blue", at: 2)
        let reopened = try profile("red", at: 3)
        let held = try [empty, first].merged("profiles", \.profiles)
        #expect(held["ink"]?.first?.suffix == "red")
        #expect(try [empty, other].merged("profiles", \.profiles)["ink"]?.first?.suffix == "blue")
        #expect(try [first, reopened].merged("profiles", \.profiles) == held)
        let conflict = try #require(throws: RenderingError.self) { try [empty, first, other].merged("profiles", \.profiles) }.refusal
        #expect(conflict?.reason == .repeated)
        #expect(conflict?.place == "profiles.ink")
        #expect(try [reopened].merged("profiles", \.profiles) == held)
    }

    // --- [TEXTURES]

    @Test func theLastRepresentableShareBeforeOneStillNeedsAnotherPart() async throws {
        let steps = Recorded<Double>()
        try await library.advance(reporting: nil) { _, _, share, _ in
            let next = steps.elements.isEmpty ? Double(1).nextDown : 1
            steps.append(next)
            unsafe share.pointee = next
            return .done
        }
        #expect(steps.elements == [Double(1).nextDown, 1])
    }

    @Test(arguments: [false, true]) func onlyTheBestSampleOfEachLaneEarnsCreditInFileOrder(reversed: Bool) throws {
        let tint = TextureProfile.Lane(.coat, index: 1)
        let weight = TextureProfile.Lane(.coat, index: 3)
        let files: [TextureProfile.File] = [
            .init("Weight", [weight]), .init("Color", [tint], isColor: true, depth: .sixteen), .init("Eight", [tint]), .init("Tint", [tint], depth: .sixteen),
            .init("Other", [.init(.coat, index: 3, isInverted: true)]), .init("Z", [tint], depth: .sixteen)
        ]
        var high = material_texel_unformed()
        high.surface.coat = SIMD4(repeating: 1)
        let profile = TextureProfile("Glaze", reversed ? Array(files.reversed()) : files)
        let packing = try packing(profile, upTo: high)
        let credit = try #require(packing.credits.first { credit in credit.channel.property == .coat })
        expectNoDifference(credit.files, reversed ? ["Tint", "Weight"] : ["Weight", "Tint"])
    }

    @Test(arguments: [([0], 3), ([0, 2], 2), ([1, 2], 1), ([0, 1], 0), ([0, 1, 2], 0)] as [([Int], UInt8)]) func aNormalRecoversOnlyTheSlopesItsComponentsDetermine(lanes: [Int], missing: UInt8) throws
    {
        var high = material_texel_unformed()
        high.slope = packed_float2(x: 0.75, y: 1)
        let normal = TextureProfile.File("Normal", lanes.map { lane in .init(.geometry_normal, index: lane) }, depth: .sixteen)
        let packing = try packing(TextureProfile("Surface", [normal]), upTo: high)
        let index = try #require(packing.credits.firstIndex { credit in credit.channel.property == .slope })
        var lost = packing.credits.map(\.lost)
        packing.compare(high, losing: &lost)
        #expect(lost[index] == missing)
    }

    private func packing(_ profile: TextureProfile, upTo high: material_texel) throws -> TextureProfile.Packing {
        let domain = MaterialProgram.Domain(placement: material_placement(), width: 2, height: 1)
        let measure = material_measure(least: material_texel_unformed(), most: high, varying: .max)
        return try TextureProfile.Packing(profile, of: MaterialFindings(measure, over: domain, in: library), fitting: [:])
    }

    // --- [CHANGES]

    @Test func aDesignOpenedAgainDiffersOnlyWhereItWasEdited() throws {
        let design = try library.sheet()
        let again = try MaterialDesign(design.text, in: library)
        expectNoDifference(try again.changes(from: design), [])
        expectNoDifference(try again.applying(.set("formed[0].specular", 0.5, 0.25, 0.125, 1)).changes(from: design), ["formed[0].specular"])
        let other = try MaterialLibrary.built().sheet()
        #expect(throws: RenderingError.unmet(.sameLibrary)) { try design.changes(from: other) }
    }

    @Test func anApprovedVariantTakesNoEditUntilItsApprovalIsWithdrawn() throws {
        let date = Date(timeIntervalSince1970: 1_735_689_600)
        let edit = MaterialDesign.Edit.set(sheetRoughness, 0.25).within(variant: "worn")
        let approved = try library.sheet(edit, .approve(variant: "worn", at: date))
        expectNoDifference(approved.variants.map(\.approvedAt), [date])
        let refused = #expect(throws: RenderingError.self) { try approved.applying(edit) }
        #expect(refused?.refusal?.reason == .approved)
        #expect(refused?.refusal?.approvedAt == date)
        let withdrawn = try approved.applying(.approve(variant: "worn", at: nil))
        expectNoDifference(withdrawn.variants.map(\.approvedAt), [nil])
        #expect(throws: Never.self) { try withdrawn.applying(edit) }
    }

    // --- [PICTURES]

    @Test(.temporaryFolder) func aPictureReplacedUnderItsDateIsReadAgain() throws {
        let picture = try TemporaryFolder.current.url.appending(component: "tones.png")
        let date = [FileAttributeKey.modificationDate: Date(timeIntervalSince1970: 1_735_689_600)]
        func replace(with text: String) throws {
            try Data(text.utf8).write(to: picture, options: .atomic)
            try FileManager.default.setAttributes(date, ofItemAtPath: picture.path(percentEncoded: false))
        }
        try replace(with: "red.")
        let design = try sheet(showing: picture)
        let revision = design.compilationRevision
        #expect(design.compilationRevision == revision)
        try replace(with: "blue")
        let next = design.compilationRevision
        #expect(next != revision)
        #expect(design.reloadImages() != next)
    }

    @Test(.temporaryFolder) func aGatheredDesignTakesItsPicturesAlong() async throws {
        let folder = try TemporaryFolder.current.url
        let (picture, home, moved) = (folder.appending(component: "tones.png"), folder.appending(component: "home"), folder.appending(component: "moved"))
        try Data("tones".utf8).write(to: picture)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try await sheet(showing: picture).write(to: home.appending(component: "sheet.json"), gatheringPictures: true)
        try FileManager.default.removeItem(at: picture)
        try FileManager.default.moveItem(at: home, to: moved)
        let gathered = try #require(try MaterialDesign(contentsOf: moved.appending(component: "sheet.json"), in: library).images.first?.url)
        expectNoDifference(try Data(contentsOf: gathered), Data("tones".utf8))
    }

    private func sheet(showing picture: URL) throws -> MaterialDesign { try library.sheet(.field("tones", .picture(.file(picture, holds: .data))), .follow(sheetRoughness, "tones")) }

    // --- [QUEUES]

    @Test(.temporaryFolder) func aDesignWithoutAQueueListsItsPicturesButNeverResolvesThem() throws {
        let picture = try TemporaryFolder.current.url.appending(component: "tones.png")
        let design = try sheet(showing: picture)
        expectNoDifference(design.images.map(\.url), [picture])
        #expect(throws: RenderingError.unavailable(.commandQueue)) { try MaterialProgram(design) { _ throws(RenderingError) in throw .unmet(.requiredInput) } }
    }

    @Test func whatNeedsTheGPUIsRefusedWithoutAQueue() async throws {
        let design = try library.sheet()
        await #expect(throws: RenderingError.unavailable(.commandQueue)) { try await design.program }
        await #expect(throws: RenderingError.unavailable(.commandQueue)) { try await MaterialScene([.init(.uniform(material_texel_unformed()), as: .plane)], in: library) }
        #expect(throws: RenderingError.unavailable(.commandQueue)) { try Studio(in: library) }
    }
}
