internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import Darwin
internal import Encoding
internal import Files
package import Foundation
public import Processes
package import System
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct ApplicationProcesses: Equatable, Sendable {
    private enum Role: Sendable {
        case application
        case helper
        case system
        case other
    }

    private let roles: [ProcessInstance: Role]

    public init() { roles = [:] }

    private init(roles: [ProcessInstance: Role]) { self.roles = roles }

    init(_ members: [ProcessInstance: (isApplication: Bool, owner: uid_t)], user: uid_t = geteuid()) {
        roles = members.mapValues { member in
            switch member.owner {
            case 0: .system
            case user: member.isApplication ? .application : .helper
            default: .other
            }
        }
    }

    public var applications: Set<ProcessInstance> { processes(in: .application) }
    public var helpers: Set<ProcessInstance> { processes(in: .helper) }
    public var system: Set<ProcessInstance> { processes(in: .system) }
    public var others: Set<ProcessInstance> { processes(in: .other) }
    public var own: Set<ProcessInstance> { applications.union(helpers) }
    public var all: Set<ProcessInstance> { Set(roles.keys) }

    private func processes(in role: Role) -> Set<ProcessInstance> { Set(roles.lazy.filter { $0.value == role }.map(\.key)) }

    public func union(_ other: Self) -> Self { Self(roles: roles.merging(other.roles) { previous, next in previous == .application && next == .helper ? previous : next }) }
}

extension ApplicationProcesses {

    // --- [READING]

    @concurrent public static func read(_ bundleIdentifiers: Set<String>, in scope: ProcessInstance.Scope = .all) async throws(ApplicationError) -> [String: Self] {
        let listed = try await RunningApplication.all { application in application.bundleIdentifier.map(bundleIdentifiers.contains) == true }
        let applications = Dictionary(listed.compactMap { app in app.bundleIdentifier.map { identifier in (app.process, identifier) } }) { _, latest in latest }
        let runningURLs = Dictionary(grouping: listed, by: \.application.bundleIdentifier).mapValues { $0.compactMap(\.bundleURL) }
        let bundles = try bundles(of: bundleIdentifiers, including: runningURLs)
        return try ApplicationError.catching {
            let copies = bundles.values.flatMap(\.self)
            let running = try ProcessInstance.programs(in: scope) { program in contains(program, in: copies) }
            return Dictionary(
                uniqueKeysWithValues: bundles.map { identifier, copies in
                    let members = running.lazy.filter { entry in contains(entry.program, in: copies) }.map { entry in
                        (entry.process, (isApplication: applications[entry.process] == identifier, owner: entry.owner))
                    }
                    return (identifier, Self(Dictionary(uniqueKeysWithValues: members)))
                })
        }
    }

    public static func follow(
        _ bundleIdentifiers: Set<String>, in scope: ProcessInstance.Scope = .all, refreshingOn events: some AsyncSequence<Void, Never> & Sendable,
        receive: (Result<[String: Self], ApplicationError>) async -> Void
    ) async {
        let (exits, exit) = AsyncStream<ApplicationError?>.makeStream()
        let refreshes = merge(await RunningApplication.listingChanges(), events).map { _ in ApplicationError?.none }
        let (inventories, inventory) = AsyncStream<[ProcessInstance: Role]?>.makeStream()
        async let _: Void = inventories.compacted().forEachKeyed { process, _ in
            do {
                _ = try await process.waitForExit()
                exit.yield(nil)
            } catch where Task.isCancelled { return } catch { exit.yield(ApplicationError(error)) }
        }
        defer { inventory.finish() }
        let readings = merge(refreshes, exits).map { failure -> Result<[String: Self], ApplicationError> in
            switch failure {
            case let failure?: .failure(failure)
            case nil: await Result { () async throws(ApplicationError) in try await read(bundleIdentifiers, in: scope) }
            }
        }
        await readings.prefix { !Task.isCancelled && $0.failure != .cancelled }.forEach { reading in
            inventory.yield(reading.success?.values.reduce(Self()) { whole, part in whole.union(part) }.roles)
            await receive(reading)
        }
    }

    // --- [BUNDLES]

    package static func bundles(of bundleIdentifiers: Set<String>, including running: [String?: [URL]] = [:]) throws(ApplicationError) -> [String: [FilePath]] {
        try ApplicationError.catching {
            try Dictionary(
                uniqueKeysWithValues: bundleIdentifiers.map { identifier in
                    let copies = Installation.registeredURLs(for: identifier, including: running[identifier] ?? [])
                    return (identifier, try copies.compactMap { copy in try FileError.ifPresent(copy) { try copy.canonical().localPath } })
                })
        }
    }

    private static let extensionTags = Set((UTType.applicationExtension.tags[.filenameExtension] ?? []).map { $0.lowercased() })

    package static func contains(_ program: FilePath, in bundles: [FilePath]) -> Bool {
        bundles.contains { bundle in
            program.starts(with: bundle) && !program.components.dropFirst(bundle.components.count).contains { component in component.extension.map { extensionTags.contains($0.lowercased()) } == true }
        }
    }

    // --- [TERMINATION]

    public func requestTermination(_ manner: ProcessInstance.Termination = .request, includingHelpers: Bool = false) async throws(ApplicationError) {
        try ApplicationError.checkCancellation()
        let failures = await (includingHelpers ? own : applications).concurrentMap { process in
            await Result { () async throws(ApplicationError) in
                do throws(ApplicationError) {
                    switch (roles[process], manner) {
                    case (.application, .request), (.application, .force):
                        try ApplicationError.require(ApplicationError.catching { try process.effectiveUID() } == geteuid(), .refused)
                        try await RunningApplication(process).requestTermination(force: manner == .force)
                    case (.helper, _), (.application, .signal):
                        try ApplicationError.catching {
                            let token = try process.auditToken()
                            try ApplicationError.require(token.effectiveUID == geteuid(), .refused)
                            _ = try token.requestTermination(manner)
                        }
                    case (.system, _), (.other, _), (nil, _): throw .refused
                    }
                } catch where process.hasExited { return }
            }.failure
        }
        try ApplicationError(failures.filter { failure in failure != .notRunning })?.raise()
    }
}
