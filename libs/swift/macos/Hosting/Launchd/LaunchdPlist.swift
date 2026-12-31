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

    func resolveExecutable(in bundle: URL, isExecutable: (FilePath) -> Bool = { candidate in unsafe candidate.withPlatformString { path in unsafe access(path, X_OK) == 0 } }) -> FilePath? {
        let stated = bundleProgram ?? program ?? programArguments?.first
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
