internal import CoreFoundation
internal import CoreGraphics
internal import CustomDump
internal import Darwin
internal import DarwinExports
internal import DarwinExportsABI
private import Dispatch
internal import Foundation
internal import Testing
internal import notify
internal import os

// --- [FIXTURES] ------------------------------------------------------------------------

private struct BlockingCalls: SuiteTrait, TestScoping {
    let queue = DispatchSerialQueue(label: String(reflecting: Self.self))

    func provideScope(for _: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws(any Error) -> Void) async throws(any Error) {
        try await withTaskExecutorPreference(queue) { try await body() }
    }
}

private let integers: [(number: NSNumber, representation: IntegerRepresentation, bits: UInt64)] = [
    (0, .signed, 0), (42, .signed, 42), (-1, .signed, .max), (NSNumber(value: Int64.max), .signed, UInt64(Int64.max)), (NSNumber(value: UInt64(Int64.max) + 1), .unsigned, UInt64(Int64.max) + 1),
    (NSNumber(value: UInt64.max), .unsigned, .max), (NSNumber(value: 1.0), .invalid, 42)
]

private let malformed: [[UInt8]] = [[], Array("{".utf8), [0x7B, 0xFF]] + [UInt8.zero, .max].map { byte in Array(#"{"languages":[],"words":[]}"#.utf8) + [byte] }

private let refusedOptions: [(key: String, value: String)] = [
    ("level", #""Unknown""#), ("orientation", "0"), ("orientation", "9"), ("minimumTextHeightFraction", "1.5"), ("maximumCandidateCount", "0"), ("maximumCandidateCount", "11"),
    ("regionOfInterest", #"{"x":0.5,"y":0,"width":0.6,"height":1}"#), ("regionOfInterest", #"{"x":0,"y":0,"width":0,"height":1}"#)
]

private struct Refusal: Decodable {
    struct Failure: Decodable {
        private enum CodingKeys: String, CodingKey {
            case tag = "_tag"
            case reason
            case values
        }

        let tag: String
        let reason: String
        let values: [String]
    }

    private enum CodingKeys: String, CodingKey { case failure = "$error" }

    let failure: Failure
}

private func pixel() throws(any Error) -> CGImage {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = unsafe CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
    return try #require(context?.makeImage())
}

private func reply(_ call: (UnsafeMutablePointer<CFString?>) -> RecognitionStatus) -> (status: RecognitionStatus, text: String?) {
    withUnsafeTemporaryAllocation(of: CFString?.self, capacity: 1) { slot in
        let result = unsafe slot.baseAddress.unsafelyUnwrapped
        let status = unsafe call(result)
        return unsafe (status, result.move() as String?)
    }
}

private func refusal(of options: [UInt8], by recognize: (CGImage, Span<UInt8>, UnsafeMutablePointer<CFString?>) -> RecognitionStatus) throws(any Error) -> Refusal.Failure {
    let (image, bytes) = (try pixel(), options + [0xFF])
    let (status, text) = unsafe reply { result in unsafe recognize(image, bytes.span.extracting(droppingLast: 1), result) }
    expectNoDifference(status, .ready)
    return try JSONDecoder().decode(Refusal.self, from: Data(#require(text).utf8)).failure
}

private func waitForCompletion(_ descriptor: CInt, until deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(10))) throws(any Error) {
    let remaining = ContinuousClock.now.duration(to: deadline)
    try #require(remaining > .zero)
    var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    let count = unsafe poll(&event, 1, CInt((remaining / .milliseconds(1)).rounded(.up)))
    switch count {
    case -1 where errno == EINTR: try waitForCompletion(descriptor, until: deadline)
    default:
        try #require(count == CInt(1))
        try #require(event.revents & Int16(POLLIN | POLLHUP) != 0)
    }
}

private func expectEnd(_ descriptor: CInt) throws(any Error) {
    let flags = fcntl(descriptor, F_GETFL)
    try #require(flags >= 0)
    try #require(fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == CInt.zero)
    var byte: UInt8 = 0
    expectNoDifference(unsafe read(descriptor, &byte, 1), 0)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(BlockingCalls()) struct DarwinExportsTests {

    // --- [NUMBERS]

    @Test(arguments: [UInt64.zero, UInt64(Int64.max) + 1, .max]) func aCreatedNumberStaysAnInteger(value: UInt64) {
        let number = DarwinExportsABI.createNumber(value)
        #expect(!CFNumberIsFloatType(number))
        expectNoDifference((number as NSNumber).uint64Value, value)
    }

    @Test(arguments: integers) func anIntegerKeepsItsBitsAndItsSign(number: NSNumber, representation: IntegerRepresentation, bits: UInt64) {
        var read: UInt64 = 42
        expectNoDifference(unsafe DarwinExportsABI.readInteger(number as CFNumber, bits: &read), representation)
        expectNoDifference(read, bits)
    }

    // --- [LOGS_AND_NOTIFICATIONS]

    @Test func relayedAndPowerNotificationsReachAnOwnedDescriptor() async {
        await #expect(processExitsWith: .success) {
            let name = "com.example.power.\(UUID().uuidString)"
            var token: CInt = 0
            var descriptor: CInt = -1
            let status = unsafe notify_register_file_descriptor(name, &descriptor, 0, &token)
            try #require(status == UInt32(NOTIFY_STATUS_OK))
            defer { _ = notify_cancel(token) }
            func receive() throws(any Error) {
                try waitForCompletion(descriptor)
                var delivered: CInt = 0
                let count = unsafe read(descriptor, &delivered, MemoryLayout<CInt>.size)
                try #require(count == MemoryLayout<CInt>.size)
            }
            var bytes = name.utf8CString
            bytes.withUnsafeMutableBufferPointer { buffer in unsafe DarwinExportsABI.relayNotification(buffer.baseAddress) }
            try receive()
            let observation = unsafe DarwinExportsABI.observeLowPowerMode(notification: name)
            let retained = try unsafe #require(observation)
            defer { unsafe DarwinExportsABI.stopLowPowerModeObservation(retained) }
            NotificationCenter.default.post(ProcessInfo.PowerStateDidChangeMessage(), subject: ProcessInfo.processInfo)
            try receive()
        }
    }

    @Test func invalidTextOpensAndWritesNothing() throws(any Error) {
        let invalid: [CChar] = [-1, -2, 0]
        let opened = unsafe DarwinExportsABI.openUnifiedLog(subsystem: "DarwinExportsTests", category: "suite")
        let log = try unsafe #require(opened, "Expected an open unified log")
        defer { unsafe DarwinExportsABI.closeUnifiedLog(log) }
        let privacy = try #require(UnifiedLogPrivacy(rawValue: 255))
        let severity = OSLogType(rawValue: 255)
        expectNoDifference(unsafe DarwinExportsABI.openUnifiedLog(subsystem: invalid, category: "suite") == nil, true)
        expectNoDifference(unsafe DarwinExportsABI.openUnifiedLog(subsystem: "DarwinExportsTests", category: invalid) == nil, true)
        expectNoDifference(unsafe DarwinExportsABI.isUnifiedLogEnabled(log, severity: severity), false)
        expectNoDifference(unsafe DarwinExportsABI.writeUnifiedLog(log, severity: .info, message: invalid, privacy: .private), false)
        expectNoDifference(unsafe DarwinExportsABI.writeUnifiedLog(log, severity: severity, message: "text", privacy: .private), false)
        expectNoDifference(unsafe DarwinExportsABI.writeUnifiedLog(log, severity: .info, message: "text", privacy: privacy), false)
        expectNoDifference(unsafe DarwinExportsABI.observeLowPowerMode(notification: invalid) == nil, true)
        expectNoDifference(unsafe DarwinExportsABI.observeLowPowerMode(notification: "") == nil, true)
        DarwinExportsABI.closeUnifiedLog(nil)
        DarwinExportsABI.relayNotification(nil)
    }

    // --- [OPTIONS]

    @Test(arguments: malformed) func bytesThatAreNoOptionsNeverReachVision(options: [UInt8]) throws(any Error) {
        let refusals = try unsafe [refusal(of: options, by: DarwinExportsABI.recognizeText), refusal(of: options, by: DarwinExportsABI.recognizeDocument)]
        expectNoDifference(refusals.map(\.tag), ["DarwinExportsError", "DarwinExportsError"])
        expectNoDifference(refusals.map(\.reason), ["malformed", "malformed"])
    }

    @Test(arguments: [false, true]) func zeroCountIgnoresTheAddress(hasAddress: Bool) throws(any Error) {
        let image = try pixel()
        let bytes = Array(#"{"languages":[],"words":[]}"#.utf8)
        let replies = bytes.withUnsafeBufferPointer { buffer in
            let pointer = hasAddress ? buffer.baseAddress : nil
            return unsafe [
                reply { result in unsafe DarwinExportsABI.recognizeText(in: image, options: pointer, count: 0, result: result) },
                reply { result in unsafe DarwinExportsABI.recognizeDocument(in: image, options: pointer, count: 0, result: result) }
            ]
        }
        expectNoDifference(replies.map(\.status), [.ready, .ready])
        expectNoDifference(try replies.map { reply in try JSONDecoder().decode(Refusal.self, from: Data(#require(reply.text).utf8)).failure.reason }, ["malformed", "malformed"])
    }

    @Test func anOptionOfTheOtherOperationIsRefused() throws(any Error) {
        let refusals = try unsafe [
            refusal(of: Array(#"{"languages":[],"words":[],"detectsData":false}"#.utf8), by: DarwinExportsABI.recognizeText),
            refusal(of: Array(#"{"languages":[],"words":[],"level":"Fast"}"#.utf8), by: DarwinExportsABI.recognizeDocument)
        ]
        expectNoDifference(refusals.map(\.reason), ["malformed", "malformed"])
    }

    @Test(arguments: refusedOptions) func namesTheOptionItRefuses(key: String, value: String) throws(any Error) {
        let options = Array(#"{"languages":[],"words":[],"\#(key)":\#(value)}"#.utf8)
        let replies = try unsafe [refusal(of: options, by: DarwinExportsABI.recognizeText), refusal(of: options, by: DarwinExportsABI.recognizeDocument)]
        replies.forEach { refusal in
            expectNoDifference(refusal.reason, "malformed")
            #expect(refusal.values.contains { value in value.contains(key) }, "\(refusal.values)")
        }
    }

    // --- [REQUESTS]

    @Test(arguments: [false, true], [false, true]) func aRequestAnswersBeforeItsDescriptorEndsAndAgainAfterwards(document: Bool, closesReader: Bool) throws(any Error) {
        var completion: CInt = -1
        let started = try unsafe autoreleasepool {
            let (image, options) = (try pixel(), document ? Array("{".utf8) : [])
            return unsafe document
                ? DarwinExportsABI.startDocumentRecognition(in: image, options: options.span, completion: &completion)
                : DarwinExportsABI.startTextRecognition(in: image, options: options.span, completion: &completion)
        }
        let request = try unsafe #require(started)
        let text: String = try autoreleasepool {
            defer { unsafe DarwinExportsABI.closeRecognition(request) }
            let flags = fcntl(completion, F_GETFD)
            let reader = closesReader ? dup(completion) : completion
            defer { _ = close(reader) }
            let closed = closesReader ? close(completion) : 0
            try #require(reader >= 0)
            try #require(closed == CInt.zero)
            #expect(flags >= 0)
            #expect(flags & FD_CLOEXEC != 0)
            func copy() -> (status: RecognitionStatus, text: String?) { unsafe reply { result in unsafe DarwinExportsABI.copyRecognitionResult(of: request, to: result) } }
            let early = copy()
            try waitForCompletion(reader)
            let first = copy()
            try #require(first.status == RecognitionStatus.ready)
            expectNoDifference(early.status, early.text == nil ? .pending : .ready)
            expectNoDifference(early.text, early.status == .pending ? nil : first.text)
            try expectEnd(reader)
            let second = copy()
            expectNoDifference(second.status, .ready)
            expectNoDifference(second.text, first.text)
            return try #require(second.text)
        }
        expectNoDifference(try JSONDecoder().decode(Refusal.self, from: Data(text.utf8)).failure.reason, "malformed")
    }

    @Test func closingARequestStillEndsItsDescriptor() throws(any Error) {
        let (image, options) = (try pixel(), Array("{".utf8))
        var completion: CInt = -1
        let started = unsafe DarwinExportsABI.startDocumentRecognition(in: image, options: options.span, completion: &completion)
        let request = try unsafe #require(started)
        defer { _ = close(completion) }
        unsafe DarwinExportsABI.closeRecognition(request)
        try waitForCompletion(completion)
        try expectEnd(completion)
    }

    @Test func aRequestWithoutRoomForItsDescriptorSaysSo() async {
        await #expect(processExitsWith: .success) {
            let (image, options) = (try pixel(), Array("{".utf8))
            var limit = rlimit()
            try #require(unsafe getrlimit(RLIMIT_NOFILE, &limit) == 0)
            var none = rlimit(rlim_cur: 0, rlim_max: limit.rlim_max)
            let lowered = unsafe setrlimit(RLIMIT_NOFILE, &none)
            var completion: CInt = 7
            let request = unsafe DarwinExportsABI.startDocumentRecognition(in: image, options: options.span, completion: &completion)
            let code = errno
            let restored = unsafe setrlimit(RLIMIT_NOFILE, &limit)
            defer {
                switch unsafe request {
                case let request?:
                    unsafe DarwinExportsABI.closeRecognition(request)
                    _ = close(completion)
                case nil: ()
                }
            }
            try #require(restored == CInt.zero)
            try #require(lowered == CInt.zero)
            expectNoDifference(unsafe request == nil, true)
            expectNoDifference([completion, code], [-1, EMFILE])
        }
    }
}
