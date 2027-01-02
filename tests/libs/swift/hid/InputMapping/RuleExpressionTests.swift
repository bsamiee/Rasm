internal import Foundation
internal import Testing

@testable internal import InputMapping

// --- [TESTS] ---------------------------------------------------------------------------

struct RuleExpressionTests {
    @Test func aSourceCompilesOnceAndAnswersForEachContext() throws {
        let expression = try RuleExpression("(count + 2) * 3 + (held ? 1 : 0)")
        #expect(expression.evaluate(in: RuleContext(variables: ["count": 1, "held": .boolean(true)])) == 10)
        #expect(expression.evaluate(in: RuleContext(variables: ["count": 1])) == 9)
        #expect(expression.evaluate(in: RuleContext()) == 6)
        #expect(expression.evaluate(in: RuleContext(variables: ["count": 1]), binding: ["count": 4]) == 18)
    }

    @Test func aNameEndingInStringReadsTextAndEveryOtherNameReadsANumber() throws {
        let expression = try RuleExpression("role_string ilike 'ax*' ? level : -1")
        #expect(expression.evaluate(in: RuleContext(variables: ["role_string": .string("AXButton"), "level": 3])) == 3)
        #expect(expression.evaluate(in: RuleContext(variables: ["role_string": 7, "level": 3])) == -1)
        #expect(expression.evaluate(in: RuleContext(variables: ["role_string": .string("AXButton"), "level": .string("high")])) == 0)
    }

    @Test(arguments: ["layer", "Layer", "LAYER"]) func aNameMatchesAVariableWhateverItsCase(name: String) throws {
        let expression = try RuleExpression("Layer + 1")
        #expect(expression.evaluate(in: RuleContext(variables: [name: 2])) == 3)
    }

    @Test func factsOfTheContextAnswerUnderTheirNames() throws { #expect(try RuleExpression("system.now.milliseconds + 5").evaluate(in: RuleContext(milliseconds: 23)) == 28) }

    @Test func aMalformedSourceIsRefusedWhereItBreaks() {
        #expect(throws: InputMappingError.self) { try RuleExpression("") }
        let refused = #expect(throws: InputMappingError.self) { try RuleExpression("count + )") }
        let breaksAtTheParenthesis =
            switch refused {
            case .invalidExpression(let fault)?: fault.offset == 8 && fault.message.contains(")")
            case .missingRule?, .invalidPattern?, .expressionsUnavailable?, nil: false
            }
        #expect(breaksAtTheParenthesis)
    }

    @Test(arguments: ["0 / 0", "var x := 0; while (x < 1) { x -= 1; }; x;", "var v[2] := {1, 2}; v[count + 5]"]) func anExpressionWithoutARealValueAnswersNothing(source: String) throws {
        #expect(try RuleExpression(source).evaluate(in: RuleContext()) == nil)
    }

    @Test func aConstantAnswersItselfAndAnExpressionIsStoredAsItsSource() throws {
        let constant = RuleExpression(constant: 7)
        let written = try RuleExpression("count * 2")
        let stored = try JSONDecoder().decode(RuleExpression.self, from: JSONEncoder().encode(written))
        #expect(constant.source == "7")
        #expect(constant.evaluate(in: RuleContext()) == 7)
        #expect(stored == written)
        #expect(stored.evaluate(in: RuleContext(variables: ["count": 4])) == 8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(RuleExpression.self, from: Data(#""count + )""#.utf8)) }
    }
}
