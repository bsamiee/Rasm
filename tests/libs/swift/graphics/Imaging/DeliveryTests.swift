internal import CustomDump
internal import Foundation
internal import Rendering
internal import SchedulingLayout
internal import TestSupport
internal import Testing

@testable internal import Imaging

// --- [FIXTURES] ------------------------------------------------------------------------

private let names = ["first", "second", "third"]

extension RenderingError {
    fileprivate var delivery: (published: [String]?, cause: Self) {
        switch self {
        case .partialDelivery(let urls, let cause): (urls.map(\.lastPathComponent), cause)
        default: (nil, self)
        }
    }

    fileprivate var writeFailure: NSError? {
        switch self {
        case .operationFailed(.failed, let error): error
        default: nil
        }
    }
}

private func delivering(to folder: URL, before: [String: () -> Void] = [:], once ready: (URL) -> Void = { _ in }) async throws(RenderingError) -> [URL] {
    try await deliver(to: folder) { staging throws(RenderingError) in
        try RenderingError.bridging(as: RenderingError.unwritten) { try names.forEach { name in try Data("new \(name)".utf8).write(to: staging.appending(component: name)) } }
        ready(staging)
        return names.lazy.map { name in
            before[name]?()
            return name
        }
    }
}

private func texts(in folder: URL) throws -> [String: String] {
    let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
    let files = try entries.filter { entry in try entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
    return try Dictionary(uniqueKeysWithValues: files.map { file in (file.lastPathComponent, try String(contentsOf: file, encoding: .utf8)) })
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct DeliveryTests {
    private let folder: URL

    init() throws { folder = try TemporaryFolder.current.url }

    @Test func filesAppearTogetherInTheOrderTheyAreNamed() async throws {
        let delivered = try await delivering(to: folder)
        expectNoDifference(delivered.map(\.lastPathComponent), names)
        expectNoDifference(try texts(in: folder), ["first": "new first", "second": "new second", "third": "new third"])
    }

    @Test(arguments: names.indices) func aFileThatCannotTakeItsPlaceNamesTheOnesBeforeItAndLeavesTheRest(blocked: Int) async throws {
        let obstacle = folder.appending(component: names[blocked])
        try FileManager.default.createDirectory(at: obstacle.appending(component: "inside"), withIntermediateDirectories: true)
        try names.dropFirst(blocked + 1).forEach { name in try Data("old \(name)".utf8).write(to: folder.appending(component: name)) }
        let delivery = try await #require(throws: RenderingError.self) { try await delivering(to: folder) }.delivery
        expectNoDifference(delivery.published, blocked == 0 ? nil : Array(names.prefix(blocked)))
        let failure = try #require(delivery.cause.writeFailure)
        #expect(failure.domain == NSPOSIXErrorDomain)
        #expect(failure.code == Int(POSIXErrorCode.EISDIR.rawValue))
        let remaining = names.enumerated().filter { index, _ in index != blocked }
        let expected = Dictionary(uniqueKeysWithValues: remaining.map { index, name in (name, (index < blocked ? "new " : "old ") + name) })
        expectNoDifference(try texts(in: folder), expected)
    }

    @Test func cancellationBetweenDependenciesPreservesTheCommittedPrefix() async throws {
        try Data("old root".utf8).write(to: folder.appending(component: names[2]))
        let stages = Recorded<URL>()
        let delivery = Task { [folder] in try await delivering(to: folder, before: [names[2]: { Task.cancelCurrent() }]) { stages.append($0) } }
        let failure = try await #require(throws: RenderingError.self) { try await delivery.value }.delivery
        expectNoDifference(failure.published, Array(names.prefix(2)))
        #expect(failure.cause == .cancelled)
        expectNoDifference(try texts(in: folder), ["first": "new first", "second": "new second", "third": "old root"])
        let stage = try #require(stages.elements.first)
        #expect(!FileManager.default.fileExists(atPath: stage.path(percentEncoded: false)))
    }

    @Test func aDeliveryCancelledOnceItsFilesAreReadyPublishesNone() async throws {
        let folder = folder
        let delivery = Task { try await delivering(to: folder) { _ in Task.cancelCurrent() } }
        await #expect(throws: RenderingError.cancelled) { try await delivery.value }
        expectNoDifference(try texts(in: folder), [:])
    }
}
