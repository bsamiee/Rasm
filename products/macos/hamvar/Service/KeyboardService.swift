internal import Applications
internal import Encoding
internal import Files
internal import Foundation
internal import InputMapping
internal import Logging
internal import ServiceLifecycle
internal import UnixSignals

// --- [TYPES] ---------------------------------------------------------------------------

public enum KeyboardService: Sendable {
    @DomainError fileprivate enum Failure {
        case endpoint
        case owner
    }

    public static func run() async throws(any Error) {
        let service = ClosureService { try await cancelWhenGracefulShutdown { try await listen() } }
        try await ServiceGroup(services: [service], gracefulShutdownSignals: [.sigint, .sigterm], logger: Logger(label: String(reflecting: Self.self))).run()
    }

    private static func listen() async throws(any Error) {
        let bundle = Bundle.main
        let endpoint = try Failure.require(bundle.object(forInfoDictionaryKey: "MachServiceName") as? String, or: .endpoint)
        let identifier = try Failure.require(bundle.bundleIdentifier, or: .endpoint)
        let owner = try await Installation.current()
        let signature = try await Failure.require(CodeSignature(of: owner.url.localPath), or: .owner)
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .localDomainMask, appropriateFor: nil, create: true)
        let storage = root.appending(components: identifier, "keyboard.json")
        let build = try Failure.require(bundle.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String, or: .endpoint)
        try await KeyboardRemapper.Service(machService: endpoint, peerRequirement: signature.designatedRequirement.text, storage: storage, build: build).run()
    }
}
