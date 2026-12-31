internal import CoreFoundation
internal import CoreGraphics
internal import CustomDump
internal import Darwin
internal import DarwinExports
internal import DarwinExportsABI
internal import Foundation
internal import Testing
internal import os

// --- [FIXTURES] ------------------------------------------------------------------------

private let integers: [(number: NSNumber, representation: IntegerRepresentation, bits: UInt64)] = [
    (0, .signed, 0), (42, .signed, 42), (-1, .signed, .max), (NSNumber(value: Int64.max), .signed, UInt64(Int64.max)), (NSNumber(value: UInt64(Int64.max) + 1), .unsigned, UInt64(Int64.max) + 1),
    (NSNumber(value: UInt64.max), .unsigned, .max), (NSNumber(value: 1.0), .invalid, 7)
]

private let malformed: [[UInt8]] = [[], Array("{".utf8), [0x7B, 0xFF], Array(#"{"languages":[],"words":[]}"#.utf8) + [0]]

private let refusedOptions: [(key: String, value: String)] = [
    ("level", #""Unknown""#), ("orientation", "0"), ("orientation", "9"), ("minimumTextHeightFraction", "1.5"), ("maximumCandidateCount", "0"), ("maximumCandidateCount", "11"),
    ("regionOfInterest", #"{"x":0.5,"y":0,"width":0.6,"height":1}"#), ("regionOfInterest", #"{"x":0,"y":0,"width":0,"height":1}"#)
]

private struct Refusal: Decodable, Equatable {
    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case reason
        case values
    }

    private enum EnvelopeKeys: String, CodingKey { case error = "$error" }

    let tag: String
    let reason: String
    let values: [String]

    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: EnvelopeKeys.self).nestedContainer(keyedBy: CodingKeys.self, forKey: .error)
        (tag, reason, values) = try (fields.decode(String.self, forKey: .tag), fields.decode(String.self, forKey: .reason), fields.decode([String].self, forKey: .values))
    }
}

private func pixel() throws -> CGImage {
    let context = unsafe CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
    return try #require(context?.makeImage())
}

private func reply(_ call: (UnsafeMutablePointer<CFString?>) -> RecognitionStatus) -> (status: RecognitionStatus, text: String?) {
    unsafe withUnsafeTemporaryAllocation(of: CFString?.self, capacity: 1) { slot in
        let result = unsafe slot.baseAddress.unsafelyUnwrapped
        let status = unsafe call(result)
        return unsafe (status, result.move() as String?)
    }
}

private func refusal(of options: [UInt8], by recognize: (CGImage, Span<UInt8>, UnsafeMutablePointer<CFString?>) -> RecognitionStatus) throws -> Refusal {
    let (image, bytes) = (try pixel(), options + [0xFF])
    let (status, text) = unsafe reply { result in unsafe recognize(image, bytes.span.extracting(droppingLast: 1), result) }
    expectNoDifference(status, .ready)
    return try JSONDecoder().decode(Refusal.self, from: Data(#require(text).utf8))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DarwinExportsTests {

    // --- [NUMBERS]

    @Test(arguments: [UInt64.zero, UInt64(Int64.max) + 1, .max]) func aCreatedNumberStaysAnInteger(value: UInt64) {
        let number = DarwinExportsABI.createNumber(value)
        #expect(!CFNumberIsFloatType(number))
        expectNoDifference((number as NSNumber).uint64Value, value)
    }

    @Test(arguments: integers) func anIntegerKeepsItsBitsAndItsSign(number: NSNumber, representation: IntegerRepresentation, bits: UInt64) {
        var read: UInt64 = 7
        expectNoDifference(unsafe DarwinExportsABI.readInteger(number as CFNumber, bits: &read), representation)
        expectNoDifference(read, bits)
    }

    // --- [LOGS_AND_NOTIFICATIONS]

    @Test func invalidTextOpensAndWritesNothing() throws {
        let invalid: [CChar] = [-1, -2, 0]
        let opened = unsafe DarwinExportsABI.openUnifiedLog(subsystem: "DarwinExportsTests", category: "suite")
        let log = try unsafe #require(opened, "Expected an open unified log")
        defer { unsafe DarwinExportsABI.closeUnifiedLog(log) }
        let refused = unsafe [
            DarwinExportsABI.openUnifiedLog(subsystem: invalid, category: "suite") == nil, DarwinExportsABI.openUnifiedLog(subsystem: "DarwinExportsTests", category: invalid) == nil,
            !DarwinExportsABI.isUnifiedLogEnabled(log, severity: OSLogType(rawValue: 255)), !DarwinExportsABI.writeUnifiedLog(log, severity: .info, message: invalid, privacy: .private),
            !DarwinExportsABI.writeUnifiedLog(log, severity: OSLogType(rawValue: 255), message: "text", privacy: .private),
            !DarwinExportsABI.writeUnifiedLog(log, severity: .info, message: "text", privacy: UnifiedLogPrivacy(rawValue: 255) ?? .private),
            DarwinExportsABI.observeLowPowerMode(notification: invalid) == nil, DarwinExportsABI.observeLowPowerMode(notification: "") == nil
        ]
        expectNoDifference(refused, Array(repeating: true, count: refused.count))
        DarwinExportsABI.closeUnifiedLog(nil)
        unsafe DarwinExportsABI.relayNotification(nil)
    }

    // --- [OPTIONS]

    @Test(arguments: malformed) func bytesThatAreNoOptionsNeverReachVision(options: [UInt8]) throws {
        let refusals = try unsafe [refusal(of: options, by: DarwinExportsABI.recognizeText), refusal(of: options, by: DarwinExportsABI.recognizeDocument)]
        expectNoDifference(refusals.map(\.tag), ["DarwinExportsError", "DarwinExportsError"])
        expectNoDifference(refusals.map(\.reason), ["malformed", "malformed"])
    }

    @Test func noAddressForNoBytesIsAnEmptyRequest() throws {
        let image = try pixel()
        let replies = unsafe [
            reply { result in unsafe DarwinExportsABI.recognizeText(in: image, options: nil, count: 0, result: result) },
            reply { result in unsafe DarwinExportsABI.recognizeDocument(in: image, options: nil, count: 0, result: result) }
        ]
        expectNoDifference(replies.map(\.status), [.ready, .ready])
        expectNoDifference(try replies.map { reply in try JSONDecoder().decode(Refusal.self, from: Data(#require(reply.text).utf8)).reason }, ["malformed", "malformed"])
    }

    @Test func anOptionOfTheOtherOperationIsRefused() throws {
        let refusals = try unsafe [
            refusal(of: Array(#"{"languages":[],"words":[],"detectsData":false}"#.utf8), by: DarwinExportsABI.recognizeText),
            refusal(of: Array(#"{"languages":[],"words":[],"level":"Fast"}"#.utf8), by: DarwinExportsABI.recognizeDocument)
        ]
        expectNoDifference(refusals.map(\.reason), ["malformed", "malformed"])
    }

    @Test(arguments: refusedOptions) func namesTheOptionItRefuses(key: String, value: String) throws {
        let refusal = try unsafe refusal(of: Array(#"{"languages":[],"words":[],"\#(key)":\#(value)}"#.utf8), by: DarwinExportsABI.recognizeDocument)
        expectNoDifference(refusal.reason, "malformed")
        #expect(refusal.values.contains { value in value.contains(key) }, "\(refusal.values)")
    }

    // --- [REQUESTS]

    @Test func aRequestAnswersBeforeItsDescriptorEndsAndAgainAfterwards() throws {
        let (image, options) = (try pixel(), Array("{".utf8))
        var completion: CInt = -1
        let started = unsafe DarwinExportsABI.startTextRecognition(in: image, options: options.span, completion: &completion)
        let request = try unsafe #require(started)
        defer { _ = close(completion) }
        var ready = pollfd(fd: completion, events: Int16(POLLIN), revents: 0)
        let signalled = unsafe poll(&ready, 1, 10_000)
        try #require(signalled == 1, "The request never ended")
        let first = unsafe reply { result in unsafe DarwinExportsABI.copyRecognitionResult(of: request, to: result) }
        var byte: UInt8 = 0
        expectNoDifference(unsafe read(completion, &byte, 1), 0)
        let second = unsafe reply { result in unsafe DarwinExportsABI.copyRecognitionResult(of: request, to: result) }
        unsafe DarwinExportsABI.closeRecognition(request)
        expectNoDifference([first.status, second.status], [.ready, .ready])
        expectNoDifference(second.text, first.text)
        expectNoDifference(try JSONDecoder().decode(Refusal.self, from: Data(#require(second.text).utf8)).reason, "malformed")
    }

    @Test func closingARequestStillEndsItsDescriptor() throws {
        let (image, options) = (try pixel(), Array("{".utf8))
        var completion: CInt = -1
        let started = unsafe DarwinExportsABI.startDocumentRecognition(in: image, options: options.span, completion: &completion)
        let request = try unsafe #require(started)
        defer { _ = close(completion) }
        unsafe DarwinExportsABI.closeRecognition(request)
        var ended = pollfd(fd: completion, events: Int16(POLLIN), revents: 0)
        expectNoDifference(unsafe poll(&ended, 1, 10_000), 1)
        var byte: UInt8 = 0
        expectNoDifference(unsafe read(completion, &byte, 1), 0)
    }

    @Test func aRequestWithoutRoomForItsDescriptorSaysSo() async {
        await #expect(processExitsWith: .success) {
            let (image, options) = (try pixel(), Array("{".utf8))
            var limit = rlimit()
            try #require(unsafe getrlimit(RLIMIT_NOFILE, &limit) == 0)
            var none = rlimit(rlim_cur: 0, rlim_max: limit.rlim_max)
            try #require(unsafe setrlimit(RLIMIT_NOFILE, &none) == 0)
            var completion: CInt = 7
            let request = unsafe DarwinExportsABI.startDocumentRecognition(in: image, options: options.span, completion: &completion)
            let code = errno
            try #require(unsafe setrlimit(RLIMIT_NOFILE, &limit) == 0)
            expectNoDifference(unsafe request == nil, true)
            expectNoDifference([completion, code], [-1, EMFILE])
        }
    }
}
