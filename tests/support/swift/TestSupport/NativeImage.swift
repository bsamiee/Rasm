internal import Darwin
package import Foundation
internal import Subprocess
internal import System
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

package struct NativeImage: Codable, Sendable {
    package static let denoising = """
        #ifdef ACCEPTED
        uint32_t denoising_interface_verify(uint64_t digest) { record("verify"); return digest == ACCEPTED ? DONE : UNSUPPORTED; }
        #endif
        #ifdef READER
        void (*observe)(const void*);
        static uint32_t create(void* queue, void** filter, void** error) { *filter = queue; record("create"); return DONE; }
        static uint32_t execute(void* filter, const void* request, void** error) {
            record("execute");
            if (observe) observe(request);
            record("return");
            return DONE;
        }
        static uint32_t reach(void* filter, uint32_t guides, void* result, void** error) { return UNSUPPORTED; }
        static void destroy(void* filter) { record("destroy"); if (observe) observe(NULL); }
        const void* denoising_interface_read(void) {
            static void* const operations[] = {create, execute, reach, destroy};
            record("read");
            return operations;
        }
        #endif
        """

    package let url: URL
    package var path: String { url.path(percentEncoded: false) }
    private var log: URL { url.appendingPathExtension("calls") }

    package init(named name: String, in folder: URL) { url = folder.appending(component: "\(name).dylib") }

    package var calls: [String] { get throws { try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init) } }

    package func built(from source: String, defining definitions: [String], reexporting other: Self? = nil) async throws -> Self {
        try Data().write(to: log)
        let shared = other.map { image in ["-Xlinker", "-reexport_library", "-Xlinker", image.path] } ?? []
        let output = ["-DCALLS=\"\(log.path(percentEncoded: false))\"", "-dynamiclib", "-x", "c", "-", "-install_name", path, "-o", path]
        let program = """
            #include <stdint.h>
            #include <stdio.h>
            static void record(const char* call) { FILE* const calls = fopen(CALLS, "a"); fprintf(calls, "%s\\n", call); fclose(calls); }
            __attribute__((constructor)) static void opened(void) { record("open"); }
            \(source)
            """
        let compiled = try await run(.path("/usr/bin/clang"), arguments: .init(definitions + output + shared), input: .string(program), output: .discarded, error: .string(limit: 4_096))
        try #require(compiled.terminationStatus.isSuccess, "\(compiled.standardError)")
        return self
    }

    package func loaded<Value>(globally: Bool = true, _ body: (borrowing Symbols) throws -> Value) throws -> Value {
        let opened = unsafe dlopen(path, RTLD_NOW | (globally ? RTLD_GLOBAL : RTLD_LOCAL))
        let handle = try unsafe #require(opened)
        defer { #expect(unsafe dlclose(handle) == 0) }
        return try unsafe body(Symbols(handle: handle))
    }

    @safe package struct Symbols: ~Copyable {
        fileprivate let handle: UnsafeMutableRawPointer

        @unsafe package func bind<Value>(_ name: String, to value: Value) throws {
            let address = unsafe dlsym(handle, name)
            let slot = try unsafe #require(address)
            unsafe slot.assumingMemoryBound(to: Value.self).pointee = value
        }
    }
}
