internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct TokenFieldTests {
    private let list = TokenList<Int>(limit: 3, label: { number in "\(number)" }, parse: { text in Int(text) })

    private func admitted(_ texts: [String], after tokens: [Int]) -> (tokens: [Int], refusal: TokenList<Int>.Refusal?) {
        let (entries, refusal) = list.admitting(texts.map(list.entry), after: tokens)
        return (entries.map(\.token), refusal)
    }

    @Test(
        arguments: [
            (["1", " 2\n"], [], [1, 2], nil), (["1", "1"], [], [1], .repeated("1")), (["2"], [2], [], .repeated("2")), (["x", "4"], [], [4], .unreadable("x")), (["3", "4"], [1, 2], [3], .full(3))
        ] as [([String], [Int], [Int], TokenList<Int>.Refusal?)]) func aTokenIsReadOnceAndWithinTheLimit(texts: [String], tokens: [Int], kept: [Int], refusal: TokenList<Int>.Refusal?)
    {
        let result = admitted(texts, after: tokens)
        expectNoDifference(result.tokens, kept)
        expectNoDifference(result.refusal, refusal)
    }

    @Test(arguments: [("\u{FFFC}\u{FFFC}", [1, 2]), ("\u{FFFC}ab\u{FFFC}", [1, 3]), ("ab", []), ("", [])] as [(String, [Int])]) func textStillBeingTypedIsNoToken(text: String, expected: [Int]) {
        let entries: [Any] = [1, 2, 3].map { number in TokenList<Int>.Entry(token: number) }
        expectNoDifference(list.finished(entries, in: text).compactMap { entry in (entry as? TokenList<Int>.Entry)?.token }, expected)
    }
}
