internal import Darwin
internal import Encoding
internal import Foundation
internal import System
internal import launch

// --- [TYPES] ---------------------------------------------------------------------------

struct LaunchdPlist: Decodable, Sendable {
    let label: String
    let machServices: Set<String>
    let exitTimeout: Duration?
    private let bundleProgram: String?
    private let program: String?
    private let command: String?

    init(from decoder: any Decoder) throws(any Error) {
        let job = try decoder.container(keyedBy: StringCodingKey.self)
        func read<Value: Decodable>(_ key: String) throws(any Error) -> Value? { try job.decodeIfPresent(Value.self, forKey: StringCodingKey(stringValue: key)) }
        label = try job.decode(String.self, forKey: StringCodingKey(stringValue: LAUNCH_JOBKEY_LABEL))
        bundleProgram = try read(LAUNCH_JOBKEY_BUNDLEPROGRAM)
        program = try read(LAUNCH_JOBKEY_PROGRAM)
        let arguments: [String]? = try read(LAUNCH_JOBKEY_PROGRAMARGUMENTS)
        command = arguments?.first
        let seconds: Int64? = try read(LAUNCH_JOBKEY_EXITTIMEOUT)
        exitTimeout = seconds.flatMap { seconds in seconds > 0 ? .seconds(seconds) : nil }
        let key = StringCodingKey(stringValue: LAUNCH_JOBKEY_MACHSERVICES)
        let entries = try job.contains(key) ? job.nestedContainer(keyedBy: StringCodingKey.self, forKey: key) : nil
        machServices =
            try entries.map { services in
                Set(
                    try services.allKeys.compactMap { name in
                        do { return try services.decode(Bool.self, forKey: name) ? name.stringValue : nil } catch DecodingError.typeMismatch {
                            _ = try services.nestedContainer(keyedBy: StringCodingKey.self, forKey: name)
                            return name.stringValue
                        }
                    })
            } ?? []
    }

    static func read(_ data: Data, from file: URL, in bundle: URL) throws(HostingError) -> (job: Self, executable: FilePath) {
        let job = try HostingError.catching(at: file) { try PropertyListDecoder().decode(Self.self, from: data) }
        return try (job, HostingError.require(job.resolveExecutable(in: bundle), or: .noExecutable(file)))
    }

    func resolveExecutable(in bundle: URL, isExecutable: (FilePath) -> Bool = { candidate in unsafe candidate.withPlatformString { path in unsafe access(path, X_OK) == 0 } }) -> FilePath? {
        let stated = bundleProgram ?? program ?? command
        let path = stated.flatMap { $0.isEmpty || $0.utf8.contains(0) ? nil : FilePath($0) }
        switch (path, bundleProgram, program) {
        case (let path?, .some, _) where path.isRelative:
            let root = FilePath(bundle.path(percentEncoded: false)).lexicallyNormalized()
            return root.lexicallyResolving(path).flatMap { $0 == root ? nil : $0 }
        case (let path?, nil, _) where path.isAbsolute: return path
        case (let path?, nil, nil) where path.components.count == 1 && path.lastComponent?.kind == .regular:
            return _PATH_STDPATH.split(separator: ":").lazy.map { FilePath(String($0)).appending(path.components) }.first(where: isExecutable)
        default: return nil
        }
    }
}
