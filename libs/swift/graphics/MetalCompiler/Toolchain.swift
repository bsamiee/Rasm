internal import Concurrency
internal import Encoding
internal import Files
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@DomainError enum CompilerError: AggregateError, CancellableError, ClassifyingError {
    case invalidArguments
    case invalidReport([String])
    case missingObject(String)
    case modifiedInputs([String])
    case failed(Executable, TerminationStatus)
    case subprocess(Executable, SubprocessError)
    case file(FileError)
    case cancelled
    case aggregate([Self])
    case underlying(any Error)

    init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError, FileError.cancelled, FileError.system(.canceled, _), FileError.copyFailed(_, _, .canceled): .cancelled
            case let code as Errno: code == .canceled ? .cancelled : .file(.system(code, at: nil))
            case let failure as FileError: .file(failure)
            default: .underlying(error)
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Configuration {
    static func discover(
        in directory: FilePath, cmake: FilePath, environment: [String: String]
    ) async throws(CompilerError) -> (cmake: Configuration, metal: Configuration, identity: [String], sdk: FilePath, resources: FilePath) {
        let directoryKey: Environment.Key = "DEVELOPER_DIR"
        let minimum: Environment.Key = "MACOSX_DEPLOYMENT_TARGET"
        let developer = environment[directoryKey.rawValue].flatMap { path in FilePath(path).components.contains { $0.extension == "xctoolchain" } ? nil : path }
        let deployment = environment[minimum.rawValue].flatMap { $0.isEmpty ? nil : $0 }
        let settings = Environment.inherit.updating(["TOOLCHAINS": nil, "EXTERNAL_TOOLCHAINS_DIR": nil, "SDKROOT": nil, directoryKey: developer, minimum: deployment])
        let xcrun = Self(executable: .name("xcrun"), environment: settings, workingDirectory: directory)
        let sdk = try await xcrun.directory(["--sdk", "macosx", "--show-sdk-path"])
        let selection = ["--sdk", sdk.string]
        return try await CompilerError.catching {
            async let build = xcrun.query(selection + ["--show-sdk-build-version"])
            let driver = FilePath(try await xcrun.query(selection + ["--find", "metal"]))
            let metal = Self(executable: .path(driver), environment: settings.updating(["SDKROOT": sdk.string]), workingDirectory: directory)
            async let resources = metal.directory(["-print-resource-dir"])
            let report = try await metal.query(["--version"])
            var failure: CompilerError { .invalidReport([driver.string, report]) }
            let lines = report.split(whereSeparator: \.isNewline)
            let version = try CompilerError.require(lines.first, or: failure)
            let target = try CompilerError.require(deployment ?? lines.first { $0.hasPrefix("Target:") }.map(String.init), or: failure)
            let search = ["CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "OBJCPLUS_INCLUDE_PATH"].compactMap { name in environment[name].map { "\(name)=\($0)" } }
            return try await (Self(executable: .path(cmake)), metal, [String(version), build, target] + search, sdk, resources)
        }
    }

    private func directory(_ arguments: [String]) async throws(CompilerError) -> FilePath {
        let path = FilePath(try await query(arguments))
        try CompilerError.require(path.isAbsolute, .invalidReport([executable.description] + arguments + [path.string]))
        return try CompilerError.catching(path.resolved()) { CompilerError(FileError.system($0, at: path)) }
    }

    private func query(_ arguments: [String]) async throws(CompilerError) -> String {
        let reply = try await run(arguments, output: .string(limit: .max))
        let value = reply.dropLast(reply.last == "\n" || reply.last == "\r\n" ? 1 : 0)
        try CompilerError.require(!value.isEmpty, .invalidReport([executable.description] + arguments))
        return String(value)
    }

    consuming func run<Output: OutputProtocol>(_ arguments: [String], output: Output) async throws(CompilerError) -> Output.OutputType {
        self.arguments = Arguments(arguments)
        try CompilerError.checkCancellation()
        do {
            let result = try await Subprocess.run(self, output: output, error: .currentStandardError)
            try CompilerError.checkCancellation()
            try CompilerError.require(result.terminationStatus.isSuccess, .failed(executable, result.terminationStatus))
            return result.standardOutput
        } catch where Task.isCancelled { throw .cancelled } catch let error as SubprocessError { throw error.underlyingError == .canceled ? .cancelled : .subprocess(executable, error) } catch {
            throw CompilerError(error)
        }
    }
}
