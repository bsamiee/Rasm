internal import Foundation
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct OneTimeCodeTests {
    @Test(arguments: [
        ("12-34 5678", OneTimeCodeFormat(), "123456"), ("abc42xyz", OneTimeCodeFormat(), "42"),
        ("A1-F9-CC", OneTimeCodeFormat(length: 4, allowed: CharacterSet(charactersIn: "0123456789ABCDEF")), "A1F9"), ("12", OneTimeCodeFormat(length: 0), "1")
    ]) func aPastedCodeKeepsItsAllowedCharacters(pasted: String, format: OneTimeCodeFormat, code: String) { #expect(format.normalized(pasted) == code) }

    @Test(arguments: [("654321", "123456"), ("65-43-21", "123456"), ("123456", ""), ("123 456", "12345")]) func aFullCodeOtherThanTheOneHeldIsSent(typed: String, held: String) {
        #expect(OneTimeCodeFormat().entry(typed, replacing: held).isComplete)
    }

    @Test(arguments: [("123456", "123456"), ("1234567", "123456"), ("12-34-56", "123456"), ("12345", ""), ("", "123456")]) func aCodeSentOnceOrShortOfItsLengthIsNot(typed: String, held: String) {
        #expect(!OneTimeCodeFormat().entry(typed, replacing: held).isComplete)
    }
}
