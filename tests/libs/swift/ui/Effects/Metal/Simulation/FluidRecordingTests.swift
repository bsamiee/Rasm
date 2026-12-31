internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SchedulingLayout
internal import SimulationLayout
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private enum RecordingReply: Sendable {
    case snapshot(any MTLTexture, writing: scheduling_status = .done)
    case malformed(any MTLTexture, NSError, any MTLTexture)
    case reporting(scheduling_status, NSError)

    @TaskLocal static var current: RecordingReply?

    static func bind(_ symbols: borrowing NativeImage.Symbols) throws {
        let transfer: simulation_recording_transfer_function = { _, _, record, slots, reading, error in
            switch current {
            case .snapshot(let texture, let writing)?:
                let velocity = Int(simulation_fluid_role.velocity.rawValue)
                switch reading {
                case 1:
                    unsafe record.pointee.seconds = 2.5
                    unsafe slots[velocity] = Unmanaged.passRetained(texture as AnyObject).toOpaque()
                    return .done
                case 0:
                    let seconds = unsafe record.pointee.seconds
                    let addresses = (0..<Int(simulation_fluid_role.measures.rawValue)).map { index in unsafe slots[index].map { address in UInt(bitPattern: address) } }
                    let occupied = addresses.indices.filter { index in addresses[index] != nil }
                    #expect(seconds == 2.5)
                    expectNoDifference(occupied, [velocity])
                    #expect(addresses[velocity] == UInt(bitPattern: ObjectIdentifier(texture)))
                    unsafe record.pointee.seconds = 0
                    unsafe slots[velocity] = nil
                    return writing
                default: return .failed
                }
            case .malformed(let first, let middle, let last)?:
                unsafe slots[0] = Unmanaged.passRetained(first as AnyObject).toOpaque()
                unsafe slots[1] = Unmanaged.passRetained(middle).toOpaque()
                unsafe slots[2] = Unmanaged.passRetained(last as AnyObject).toOpaque()
                return .done
            case .reporting(let status, let report)?:
                unsafe error?.pointee = Unmanaged.passRetained(report).toOpaque()
                return status
            case nil: return .failed
            }
        }
        try unsafe symbols.bind("reply", to: transfer)
    }
}

private enum Provider: String, Codable {
    case matching
    case verifier
    case rejected
    case unverified
    case reexported

    private static let source = """
        #ifdef ACCEPTED
        uint32_t simulation_interface_verify(uint64_t digest) { record("verify"); return digest == ACCEPTED ? DONE : UNSUPPORTED; }
        #endif
        #ifdef TRANSFER
        uint32_t (*reply)(void*, const char*, void*, void**, uint32_t, void**);
        uint32_t simulation_recording_transfer(void* queue, const char* path, void* state, void** slots, uint32_t reading, void** error) {
            record(reading == 1 ? "read" : reading == 0 ? "write" : "unexpected");
            return reply ? reply(queue, path, state, slots, reading, error) : FAILED;
        }
        #endif
        """

    func built(in folder: URL, sharing other: NativeImage? = nil) async throws -> NativeImage {
        let digest = interfaceDigestForSimulationLayout
        let parts =
            switch self {
            case .matching: ["-DACCEPTED=\(digest)ULL", "-DTRANSFER"]
            case .verifier: ["-DACCEPTED=\(digest)ULL"]
            case .rejected: ["-DACCEPTED=\(digest ^ 1)ULL", "-DTRANSFER"]
            case .unverified, .reexported: ["-DTRANSFER"]
            }
        let statuses = ["-DDONE=\(scheduling_status.done.rawValue)", "-DUNSUPPORTED=\(scheduling_status.unsupported.rawValue)", "-DFAILED=\(scheduling_status.failed.rawValue)"]
        return try await NativeImage(named: rawValue, in: folder).built(from: Self.source, defining: parts + statuses, reexporting: other)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .temporaryFolder) struct FluidRecordingTests {
    @Test func aTransferAndItsVerifierMustBelongToTheSameImage() async throws {
        let folder = try TemporaryFolder.current.url
        let working = try await Provider.matching.built(in: folder)
        let verifier = try await Provider.verifier.built(in: folder)
        let variants: [Provider] = [.verifier, .rejected, .unverified, .reexported]
        try await variants.async.forEach { kind in
            let tested = try await kind == .verifier ? verifier : kind.built(in: folder, sharing: kind == .reexported ? verifier : nil)
            await #expect(processExitsWith: .success) { [kind = kind as Provider, working = working as NativeImage, verifier = verifier as NativeImage, tested = tested as NativeImage] in
                try await GPU.provide(.metal4) { gpu in
                    let destination = working.url.deletingLastPathComponent().appending(component: "destination.vdb")
                    let snapshot = try working.loaded(globally: false) { symbols in
                        try RecordingReply.bind(symbols)
                        return try RecordingReply.$current.withValue(.snapshot(gpu.device.texture(.rgba32Float, 2, 2))) { try Fluid.Snapshot.open(destination, on: gpu.queue, library: working.url) }
                    }
                    func refused(_ library: URL?, _ failure: RenderingError) {
                        #expect(throws: failure) { try Fluid.Snapshot.open(destination, on: gpu.queue, library: library) }
                        #expect(throws: failure) { try snapshot.keep(at: destination, on: gpu.queue, library: library) }
                        #expect(!FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)))
                    }
                    try verifier.loaded { _ in
                        switch kind {
                        case .verifier:
                            refused(destination, .unavailable(.simulation))
                            refused(nil, .functionNotFound(["simulation_recording_transfer"]))
                            refused(verifier.url, .functionNotFound(["simulation_recording_transfer"]))
                        case .rejected, .unverified, .reexported:
                            try tested.loaded { _ in
                                let failure = kind == .rejected ? RenderingError.operationFailed(.unsupported, nil) : .functionNotFound(["simulation_interface_verify"])
                                refused(nil, failure)
                                refused(tested.url, failure)
                            }
                            let expected = kind == .rejected ? ["open", "verify", "verify", "verify", "verify"] : ["open"]
                            expectNoDifference(try tested.calls, expected)
                        case .matching: Issue.record("The working image is local to the source snapshot")
                        }
                    }
                }
            }
        }
        expectNoDifference(try verifier.calls, Array(repeating: "open", count: variants.count))
    }

    @Test func everyReadAndWriteVerifiesTheImageAndKeepsSparseRolesInPlace() async throws {
        let image = try await Provider.matching.built(in: TemporaryFolder.current.url)
        await #expect(processExitsWith: .success) { [image = image as NativeImage] in
            try await GPU.provide(.metal4) { gpu in
                let file = image.url.appendingPathExtension("vdb")
                try image.loaded { symbols in
                    try RecordingReply.bind(symbols)
                    let velocity = try gpu.device.texture(.rgba32Float, 2, 2)
                    let snapshot = try RecordingReply.$current.withValue(.snapshot(velocity)) { try Fluid.Snapshot.open(file, on: gpu.queue) }
                    #expect(snapshot.time == 2.5)
                    #expect(snapshot.field(.velocity) != nil)
                    #expect(snapshot.field(.temperature) == nil)
                    RecordingReply.$current.withValue(.snapshot(velocity, writing: .failed)) {
                        #expect(throws: RenderingError.operationFailed(.failed, nil)) { try snapshot.keep(at: file, on: gpu.queue, library: image.url) }
                    }
                    #expect(snapshot.time == 2.5)
                    #expect(snapshot.field(.velocity) != nil)
                    try RecordingReply.$current.withValue(.snapshot(velocity)) { try snapshot.keep(at: file, on: gpu.queue) }
                    expectNoDifference(try image.calls, ["open", "verify", "read", "verify", "write", "verify", "write"])
                }
            }
        }
    }

    @Test func aMalformedMiddleSlotAndReportedErrorsReleaseEveryTransferredRetain() async throws {
        let image = try await Provider.matching.built(in: TemporaryFolder.current.url)
        await #expect(processExitsWith: .success) { [image = image as NativeImage] in
            try await GPU.provide(.metal4) { gpu in
                let file = image.url.appendingPathExtension("vdb")
                try image.loaded { symbols in
                    try RecordingReply.bind(symbols)
                    weak var first: (any MTLTexture)?
                    weak var middle: NSError?
                    weak var last: (any MTLTexture)?
                    try autoreleasepool {
                        let a = try gpu.device.texture(.rgba32Float, 2, 2)
                        let b = NSError(domain: "slot", code: 1)
                        let c = try gpu.device.texture(.rgba32Float, 2, 2)
                        (first, middle, last) = (a, b, c)
                        RecordingReply.$current.withValue(.malformed(a, b, c)) {
                            let error = #expect(throws: RenderingError.self) { try Fluid.Snapshot.open(file, on: gpu.queue) }
                            #expect(error?.refusal?.reason == .malformed)
                            #expect(error?.refusal?.row == 1)
                        }
                    }
                    #expect(first == nil)
                    #expect(middle == nil)
                    #expect(last == nil)
                    try [scheduling_status.done, .cancelled, .failed].forEach { status in
                        weak var borrowed: NSError?
                        try autoreleasepool {
                            let report = NSError(domain: "recording", code: Int(status.rawValue))
                            borrowed = report
                            try RecordingReply.$current.withValue(.reporting(status, report)) {
                                switch status {
                                case .done: _ = try Fluid.Snapshot.open(file, on: gpu.queue)
                                case .cancelled: #expect(throws: RenderingError.cancelled) { try Fluid.Snapshot.open(file, on: gpu.queue) }
                                default:
                                    let failure = #expect(throws: RenderingError.self) { try Fluid.Snapshot.open(file, on: gpu.queue) }
                                    switch failure {
                                    case .operationFailed(.failed, let original)?: #expect(original === report)
                                    default: Issue.record("The failing transfer lost its error")
                                    }
                                }
                            }
                        }
                        #expect(borrowed == nil)
                    }
                }
            }
        }
    }
}
