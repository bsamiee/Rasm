internal import CoreFoundation
internal import CoreGraphics
internal import CoreText
internal import CustomDump
internal import DarwinExports
internal import DarwinExportsABI
internal import Foundation
internal import Testing
internal import Vision
internal import VisionRecognition
internal import os

// --- [MODELS] --------------------------------------------------------------------------

private struct WireErrorEnvelope: Decodable {
    let error: WireError

    private enum CodingKeys: String, CodingKey { case error = "$error" }
}

private struct WireError: Decodable {
    let tag: String
    let reason: String

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case reason
    }
}

private struct DocumentResult: Decodable {
    struct Container: Decodable {
        struct Text: Decodable { let transcript: String }
        let text: Text
    }

    let documents: [Container]
}

private struct Transcript: Decodable { let text: String }

// --- [OPERATIONS] ----------------------------------------------------------------------

private func renderTextImage(_ text: String, height: Int = 160) throws -> CGImage {
    let width = 640
    let space = CGColorSpaceCreateDeviceRGB()
    let maybeContext = unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
    let context = try #require(maybeContext)
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Helvetica" as CFString, 48, nil)
    let attributes: [NSAttributedString.Key: Any] = [
        kCTFontAttributeName as NSAttributedString.Key: font, kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    context.textPosition = CGPoint(x: 32, y: 60)
    CTLineDraw(line, context)
    return try #require(context.makeImage())
}

private func recognizeJSON(_ image: CGImage, options: String, invoke: (CGImage, UnsafePointer<UInt8>, Int, UnsafeMutablePointer<CFString?>) -> RecognitionStatus) throws -> String {
    let bytes = Array(options.utf8) + [0]
    var result: CFString?
    try bytes.withUnsafeBufferPointer { storage in
        let pointer = try unsafe #require(storage.baseAddress)
        let status = unsafe invoke(image, pointer, storage.count - 1, &result)
        expectNoDifference(status, .ready)
    }
    return try #require(result) as String
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@Suite("DarwinExports") struct DarwinExportsTests {
    @Test("CFNumber UInt64 export preserves full unsigned 64-bit bounds") func cfNumberUInt64PreservesBounds() throws {
        let values: [UInt64] = [0, 42, UInt64(Int64.max) + 1, UInt64.max]
        try values.forEach { expected in
            var result: CFNumber?
            unsafe DarwinExportsABI.createUnsignedNumber(expected, &result)
            let number = try #require(result)
            expectNoDifference(CFGetTypeID(number), CFNumberGetTypeID())
            #expect(!CFNumberIsFloatType(number))
            expectNoDifference((number as NSNumber).uint64Value, expected)
            var bits: UInt64 = 0
            let representation = unsafe DarwinExportsABI.readInteger(number, &bits)
            let expectedTag: IntegerRepresentation = expected > UInt64(Int64.max) ? .unsigned : .signed
            expectNoDifference(representation, expectedTag)
            expectNoDifference(bits, expected)
        }
    }

    @Test("Host low power mode export matches the current Foundation state") func lowPowerModeMatchesFoundation() {
        #expect(DarwinExportsABI.readLowPowerMode() == ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    @Test("Unified log exports open, check severity, write, and close cleanly") func unifiedLogLifecycle() throws {
        let invalidUTF8: [CChar] = [-1, -2, 0]
        let rejectedNil: Bool = invalidUTF8.withUnsafeBufferPointer { subsystem in
            "suite".withCString { category in unsafe subsystem.baseAddress.map { base in unsafe DarwinExportsABI.openUnifiedLog(base, category) == nil } ?? false }
        }
        #expect(rejectedNil)

        let subsystem = "DarwinExportsTests"
        let category = "suite"
        let native = OSLog(subsystem: subsystem, category: category)
        let maybeLog = subsystem.withCString { subsystem in category.withCString { category in unsafe DarwinExportsABI.openUnifiedLog(subsystem, category) } }
        let log = try unsafe #require(maybeLog, "Expected an open unified log")
        [OSLogType.default, .info, .debug, .error, .fault].forEach { severity in
            let enabled = unsafe DarwinExportsABI.isUnifiedLogEnabled(log, severity)
            #expect(enabled == native.isEnabled(type: severity))
        }
        let invalidEnabled = unsafe DarwinExportsABI.isUnifiedLogEnabled(log, OSLogType(rawValue: 255))
        #expect(!invalidEnabled)
        let written = "darwin exports smoke log".withCString { message in unsafe DarwinExportsABI.writeUnifiedLog(log, .info, message, .private) }
        #expect(written)
        unsafe DarwinExportsABI.closeUnifiedLog(log)
        DarwinExportsABI.closeUnifiedLog(nil)
    }

    @Test("Document recognition ABI preserves small text and DarwinExportsError envelopes") func documentRecognitionABI() throws {
        let image = try renderTextImage("RASM 2026", height: 1600)

        let malformedJSON = try unsafe recognizeJSON(image, options: "{", invoke: DarwinExportsABI.recognizeDocument)
        let malformed = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(malformedJSON.utf8))
        expectNoDifference(malformed.error.tag, "DarwinExportsError")
        expectNoDifference(malformed.error.reason, "malformed")

        let unsupportedJSON = try unsafe recognizeJSON(image, options: #"{"languages":["xx-Unsupported"],"words":[]}"#, invoke: DarwinExportsABI.recognizeDocument)
        let unsupported = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(unsupportedJSON.utf8))
        expectNoDifference(unsupported.error.tag, "DarwinExportsError")
        expectNoDifference(unsupported.error.reason, "unsupported")

        let validJSON = try unsafe recognizeJSON(image, options: #"{"languages":["en-US"],"words":["RASM"]}"#, invoke: DarwinExportsABI.recognizeDocument)
        let document = try JSONDecoder().decode(DocumentResult.self, from: Data(validJSON.utf8))
        #expect(document.documents.contains { $0.text.transcript.contains("RASM") })
    }

    @Test("Text recognition ABI recognizes rendered text and validates options") func textRecognitionRecognizesRenderedText() throws {
        let image = try renderTextImage("RASM 2026")
        try ["Accurate", "Fast"].forEach { level in
            let answerJSON = try unsafe recognizeJSON(image, options: #"{"languages":["en-US"],"words":["RASM"],"level":"\#(level)"}"#, invoke: DarwinExportsABI.recognizeText)
            let transcripts = try JSONDecoder().decode([Transcript].self, from: Data(answerJSON.utf8))
            let hasExpectedText = transcripts.contains { entry in entry.text.contains("RASM") }
            #expect(hasExpectedText)
        }

        let malformedJSON = try unsafe recognizeJSON(image, options: "{", invoke: DarwinExportsABI.recognizeText)
        let malformed = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(malformedJSON.utf8))
        expectNoDifference(malformed.error.tag, "DarwinExportsError")
        expectNoDifference(malformed.error.reason, "malformed")

        let unsupportedJSON = try unsafe recognizeJSON(image, options: #"{"languages":["xx-Unsupported"],"words":[],"level":"Accurate"}"#, invoke: DarwinExportsABI.recognizeText)
        let unsupported = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(unsupportedJSON.utf8))
        expectNoDifference(unsupported.error.tag, "DarwinExportsError")
        expectNoDifference(unsupported.error.reason, "unsupported")

        let badLevelJSON = try unsafe recognizeJSON(image, options: #"{"languages":["en-US"],"words":[],"level":"Unknown"}"#, invoke: DarwinExportsABI.recognizeText)
        let badLevel = try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(badLevelJSON.utf8))
        expectNoDifference(badLevel.error.tag, "DarwinExportsError")
        expectNoDifference(badLevel.error.reason, "malformed")
    }

    @Test("RecognizeDocumentsRequest language matcher separates supported and unsupported locales") func languageMatcherSeparatesLocales() {
        let unsupported = Locale.Language(identifier: "tlh")
        let result = RecognizeDocumentsRequest.recognitionLanguages(for: [Locale.Language(identifier: "en-US"), unsupported])
        expectNoDifference(result.matched.count, 1)
        expectNoDifference(result.unmatched, [unsupported])
        let supported = RecognizeDocumentsRequest().supportedRecognitionLanguages
        let scripts = ["zh-Hans", "zh-Hant"].map(Locale.Language.init(identifier:))
        scripts.forEach { language in
            let matched = RecognizeDocumentsRequest.recognitionLanguages(for: [language])
            let candidates = supported.filter { candidate in
                candidate.languageCode == language.languageCode && Locale.Language(identifier: candidate.maximalIdentifier).script == Locale.Language(identifier: language.maximalIdentifier).script
            }
            expectNoDifference(matched.unmatched, candidates.isEmpty ? [language] : [])
            #expect(matched.matched.allSatisfy(candidates.contains))
        }
    }
}
