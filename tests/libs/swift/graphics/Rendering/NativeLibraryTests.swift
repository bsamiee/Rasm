internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Denoising
internal import Foundation
internal import SchedulingLayout
internal import Subprocess
internal import System
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let unreadable = RenderingError.functionNotFound(["denoising_interface_read"])

struct Provider: Codable {
    enum Kind: String, Codable {
        case complete
        case rejecting
        case unreadable
        case unverified
        case reexporting
        case absent

        fileprivate var parts: [String] {
            switch self {
            case .complete: ["-DACCEPTED=7", "-DREADER"]
            case .rejecting: ["-DACCEPTED=8", "-DREADER"]
            case .unreadable, .reexporting: ["-DACCEPTED=7"]
            case .unverified: ["-DREADER"]
            case .absent: []
            }
        }
    }

    private static let source = """
        #include <stdint.h>
        #include <stdio.h>
        static void record(const char* call) { FILE* const calls = fopen(CALLS, "a"); fprintf(calls, "%s\\n", call); fclose(calls); }
        __attribute__((constructor)) static void opened(void) { record("open"); }
        #ifdef ACCEPTED
        int32_t denoising_interface_verify(uint64_t digest) { record("verify"); return digest == ACCEPTED ? DONE : UNSUPPORTED; }
        #endif
        #ifdef READER
        static void destroy(void* filter) { record("destroy"); }
        const void* denoising_interface_read(void) { static void* const operations[4] = {destroy, destroy, destroy, destroy}; record("read"); return operations; }
        #endif
        """

    let url: URL
    var path: String { url.path(percentEncoded: false) }
    private var log: URL { url.appendingPathExtension("calls") }

    var calls: [String] { get throws { try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init) } }

    fileprivate static func built(_ kind: Kind, in folder: URL, sharing complete: Self? = nil) async throws -> Self {
        let image = Self(url: folder.appending(component: "\(kind.rawValue).dylib"))
        switch kind {
        case .absent: return image
        default: break
        }
        try Data().write(to: image.log)
        let statuses = ["-DDONE=\(scheduling_status.done.rawValue)", "-DUNSUPPORTED=\(scheduling_status.unsupported.rawValue)", "-DCALLS=\"\(image.log.path(percentEncoded: false))\""]
        let shared = complete.map { complete in ["-Xlinker", "-reexport_library", "-Xlinker", complete.path] } ?? []
        let output = ["-dynamiclib", "-x", "c", "-", "-install_name", image.path, "-o", image.path]
        let compiled = try await run(.path("/usr/bin/clang"), arguments: .init(kind.parts + statuses + output + shared), input: .string(source), output: .discarded, error: .string(limit: 4_096))
        try #require(compiled.terminationStatus.isSuccess, "\(compiled.standardError)")
        return image
    }

    fileprivate static func interface(in paths: [String?]) throws(RenderingError) -> (library: NativeLibrary, table: denoising_interface) {
        try unsafe NativeLibrary.interface(
            "denoising", for: .denoiser, in: paths, verifier: denoising_interface_verifier.self, reader: denoising_interface_reader.self, verify: { $0(7) }, read: { unsafe $0().pointee })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct NativeLibraryTests {
    private func images(_ kinds: [Provider.Kind]) async throws -> [Provider] {
        let folder = try TemporaryFolder.current.url
        let complete = try await kinds.contains(.reexporting) ? Provider.built(.complete, in: folder) : nil
        return try await kinds.concurrentMap { kind in
            switch (kind, complete) {
            case (.complete, let image?): image
            case (.reexporting, let image?): try await Provider.built(kind, in: folder, sharing: image)
            default: try await Provider.built(kind, in: folder)
            }
        }
    }

    @Test func theFirstImageHoldingAVerifierAndItsOwnReaderIsUsedAndNoneAfterItOpens() async throws {
        let images = try await images([.rejecting, .unreadable, .reexporting, .complete, .unverified])
        let loaded = try Provider.interface(in: images.map(\.path))
        withExtendedLifetime(loaded.library) { loaded.table.filter_destroy(nil) }
        expectNoDifference(try images.map { image in try image.calls }, [["open", "verify"], ["open", "verify"], ["open", "verify"], ["open", "open", "verify", "read", "destroy"], []])
    }

    @Test func reversingTwoBrokenProvidersChangesWhichFailureIsReported() async throws {
        let paths = try await images([.rejecting, .unreadable]).map(\.path)
        #expect(throws: RenderingError.operationFailed(.unsupported, nil)) { try Provider.interface(in: paths).library }
        #expect(throws: unreadable) { try Provider.interface(in: Array(paths.reversed())).library }
    }

    @Test(arguments: [
        ([.absent, .reexporting], unreadable), ([.unverified], .functionNotFound(["denoising_interface_verify"])), ([.absent], .unavailable(.denoiser))
    ] as [([Provider.Kind], RenderingError)]) func aSearchThatFindsNoneReportsTheFirstImageThatOpened(kinds: [Provider.Kind], failure: RenderingError) async throws
    {
        let paths = try await images(kinds).map(\.path)
        #expect(throws: failure) { try Provider.interface(in: paths).library }
    }

    @Test func aLibraryFoundInTheProcessStaysLoadedAfterItsOpenerCloses() async throws {
        let image = try await Provider.built(.complete, in: TemporaryFolder.current.url)
        await #expect(processExitsWith: .success) { [image = image as Provider] in
            #expect(throws: RenderingError.unavailable(.denoiser)) { try Provider.interface(in: [nil]).library }
            let absent = try unsafe NativeLibrary.resolve("absent_interface_verify", as: denoising_interface_verifier.self, in: nil, for: .denoiser)
            #expect(absent == nil)
            let opened = unsafe dlopen(image.path, RTLD_NOW | RTLD_GLOBAL)
            let loaded = try Provider.interface(in: [nil])
            #expect(unsafe dlclose(opened) == 0)
            withExtendedLifetime(loaded.library) { loaded.table.filter_destroy(nil) }
            #expect(try image.calls == ["open", "verify", "read", "destroy"])
        }
    }
}
