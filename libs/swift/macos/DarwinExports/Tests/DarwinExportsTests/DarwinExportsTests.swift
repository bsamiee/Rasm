internal import CoreFoundation
internal import CoreGraphics
internal import CustomDump
internal import DarwinExports
internal import DarwinExportsABI
internal import Foundation
internal import Testing
internal import os

// --- [FIXTURES] ------------------------------------------------------------------------

private struct WireError: Decodable {
    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case reason
        case values
    }

    let tag: String
    let reason: String
    let values: [String]
}

private struct WireErrorEnvelope: Decodable {
    private enum CodingKeys: String, CodingKey { case error = "$error" }

    let error: WireError
}

private let refusedOptions: [(key: String, value: String)] = [
    ("level", #""Unknown""#), ("orientation", "0"), ("orientation", "9"), ("minimumTextHeightFraction", "1.5"), ("maximumCandidateCount", "0"), ("maximumCandidateCount", "11"),
    ("regionOfInterest", #"{"x":0.5,"y":0,"width":0.6,"height":1}"#), ("regionOfInterest", #"{"x":0,"y":0,"width":0,"height":1}"#)
]

private func recognitionError(for options: String, from recognize: (CGImage, Span<UInt8>, UnsafeMutablePointer<CFString?>) -> RecognitionStatus) throws -> WireError {
    let maybeContext = unsafe CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
    let context = try #require(maybeContext)
    let image = try #require(context.makeImage())
    let bytes = Array(options.utf8) + [0xFF]
    var result: CFString?
    let status = unsafe recognize(image, bytes.span.extracting(droppingLast: 1), &result)
    expectNoDifference(status, .ready)
    let json = try #require(result) as String
    return try JSONDecoder().decode(WireErrorEnvelope.self, from: Data(json.utf8)).error
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DarwinExportsTests {
    @Test(arguments: [(UInt64.zero, IntegerRepresentation.signed), (42, .signed), (UInt64(Int64.max) + 1, .unsigned), (.max, .unsigned)]) func cfNumberUInt64PreservesBounds(
        value: UInt64, representation: IntegerRepresentation
    ) {
        let number = DarwinExportsABI.createNumber(value)
        #expect(!CFNumberIsFloatType(number))
        expectNoDifference((number as NSNumber).uint64Value, value)
        var bits: UInt64 = 0
        let read = unsafe DarwinExportsABI.readInteger(number, bits: &bits)
        expectNoDifference(read, representation)
        expectNoDifference(bits, value)
    }

    @Test func unifiedLogRefusesInvalidSubsystemSeverityAndMessage() throws {
        let invalidUTF8: [CChar] = [-1, -2, 0]
        let rejectedNil: Bool = invalidUTF8.withUnsafeBufferPointer { subsystem in
            "suite".withCString { category in unsafe subsystem.baseAddress.map { base in unsafe DarwinExportsABI.openUnifiedLog(subsystem: base, category: category) == nil } ?? false }
        }
        #expect(rejectedNil)

        let maybeLog = "DarwinExportsTests".withCString { subsystem in "suite".withCString { category in unsafe DarwinExportsABI.openUnifiedLog(subsystem: subsystem, category: category) } }
        let log = try unsafe #require(maybeLog, "Expected an open unified log")
        let invalidEnabled = unsafe DarwinExportsABI.isUnifiedLogEnabled(log, severity: OSLogType(rawValue: 255))
        #expect(!invalidEnabled)
        let rejected = invalidUTF8.withUnsafeBufferPointer { bytes in unsafe bytes.baseAddress.map { unsafe !DarwinExportsABI.writeUnifiedLog(log, severity: .info, message: $0, privacy: .private) } }
        expectNoDifference(rejected, true)
        unsafe DarwinExportsABI.closeUnifiedLog(log)
        DarwinExportsABI.closeUnifiedLog(nil)
    }

    @Test func refusesTextOptionsThatAreNoJSONAndALanguageVisionReadsNone() throws {
        let truncated = try unsafe recognitionError(for: "{", from: DarwinExportsABI.recognizeText)
        let unsupported = try unsafe recognitionError(for: #"{"languages":["en-US","tlh"],"words":[]}"#, from: DarwinExportsABI.recognizeText)
        expectNoDifference([truncated, unsupported].map(\.tag), ["DarwinExportsError", "DarwinExportsError"])
        expectNoDifference([truncated, unsupported].map(\.reason), ["malformed", "unsupported"])
        expectNoDifference(unsupported.values, ["tlh"])
    }

    @Test(arguments: refusedOptions) func namesTheOptionItRefuses(key: String, value: String) throws {
        let error = try unsafe recognitionError(for: #"{"languages":[],"words":[],"\#(key)":\#(value)}"#, from: DarwinExportsABI.recognizeDocument)
        expectNoDifference(error.reason, "malformed")
        #expect(error.values.contains { value in value.contains(key) })
    }

    @Test func documentRecognitionRejectsEmbeddedNul() throws {
        let error = try unsafe recognitionError(for: #"{"languages":[],"words":[]}"# + "\0", from: DarwinExportsABI.recognizeDocument)
        #expect(error.tag == "DarwinExportsError")
        #expect(error.reason == "malformed")
    }
}
