internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct TokenFieldTests {
    private let list = TokenList<Int>(limit: 3, label: { number in "\(number)" }, parse: { text in Int(text) })

    @Test(
        arguments: [
            (["1", " 2\n"], [], [1, 2], nil), (["1", "1"], [], [1], .repeated("1")), (["2"], [2], [], .repeated("2")), (["x", "4"], [], [4], .unreadable("x")), (["3", "4"], [1, 2], [3], .full(3))
        ] as [([String], [Int], [Int], TokenList<Int>.Refusal?)]) func aTokenIsReadOnceAndWithinTheLimit(texts: [String], tokens: [Int], kept: [Int], refusal: TokenList<Int>.Refusal?)
    {
        let result = list.admitting(texts.map(list.entry), after: tokens)
        expectNoDifference(result.entries.map(\.token), kept)
        expectNoDifference(result.refusal, refusal)
    }

    @Test(arguments: [("\u{FFFC}\u{FFFC}", [1, 2]), ("\u{FFFC}ab\u{FFFC}", [1, 3]), ("ab", []), ("", [])] as [(String, [Int])]) func textStillBeingTypedIsNoToken(text: String, expected: [Int]) throws
    {
        let entries = [1, 2, 3].map(TokenList<Int>.Entry.init(token:))
        let finished = try #require(list.finished(entries, in: text) as? [TokenList<Int>.Entry])
        expectNoDifference(finished.map(\.token), expected)
    }
}
