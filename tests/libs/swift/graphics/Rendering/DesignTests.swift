internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let source = #"{"size":{"width":4,"height":2,"unknown":true},"note":"kept","variants":{"wide":{"edits":{"size.width":8}},"tall":{"edits":{"size.height":9}}}}"#

private struct Row: Codable, Sendable {
    let name: String
    let size: Int
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DesignTests {
    private let design: Design

    init() throws { design = try Design(source) }

    @Test func anEditLeavesWhatItDoesNotNameAsItWas() throws {
        let edited = try design.applying(.write("size.width", 5), .move("size.height", to: "depth"), .remove("note"))
        let expected = try Design(#"{"size":{"width":5,"unknown":true},"depth":2,"variants":{"wide":{"edits":{"size.width":8}},"tall":{"edits":{"size.height":9}}}}"#)
        expectNoDifference(edited.content, expected.content)
    }

    @Test func rowsAreFoundByNameAndKeepWhatTheirTypeDoesNotRead() throws {
        let rows = try Design(#"{"rows":[{"name":"near","size":1,"own":"kept"},{"name":"far","size":2}]}"#)
        let turned = try rows.applying(.write("rows", [Row(name: "far", size: 2), Row(name: "near", size: 3)]))
        let named = try rows.applying(.write("rows.far.size", 5), .write("rows[]", Row(name: "new", size: 7)), .remove("rows[0]"))
        let texts = [#"{"rows":[{"name":"far","size":2},{"name":"near","size":3,"own":"kept"}]}"#, #"{"rows":[{"name":"far","size":5},{"name":"new","size":7}]}"#]
        let expected = try texts.map { text in try Design(text).content }
        expectNoDifference([turned.content, named.content], expected)
    }

    @Test func aVariantShowsItsEditsOverTheBaseAndKeepsTheOthers() throws {
        let shown = try design.showing(variant: "wide")
        expectNoDifference(try [shown.value(Int.self, at: "size.width"), shown.value(Int.self, at: "size.height")], [8, 2])
        expectNoDifference(shown.variants, ["tall", "wide"])
        expectNoDifference(Array(shown.changes(from: design).keys), ["size.width"])
        expectNoDifference(try design.keeping(shown, asVariant: "copy").showing(variant: "copy").value(Int.self, at: "size.width"), 8)
    }

    @Test(
        arguments: [
            [.write("variants.wide.edits", ["size.width": 9])], [.remove("variants.wide")], [.write("variants", [String: Int]())], [.move("variants.wide", to: "variants.broad")], [.remove("variants")]
        ] as [[Design.Edit]]) func anApprovedVariantRefusesEveryEditThatReachesIt(edits: [Design.Edit]) throws
    {
        let approved = try design.applying(.approve(variant: "wide", at: Date(timeIntervalSince1970: 1_000)))
        let refusal = try #require(throws: RenderingError.self) { try approved.applying(edits) }.refusal
        expectNoDifference([refusal?.place], ["variants.wide"])
        expectNoDifference(refusal?.approvedAt, Date(timeIntervalSince1970: 1_000))
        let cleared = try approved.applying([.approve(variant: "wide", at: nil)] + edits)
        #expect(cleared.approval(of: "wide") == nil)
    }

    @Test func anApprovalLeavesTheBaseAndTheOtherVariantsOpen() throws {
        let approved = try design.applying(.approve(variant: "wide", at: Date(timeIntervalSince1970: 1_000)))
        let edited = try approved.applying(.write("size.height", 3), .remove("variants.tall"))
        expectNoDifference(edited.variants, ["wide"])
        expectNoDifference(edited.approval(of: "wide"), Date(timeIntervalSince1970: 1_000))
        let refusal = try #require(throws: RenderingError.self) { try design.applying(.write("variants.wide.approved", -1)) }.refusal
        expectNoDifference(refusal?.place, "variants.wide.approved")
    }

    @Test func aPlaceTheDesignDoesNotStateIsNamed() throws {
        let edits: [Design.Edit] = [.remove("size.depth"), .copy("absent", to: "size"), .move("size.deeper", to: "size")]
        let refusals = edits.map { edit in #expect(throws: RenderingError.self) { try design.applying(edit) }?.refusal }
        expectNoDifference(refusals.map { refusal in refusal?.place }, ["size.depth", "absent", "size.deeper"])
        expectNoDifference(refusals.map { refusal in refusal?.reason }, [.absent, .absent, .absent])
    }
}
