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
    }

    let tag: String
    let reason: String
}

private struct WireErrorEnvelope: Decodable {
    private enum CodingKeys: String, CodingKey { case error = "$error" }

    let error: WireError
}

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

    @Test(arguments: [("{", "malformed"), (#"{"languages":["en-US"],"words":[],"level":"Unknown"}"#, "malformed"), (#"{"languages":["xx-Unsupported"],"words":[],"level":"Accurate"}"#, "unsupported")])
    func reportsInvalidTextOptions(options: String, reason: String) throws {
        let error = try unsafe recognitionError(for: options, from: DarwinExportsABI.recognizeText)
        #expect(error.tag == "DarwinExportsError")
        #expect(error.reason == reason)
    }

    @Test func documentRecognitionRejectsEmbeddedNul() throws {
        let error = try unsafe recognitionError(for: #"{"languages":[],"words":[]}"# + "\0", from: DarwinExportsABI.recognizeDocument)
        #expect(error.tag == "DarwinExportsError")
        #expect(error.reason == "malformed")
    }
}
