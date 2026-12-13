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

struct Reference: Hashable, CustomStringConvertible {
    let owner: String
    let setting: String
    let path: FilePath?

    var resolves: Bool { path.map(exists) ?? false }

    var description: String { path.map { file in "\(owner) \(setting): \(file.string)" } ?? "\(owner) \(setting) resolves to nothing" }
}

// --- [ERRORS] --------------------------------------------------------------------------

enum AnalyzerError: CustomNSError, LocalizedError {
    enum Origin: Hashable, CustomStringConvertible {
        case file(FilePath)
        case setting(String)
        case standardInput

        var description: String {
            switch self {
            case .file(let path): path.string
            case .setting(let name): name
            case .standardInput: "standard input"
            }
        }
    }

    enum Decoding {
        case project(NSError)
        case document(NSError)
        case value(DecodingError)
        case text
    }

    enum Encoding {
        case project(NSError)
        case report(EncodingError)
        case text
    }

    case unreadable(Origin, CocoaError)
    case undecodable(Origin, Decoding)
    case unencodable(Encoding)
    case unwritable(Errno)
    case missing(FilePath, [Reference])
    case unresolved(Origin, setting: String)
    case emptyInput
    case rewrittenInput

    var errorDescription: String? {
        switch self {
        case .unreadable(let origin, let error): "\(origin) unreadable \(Self.described(error))"
        case .undecodable(let origin, .project(let error)), .undecodable(let origin, .document(let error)): "\(origin) undecodable \(Self.described(error))"
        case .undecodable(let origin, .value(let error)): "\(origin) undecodable \(Self.described(error))"
        case .undecodable(let origin, .text): "\(origin) undecodable as UTF-8"
        case .unencodable(.project(let error)): "project unencodable \(Self.described(error))"
        case .unencodable(.report(let error)): "report unencodable \(Self.described(error))"
        case .unencodable(.text): "project unencodable as UTF-8"
        case .unwritable(let code): "standard output unwritable \(Self.described(code))"
        case .missing(let container, let references): "\(container.string) missing \(references.map(\.description).joined(separator: ", "))"
        case .unresolved(let origin, let setting): "\(origin) unresolved \(setting)"
        case .emptyInput: "\(Origin.standardInput) empty"
        case .rewrittenInput: "\(Origin.standardInput) rewritten"
        }
    }

    var errorUserInfo: [String: Any] { underlying.map { error in [NSUnderlyingErrorKey: error as NSError] } ?? [:] }

    private var underlying: (any Error)? {
        switch self {
        case .unreadable(_, let error): error
        case .undecodable(_, .project(let error)), .undecodable(_, .document(let error)), .unencodable(.project(let error)): error
        case .undecodable(_, .value(let error)): error
        case .unencodable(.report(let error)): error
        case .unwritable(let code): code
        case .undecodable(_, .text), .unencodable(.text), .missing, .unresolved, .emptyInput, .rewrittenInput: nil
        }
    }

    private static func described(_ error: any Error) -> String {
        let bridged = error as NSError
        return [bridged.localizedDescription, bridged.userInfo[NSDebugDescriptionErrorKey] as? String].compactMap(\.self).joined(separator: " ")
    }

    static func catching<Value>(as reason: (any Error) -> Self, _ body: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw reason(error) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CocoaError {
    init(bridging error: any Error) { self = error as? CocoaError ?? CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: error as NSError]) }
}

extension DecodingError {
    init(bridging error: any Error) { self = error as? DecodingError ?? .dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "", underlyingError: error)) }
}

func exists(_ path: FilePath) -> Bool { FileManager.default.fileExists(atPath: path.string) }

func read(_ path: FilePath) throws(AnalyzerError) -> Data {
    try AnalyzerError.catching(as: { error in .unreadable(.file(path), CocoaError(bridging: error)) }) { try Data(contentsOf: URL(filePath: path.string)) }
}

func joined(_ base: FilePath, _ relative: String) -> FilePath {
    let expanded = FilePath(NSString(string: relative).expandingTildeInPath)
    let path = expanded.isAbsolute ? expanded : base.appending(relative).lexicallyNormalized()
    return path.isEmpty ? "." : path
}

func checked(_ container: Container, _ references: [Reference]) throws(AnalyzerError) -> Container {
    switch Set(references.filter { reference in !reference.resolves }).sorted(by: { first, second in first.description < second.description }) {
    case []: container
    case let missing: throw .missing(FilePath(container.path), missing)
    }
}
