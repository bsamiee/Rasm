internal import CustomDump
internal import Foundation
internal import MaterialsLayout
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

@testable internal import Materials

// --- [FIXTURES] ------------------------------------------------------------------------

private let place = "formed[0].roughness"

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
            .follow(place, "across", response: curve).within(variant: "worn"), .set(place, 0.5).within(variant: "worn"), .respond(place, FieldResponse()).within(variant: "worn"))
        let resumed = try stopped.applying(.resume(place).within(variant: "worn"))
        #expect(base.control(at: place)?.following == [])
        try [(stopped, true), (resumed, false)].forEach { design, isHeld in
            let shown = try design.showing(variant: "worn")
            let control = try #require(shown.control(at: place))
            let following = try #require(control.following.first)
            #expect(following.isHeld == isHeld)
            #expect(following.response == FieldResponse())
            #expect(shown.fields[following.field].name == "across")
            #expect(control.lanes == [0.5])
        }
    }

    @Test func aNumberPastItsLimitsIsRefusedAtItsPlaceWithBoth() throws {
        let refused = #expect(throws: RenderingError.self) { try library.sheet(.set(place, 1.5)) }
        #expect(refused?.refusal?.reason == .outside(0...1))
        #expect(refused?.refusal?.value == 1.5)
        #expect(refused?.refusal?.place == place)
    }

    @Test func aControlThatFollowedNothingCannotResume() throws {
        let refused = #expect(throws: RenderingError.self) { try library.sheet(.resume(place)) }
        #expect(refused?.refusal?.reason == .absent)
        #expect(refused?.refusal?.place == place)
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
        let edit = MaterialDesign.Edit.set(place, 0.25).within(variant: "worn")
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

    private func sheet(showing picture: URL) throws -> MaterialDesign { try library.sheet(.field("tones", .picture(.file(picture, holds: .data))), .follow(place, "tones")) }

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

    // --- [QUEUES]

    @Test func whatNeedsTheGPUIsRefusedWithoutAQueue() async throws {
        let design = try library.sheet()
        await #expect(throws: RenderingError.unavailable(.commandQueue)) { try await design.program }
        await #expect(throws: RenderingError.unavailable(.commandQueue)) { try await MaterialScene([.init(.uniform(material_texel_unformed()), as: .plane)], in: library) }
        #expect(throws: RenderingError.unavailable(.commandQueue)) { try Studio(in: library) }
    }
}
