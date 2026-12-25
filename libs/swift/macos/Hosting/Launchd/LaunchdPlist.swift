internal import Darwin
internal import Encoding
internal import Foundation
internal import System
internal import launch

// --- [TYPES] ---------------------------------------------------------------------------

struct LaunchdPlist: Decodable, Sendable {
    let label: String
    let bundleProgram: String?
    let program: String?
    let programArguments: [String]?
    let exitTimeout: Duration?

    init(from decoder: any Decoder) throws(any Error) {
        let job = try decoder.container(keyedBy: StringCodingKey.self)
        func read<Value: Decodable>(_ key: String) throws(any Error) -> Value? { try job.decodeIfPresent(Value.self, forKey: StringCodingKey(stringValue: key)) }
        label = try job.decode(String.self, forKey: StringCodingKey(stringValue: LAUNCH_JOBKEY_LABEL))
        bundleProgram = try read(LAUNCH_JOBKEY_BUNDLEPROGRAM)
        program = try read(LAUNCH_JOBKEY_PROGRAM)
        programArguments = try read(LAUNCH_JOBKEY_PROGRAMARGUMENTS)
        let seconds: Int64? = try read(LAUNCH_JOBKEY_EXITTIMEOUT)
        exitTimeout = seconds.flatMap { seconds in seconds > 0 ? .seconds(seconds) : nil }
    }
}

extension LaunchdPlist {
    init(contentsOf url: URL) throws(HostingError) { self = try HostingError.catching(at: url) { try PropertyListDecoder().decode(Self.self, from: Data(contentsOf: url)) } }

    func resolveExecutable(in bundle: URL, isExecutable: (FilePath) -> Bool = { candidate in unsafe candidate.withPlatformString { path in unsafe access(path, X_OK) == 0 } }) -> FilePath? {
        let stated = (bundleProgram ?? program ?? programArguments?.first).map { FilePath($0) }.flatMap { path in path.isEmpty ? nil : path }
        return switch (bundleProgram, program, stated) {
        case (.some, _, let path?) where path.isRelative:
            { root in root.lexicallyResolving(path).flatMap { candidate in candidate == root ? nil : candidate } }(FilePath(bundle.path(percentEncoded: false)).lexicallyNormalized())
        case (nil, _, let path?) where path.isAbsolute: path
        case (nil, nil, let path?): _PATH_STDPATH.split(separator: ":").lazy.map { directory in FilePath(String(directory)).appending(path.components) }.first(where: isExecutable)
        case (.some, _, _), (nil, .some, _), (nil, nil, nil): nil
        }
    }
}
