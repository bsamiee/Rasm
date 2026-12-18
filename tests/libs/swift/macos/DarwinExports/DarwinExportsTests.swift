internal import CoreFoundation
internal import CoreGraphics
internal import CoreText
internal import CustomDump
internal import DarwinExports
internal import DarwinExportsABI
internal import Foundation
internal import Testing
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

private func recognize<Response: Decodable>(_ image: CGImage, options: String, invoke: (CGImage, UnsafePointer<UInt8>, Int, UnsafeMutablePointer<CFString?>) -> RecognitionStatus) throws -> Response {
    var result: CFString?
    let bytes = Array(options.utf8) + [0xFF]
    try bytes.withUnsafeBufferPointer { storage in
        let pointer = try unsafe #require(storage.baseAddress)
        let status = unsafe invoke(image, pointer, storage.count - 1, &result)
        expectNoDifference(status, .ready)
    }
    let json = try #require(result) as String
    return try JSONDecoder().decode(Response.self, from: Data(json.utf8))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct DarwinExportsTests {
    @Test(arguments: [(UInt64.zero, IntegerRepresentation.signed), (42, .signed), (UInt64(Int64.max) + 1, .unsigned), (.max, .unsigned)]) func cfNumberUInt64PreservesBounds(
        value: UInt64, representation: IntegerRepresentation
    ) throws {
        var result: CFNumber?
        unsafe DarwinExportsABI.createUnsignedNumber(value, &result)
        let number = try #require(result)
        #expect(!CFNumberIsFloatType(number))
        expectNoDifference((number as NSNumber).uint64Value, value)
        var bits: UInt64 = 0
        let read = unsafe DarwinExportsABI.readInteger(number, &bits)
        expectNoDifference(read, representation)
        expectNoDifference(bits, value)
    }

    @Test func unifiedLogRefusesInvalidSubsystemSeverityAndMessage() throws {
        let invalidUTF8: [CChar] = [-1, -2, 0]
        let rejectedNil: Bool = invalidUTF8.withUnsafeBufferPointer { subsystem in
            "suite".withCString { category in unsafe subsystem.baseAddress.map { base in unsafe DarwinExportsABI.openUnifiedLog(base, category) == nil } ?? false }
        }
        #expect(rejectedNil)

        let maybeLog = "DarwinExportsTests".withCString { subsystem in "suite".withCString { category in unsafe DarwinExportsABI.openUnifiedLog(subsystem, category) } }
        let log = try unsafe #require(maybeLog, "Expected an open unified log")
        let invalidEnabled = unsafe DarwinExportsABI.isUnifiedLogEnabled(log, OSLogType(rawValue: 255))
        #expect(!invalidEnabled)
        let rejected = invalidUTF8.withUnsafeBufferPointer { bytes in unsafe bytes.baseAddress.map { unsafe !DarwinExportsABI.writeUnifiedLog(log, .info, $0, .private) } }
        expectNoDifference(rejected, true)
        unsafe DarwinExportsABI.closeUnifiedLog(log)
        DarwinExportsABI.closeUnifiedLog(nil)
    }

    @Test func recognizesSmallTextWithinTheCountedBuffer() throws {
        let image = try renderTextImage("RASM 2026", height: 1600)
        let document: DocumentResult = try unsafe recognize(image, options: #"{"languages":["en-US"],"words":["RASM"]}"#, invoke: DarwinExportsABI.recognizeDocument)
        #expect(document.documents.contains { $0.text.transcript.contains("RASM") })
    }

    @Test(arguments: [TextRecognitionLevel.accurate, .fast]) func recognizesRenderedText(level: TextRecognitionLevel) throws {
        let image = try renderTextImage("RASM 2026")
        let transcripts: [Transcript] = try unsafe recognize(image, options: #"{"languages":["en-US"],"words":["RASM"],"level":"\#(level.rawValue)"}"#, invoke: DarwinExportsABI.recognizeText)
        #expect(transcripts.contains { $0.text.contains("RASM") })
    }

    @Test(arguments: [("{", "malformed"), (#"{"languages":["en-US"],"words":[],"level":"Unknown"}"#, "malformed"), (#"{"languages":["xx-Unsupported"],"words":[],"level":"Accurate"}"#, "unsupported")])
    func reportsInvalidTextOptions(options: String, reason: String) throws {
        let image = try renderTextImage("Scan")
        let envelope: WireErrorEnvelope = try unsafe recognize(image, options: options, invoke: DarwinExportsABI.recognizeText)
        #expect(envelope.error.tag == "DarwinExportsError")
        #expect(envelope.error.reason == reason)
    }

    @Test func documentRecognitionRejectsEmbeddedNul() throws {
        let image = try renderTextImage("Scan")
        let options = #"{"languages":[],"words":[]}"# + "\0"
        let envelope: WireErrorEnvelope = try unsafe recognize(image, options: options, invoke: DarwinExportsABI.recognizeDocument)
        #expect(envelope.error.tag == "DarwinExportsError")
        #expect(envelope.error.reason == "malformed")
    }

    @Test func matchesRequestedLanguagesByCodeAndScriptAmongTheSupportedOnes() {
        let supported = ["en-US", "fr-FR", "zh-Hans"].map(Locale.Language.init(identifier:))
        let requested = ["en-US", "tlh", "zh-Hant", "zh-Hans"].map(Locale.Language.init(identifier:))
        let result = VisionRecognizer.matchLanguages(requested, against: supported)
        expectNoDifference(result.matched, [supported[0], supported[2]])
        expectNoDifference(result.unmatched, [requested[1], requested[2]])
    }
}
