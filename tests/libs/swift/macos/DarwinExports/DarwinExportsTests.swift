import CoreFoundation
import CoreGraphics
import CoreText
import CustomDump
@testable import DarwinExports
import DarwinExportsABI
import Encoding
import Foundation
import Testing
import Vision

// --- [MODELS] --------------------------------------------------------------------------

private struct WireErrorEnvelope: Decodable {
    let error: WireError

    private enum CodingKeys: String, CodingKey {
        case error = "$error"
    }
}

private struct WireError: Decodable {
    let tag: String
    let subject: String
    let reason: String

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case subject, reason
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func renderTextImage(_ text: String) throws -> CGImage {
    let width = 640
    let height = 160
    let space = CGColorSpaceCreateDeviceRGB()
    let maybeContext = unsafe CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
    )
    let context = try #require(maybeContext)
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Helvetica" as CFString, 48, nil)
    let attributes: [NSAttributedString.Key: Any] = [
        kCTFontAttributeName as NSAttributedString.Key: font,
        kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 0, green: 0, blue: 0, alpha: 1),
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    context.textPosition = CGPoint(x: 32, y: 60)
    CTLineDraw(line, context)
    return try #require(context.makeImage())
}

private func recognizeJSON(_ image: CGImage, options: String, invoke: (UnsafeRawPointer, UnsafePointer<CChar>) -> UnsafeMutableRawPointer?) throws -> String {
    let opaque = unsafe Unmanaged.passUnretained(image).toOpaque()
    let result: String? = options.withCString { pointer in
        guard let raw = unsafe invoke(opaque, pointer) else { return nil }
        return unsafe Unmanaged<CFString>.fromOpaque(raw).takeRetainedValue() as String
    }
    return try #require(result)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@Suite("DarwinExports")
struct DarwinExportsTests {
    @Test("CFNumber UInt64 export preserves full unsigned 64-bit bounds")
    func cfNumberUInt64PreservesBounds() {
        for expected: UInt64 in [0, 42, UInt64(Int64.max) + 1, UInt64.max] {
            let raw = unsafe rasm_cf_number_create_uint64(expected)
            let number = unsafe Unmanaged<CFNumber>.fromOpaque(raw).takeRetainedValue()
            expectNoDifference(CFGetTypeID(number), CFNumberGetTypeID())
            #expect(!CFNumberIsFloatType(number))
            expectNoDifference((number as NSNumber).uint64Value, expected)
            var signedValue: Int64 = 0
            let converted = unsafe CFNumberGetValue(number, .sInt64Type, &signedValue)
            let exceedsSigned = expected > UInt64(Int64.max)
            #expect(converted || exceedsSigned)
            let actual = UInt64(bitPattern: signedValue)
            expectNoDifference(actual, expected)
        }
    }

    @Test("Host low power mode export returns a binary byte")
    func lowPowerModeReturnsBinaryByte() {
        let value = rasm_host_low_power_mode_read()
        let isBinary = value == 0 || value == 1
        #expect(isBinary)
    }

    @Test("Unified log exports open, check severity, write, and close cleanly")
    func unifiedLogLifecycle() {
        let invalidUTF8: [CChar] = [-1, -2, 0]
        let rejectedNil: Bool = invalidUTF8.withUnsafeBufferPointer { subsystem in
            "suite".withCString { category in
                unsafe subsystem.baseAddress.map { base in unsafe rasm_log_open(base, category) == nil } ?? false
            }
        }
        #expect(rejectedNil)

        let maybeLog: OpaquePointer? = "com.rasm.darwin-exports.tests".withCString { subsystem in
            "suite".withCString { category in
                unsafe rasm_log_open(subsystem, category)
            }
        }
        guard let log = unsafe maybeLog else {
            Issue.record("Expected non-null rasm_log handle")
            return
        }
        for severity: UInt8 in 0...4 {
            let enabled = unsafe rasm_log_enabled(log, severity)
            let isBinary = enabled == 0 || enabled == 1
            #expect(isBinary)
        }
        let invalidEnabled = unsafe rasm_log_enabled(log, 255)
        expectNoDifference(invalidEnabled, 0)
        "darwin exports smoke log".withCString { message in
            unsafe rasm_log_write(log, 1, message)
        }
        unsafe rasm_log_close(log)
        rasm_log_close(nil)
    }

    @Test("Document recognition ABI encodes blocks and DarwinExportsError envelopes")
    func documentRecognitionABI() throws {
        let image = try renderTextImage("RASM 2026")

        let malformedJSON = try unsafe recognizeJSON(image, options: "{", invoke: rasm_recognize_document)
        let malformed = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(malformedJSON.utf8))
        expectNoDifference(malformed.error.tag, "DarwinExportsError")
        expectNoDifference(malformed.error.reason, "malformed")

        let unsupportedJSON = try unsafe recognizeJSON(image, options: #"{"languages":["xx-Unsupported"],"words":[]}"#, invoke: rasm_recognize_document)
        let unsupported = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(unsupportedJSON.utf8))
        expectNoDifference(unsupported.error.tag, "DarwinExportsError")
        expectNoDifference(unsupported.error.reason, "unsupported")

        let validJSON = try unsafe recognizeJSON(image, options: #"{"languages":["en-US"],"words":["RASM"]}"#, invoke: rasm_recognize_document)
        let document = try JSONDecoder().decode(JSONValue.self, from: Data(validJSON.utf8))
        guard case .object(let fields) = document, case .array(let blocks) = fields["blocks"], !blocks.isEmpty else {
            Issue.record("Expected document object with non-empty blocks array, got: \(validJSON)")
            return
        }
        let hasExpectedText = validJSON.contains("RASM")
        #expect(hasExpectedText)
    }

    @Test("Text recognition ABI recognizes rendered text and validates options")
    func textRecognitionRecognizesRenderedText() throws {
        let image = try renderTextImage("RASM 2026")
        for level in ["Accurate", "Fast"] {
            let answerJSON = try unsafe recognizeJSON(image, options: #"{"languages":["en-US"],"words":["RASM"],"level":"\#(level)"}"#, invoke: rasm_recognize_text)
            let decoded = try JSONDecoder().decode([JSONValue].self, from: Data(answerJSON.utf8))
            let transcripts: [String] = decoded.compactMap { entry in
                guard case .object(let fields) = entry, case .string(let text) = fields["text"] else { return nil }
                return text
            }
            let hasExpectedText = transcripts.contains { text in text.contains("RASM") }
            #expect(hasExpectedText)
        }

        let malformedJSON = try unsafe recognizeJSON(image, options: "{", invoke: rasm_recognize_text)
        let malformed = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(malformedJSON.utf8))
        expectNoDifference(malformed.error.tag, "DarwinExportsError")
        expectNoDifference(malformed.error.reason, "malformed")

        let unsupportedJSON = try unsafe recognizeJSON(image, options: #"{"languages":["xx-Unsupported"],"words":[],"level":"Accurate"}"#, invoke: rasm_recognize_text)
        let unsupported = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(unsupportedJSON.utf8))
        expectNoDifference(unsupported.error.tag, "DarwinExportsError")
        expectNoDifference(unsupported.error.reason, "unsupported")

        let badLevelJSON = try unsafe recognizeJSON(image, options: #"{"languages":["en-US"],"words":[],"level":"Unknown"}"#, invoke: rasm_recognize_text)
        let badLevel = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(badLevelJSON.utf8))
        expectNoDifference(badLevel.error.tag, "DarwinExportsError")
        expectNoDifference(badLevel.error.reason, "malformed")
    }

    @Test("RecognizeDocumentsRequest language matcher separates supported and unsupported locales")
    func languageMatcherSeparatesLocales() {
        let unsupported = Locale.Language(identifier: "tlh")
        let result = RecognizeDocumentsRequest.recognitionLanguages(for: [
            Locale.Language(identifier: "en-US"),
            unsupported,
        ])
        expectNoDifference(result.matched.count, 1)
        expectNoDifference(result.unmatched, [unsupported])
    }
}
