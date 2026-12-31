internal import Concurrency
internal import CustomDump
internal import Denoising
internal import Foundation
internal import SchedulingLayout
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let unreadable = RenderingError.functionNotFound(["denoising_interface_read"])

extension NativeImage {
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

    fileprivate static func built(_ kind: Kind, in folder: URL, sharing complete: Self? = nil) async throws -> Self {
        let image = Self(named: kind.rawValue, in: folder)
        let statuses = ["-DDONE=\(scheduling_status.done.rawValue)", "-DUNSUPPORTED=\(scheduling_status.unsupported.rawValue)"]
        return try await kind == .absent ? image : image.built(from: Self.denoising, defining: kind.parts + statuses, reexporting: complete)
    }

    fileprivate static func interface(in paths: [String?]) throws(RenderingError) -> (library: NativeLibrary, table: denoising_interface) {
        try unsafe NativeLibrary.interface(
            "denoising", for: .denoiser, in: paths, verifier: denoising_interface_verifier.self, reader: denoising_interface_reader.self, verify: { $0(7) }, read: { unsafe $0().pointee })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct NativeLibraryTests {
    private func images(_ kinds: [NativeImage.Kind]) async throws -> [NativeImage] {
        let folder = try TemporaryFolder.current.url
        let complete = try await kinds.contains(.reexporting) ? NativeImage.built(.complete, in: folder) : nil
        return try await kinds.concurrentMap { kind in
            switch (kind, complete) {
            case (.complete, let image?): image
            case (.reexporting, let image?): try await NativeImage.built(kind, in: folder, sharing: image)
            default: try await NativeImage.built(kind, in: folder)
            }
        }
    }

    @Test func theFirstImageHoldingAVerifierAndItsOwnReaderIsUsedAndNoneAfterItOpens() async throws {
        let images = try await images([.rejecting, .unreadable, .reexporting, .complete, .unverified])
        let loaded = try NativeImage.interface(in: images.map(\.path))
        withExtendedLifetime(loaded.library) { loaded.table.filter_destroy(nil) }
        expectNoDifference(try images.map { image in try image.calls }, [["open", "verify"], ["open", "verify"], ["open", "verify"], ["open", "open", "verify", "read", "destroy"], []])
    }

    @Test func reversingTwoBrokenProvidersChangesWhichFailureIsReported() async throws {
        let paths = try await images([.rejecting, .unreadable]).map(\.path)
        #expect(throws: RenderingError.operationFailed(.unsupported, nil)) { try NativeImage.interface(in: paths).library }
        #expect(throws: unreadable) { try NativeImage.interface(in: Array(paths.reversed())).library }
    }

    @Test(
        arguments: [([.absent, .reexporting], unreadable), ([.unverified], .functionNotFound(["denoising_interface_verify"])), ([.absent], .unavailable(.denoiser))]
            as [([NativeImage.Kind], RenderingError)]) func aSearchThatFindsNoneReportsTheFirstImageThatOpened(kinds: [NativeImage.Kind], failure: RenderingError) async throws
    {
        let paths = try await images(kinds).map(\.path)
        #expect(throws: failure) { try NativeImage.interface(in: paths).library }
    }

    @Test func aLibraryFoundInTheProcessStaysLoadedAfterItsOpenerCloses() async throws {
        let image = try await NativeImage.built(.complete, in: TemporaryFolder.current.url)
        await #expect(processExitsWith: .success) { [image = image as NativeImage] in
            #expect(throws: RenderingError.unavailable(.denoiser)) { try NativeImage.interface(in: [nil]).library }
            let absent = try unsafe NativeLibrary.resolve("absent_interface_verify", as: denoising_interface_verifier.self, in: nil, for: .denoiser)
            #expect(absent == nil)
            let loaded = try image.loaded { _ in try NativeImage.interface(in: [nil]) }
            withExtendedLifetime(loaded.library) { loaded.table.filter_destroy(nil) }
            #expect(try image.calls == ["open", "verify", "read", "destroy"])
        }
    }
}
