internal import CustomDump
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Rendering
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectStatementTests {
    private static func nested() -> some DrawnEffect {
        let slope = Following.linear(start: .leading, end: .trailing)
        let inner = Emboss().varying(\effect_emboss.strength, following: slope)
        let middle = inner.limited(mix: 0.5).varying(\effect_emboss.gray, following: slope).varying(\effect_emboss.midpoint, following: slope)
        return middle.limited(mix: 0.25).varying(\effect_emboss.radius, following: slope)
    }

    @Test func aFollowerStatesTheLimitsItEnclosesAndReadsBack() throws {
        let effect = Self.nested()
        let stated: JSONValue = try effect.statement(by: DesignParts.effects([:]))
        let followers = try #require(stated["following"]?.list)
        let counts: [JSONValue?] = followers.map { follower in follower["after"] }
        expectNoDifference(counts, [nil, .integer(1), .integer(1), .integer(2)])
        let read = try JSONDecoder().decode(type(of: effect), from: JSONEncoder().encode(stated))
        expectNoDifference(try read.statement(by: DesignParts.effects([:])), stated)
    }

    @Test(arguments: [.integer(0), .integer(3), .number(1.5), .null, .string("1")] as [JSONValue]) func aCountOutOfOrderOrNoWholeNumberIsRefusedAtItsFollower(count: JSONValue) throws {
        let effect = Self.nested()
        let stated: JSONValue = try effect.statement(by: DesignParts.effects([:]))
        let followers = try #require(stated["following"]?.list)
        let changed: [JSONValue] = Array(followers.dropLast()) + [followers[3].stating(["after": count])]
        let text = try JSONEncoder().encode(stated.stating(["following": .array(changed)]))
        let error = #expect(throws: RenderingError.self) { try JSONDecoder().decode(type(of: effect), from: text) }
        expectNoDifference(error?.refusal?.place, "following[3].after")
    }
}
