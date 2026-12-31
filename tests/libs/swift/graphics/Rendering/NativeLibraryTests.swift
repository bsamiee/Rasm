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

    let path: String

    var calls: [String] { (try? String(contentsOfFile: path + ".calls", encoding: .utf8).split(separator: "\n").map(String.init)) ?? [] }

    fileprivate static func built(_ kind: Kind, in folder: URL, sharing complete: Self? = nil) async throws -> Self {
        let image = Self(path: folder.appending(component: "\(kind.rawValue).dylib").path(percentEncoded: false))
        let source = folder.appending(component: "\(kind.rawValue).c")
        try Data(Self.source.utf8).write(to: source)
        let statuses = ["-DDONE=\(scheduling_status.done.rawValue)", "-DUNSUPPORTED=\(scheduling_status.unsupported.rawValue)", "-DCALLS=\"\(image.path).calls\""]
        let shared = kind == .reexporting ? complete.map { complete in ["-Wl,-reexport_library,\(complete.path)"] } ?? [] : []
        let output = ["-dynamiclib", source.path(percentEncoded: false), "-install_name", image.path, "-o", image.path]
        let compiled = try await kind == .absent ? nil : run(.path("/usr/bin/clang"), arguments: .init(kind.parts + statuses + output + shared), output: .discarded, error: .string(limit: 4_096))
        try #require(compiled?.terminationStatus.isSuccess != false, "\(compiled?.standardError ?? "")")
        return image
    }

    fileprivate static func interface(in paths: [String?]) throws(RenderingError) -> (library: NativeLibrary, table: denoising_interface) {
        try unsafe NativeLibrary.interface(
            "denoising", for: .denoiser, in: paths, verifier: denoising_interface_verifier.self, reader: denoising_interface_reader.self, verify: { $0(7) }, read: { unsafe $0().pointee })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct NativeLibraryTests {
    private func images(_ kinds: Provider.Kind...) async throws -> [Provider] { try await images(kinds) }

    private func images(_ kinds: [Provider.Kind]) async throws -> [Provider] {
        let folder = try TemporaryFolder.current.url
        let complete = try await Provider.built(.complete, in: folder)
        return try await kinds.concurrentMap { kind in try await kind == .complete ? complete : Provider.built(kind, in: folder, sharing: complete) }
    }

    @Test func theFirstImageHoldingAVerifierAndItsOwnReaderIsUsedAndNoneAfterItOpens() async throws {
        let images = try await images(.rejecting, .unreadable, .reexporting, .complete, .unverified)
        let loaded = try Provider.interface(in: images.map(\.path))
        withExtendedLifetime(loaded.library) { loaded.table.filter_destroy(nil) }
        expectNoDifference(images.map(\.calls), [["open", "verify"], ["open", "verify"], ["open", "verify"], ["open", "open", "verify", "read", "destroy"], []])
    }

    @Test(
        arguments: [
            ([.rejecting, .unreadable], .operationFailed(.unsupported, nil)), ([.unreadable, .rejecting], unreadable), ([.absent, .reexporting], unreadable),
            ([.unverified], .functionNotFound(["denoising_interface_verify"])), ([.absent], .unavailable(.denoiser))
        ] as [([Provider.Kind], RenderingError)]) func aSearchThatFindsNoneReportsTheFirstImageThatOpened(kinds: [Provider.Kind], failure: RenderingError) async throws
    {
        let paths = try await images(kinds).map(\.path)
        #expect(throws: failure) { try Provider.interface(in: paths).library }
    }

    @Test func aLibraryFoundInTheProcessStaysLoadedAfterItsOpenerCloses() async throws {
        let image = try await images(.complete)[0]
        await #expect(processExitsWith: .success) { [image = image as Provider] in
            #expect(throws: RenderingError.unavailable(.denoiser)) { try Provider.interface(in: [nil]).library }
            let absent = try unsafe NativeLibrary.resolve("absent_interface_verify", as: denoising_interface_verifier.self, in: nil, for: .denoiser)
            #expect(absent == nil)
            let opened = unsafe dlopen(image.path, RTLD_NOW | RTLD_GLOBAL)
            let loaded = try Provider.interface(in: [nil])
            #expect(unsafe dlclose(opened) == 0)
            withExtendedLifetime(loaded.library) { loaded.table.filter_destroy(nil) }
            #expect(image.calls == ["open", "verify", "read", "destroy"])
        }
    }
}
