import Foundation
import System

// --- [TYPES] ---------------------------------------------------------------------------

enum WorkspaceLocation: String {
    case group
    case container
    case absolute
}

enum ContainerFormat: String {
    case xcodeproj
    case xcworkspace
}

enum WorkspaceElement: String {
    case group = "Group"
    case fileReference = "FileRef"
}

// --- [CONSTANTS] -----------------------------------------------------------------------

let marketingSetting = "MARKETING_VERSION"

// --- [MODELS] --------------------------------------------------------------------------

struct Versioned: Encodable {
    let version: String?
    let project: String
}

struct Archive: Encodable, Equatable {
    let configuration: String
    let feed: String?
}

struct TestPlan: Encodable, Equatable {
    let name: String
    let `default`: Bool
}

struct Buildable: Encodable, Equatable {
    let container: String
    let target: String
}

struct Actions: Encodable, Equatable {
    let build: [Buildable]
    let analyze: [Buildable]
    let test: [Buildable]
    let archive: [Buildable]
}

struct Scheme: Encodable, Equatable {
    let name: String
    let file: String
    let containers: [String]
    let actions: Actions
    let plans: [TestPlan]
    let tests: Bool
    let launch: String?
    let archive: Archive?
}

struct Container: Encodable, Equatable {
    let path: String
    let schemes: [Scheme]
    let configurations: [String]
    let inputs: [String]
    let projects: [String]
    let products: [String: [String]]
    let buildFiles: [String]
}

struct Report: Encodable, Equatable {
    let containers: [Container]
    let failures: [String: String]
}

struct Built {
    let configuration: String
    let products: [String: [String: String?]]
}

struct Reference {
    let owner: String
    let setting: String
    let path: FilePath?

    var missing: String? { path.map { file in exists(file) ? nil : "\(owner) \(setting): \(file.string)" } ?? "\(owner) \(setting) resolves to nothing" }
}

// --- [ERRORS] --------------------------------------------------------------------------

struct AnalyzerError: CustomNSError, LocalizedError, Equatable {
    enum Reason: Equatable, Sendable {
        case unreadable(NSError)
        case undecodable(NSError)
        case missing([String])
        case unresolved(String)
        case empty
        case rewritten
    }

    let subject: String
    let reason: Reason

    var errorDescription: String? {
        switch reason {
        case .unreadable(let error): "\(subject) unreadable \(describe(error))"
        case .undecodable(let error): "\(subject) undecodable \(describe(error))"
        case .missing(let items): items.isEmpty ? "\(subject) missing" : "\(subject) missing \(items.joined(separator: ", "))"
        case .unresolved(let detail): detail.isEmpty ? "\(subject) unresolved" : "\(subject) unresolved \(detail)"
        case .empty: "\(subject) empty"
        case .rewritten: "\(subject) rewritten"
        }
    }

    var errorUserInfo: [String: Any] {
        switch reason {
        case .unreadable(let error), .undecodable(let error): [NSUnderlyingErrorKey: error]
        case .missing, .unresolved, .empty, .rewritten: [:]
        }
    }

    private func describe(_ error: NSError) -> String { [error.localizedDescription, error.userInfo[NSDebugDescriptionErrorKey] as? String].compactMap(\.self).joined(separator: " ") }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func exists(_ path: FilePath) -> Bool { FileManager.default.fileExists(atPath: path.string) }

func read(_ path: FilePath) throws(AnalyzerError) -> Data {
    do { return try Data(contentsOf: URL(filePath: path.string)) } catch { throw AnalyzerError(subject: path.string, reason: .unreadable(error as NSError)) }
}

func joined(_ base: FilePath, _ relative: String) -> FilePath {
    let expanded = FilePath(NSString(string: relative).expandingTildeInPath)
    let path = expanded.isAbsolute ? expanded : base.appending(relative).lexicallyNormalized()
    return path.isEmpty ? "." : path
}

func checked(_ container: Container, _ references: [Reference]) throws(AnalyzerError) -> Container {
    switch Set(references.compactMap(\.missing)).sorted() {
    case []: container
    case let missing: throw AnalyzerError(subject: container.path, reason: .missing(missing))
    }
}
