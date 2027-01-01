internal import Concurrency
internal import Encoding
internal import Foundation
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@DomainError enum CompilerError: CancellableError, ClassifyingError {
    case invalidArguments
    case invalidReport([String])
    case missingObject(String)
    case modifiedInputs([String])
    case failed(Executable, TerminationStatus)
    case launch(Executable, any Error)
    case cancelled
    case underlying(any Error)

    init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let code as Errno where code == .canceled: .cancelled
            default: .underlying(error)
            }
    }
}

extension Configuration {
    static func discover(
        in directory: FilePath, cmake: FilePath, environment: [String: String]
    ) async throws(CompilerError) -> (cmake: Configuration, metal: Configuration, identity: [String], sdk: FilePath, resources: FilePath) {
        let developer = environment["DEVELOPER_DIR"].flatMap { path in FilePath(path).extension == "xctoolchain" ? nil : path }
        let discovery = Environment.inherit.updating(["TOOLCHAINS": nil, "SDKROOT": nil, "DEVELOPER_DIR": developer])
        let xcrun = Configuration(executable: .name("xcrun"), environment: discovery, workingDirectory: directory)
        @Sendable func query(_ arguments: String...) async throws(CompilerError) -> String {
            let value = try await xcrun.run(["--sdk", "macosx"] + arguments, output: .string(limit: .max)).trimmingCharacters(in: .whitespacesAndNewlines)
            try CompilerError.require(!value.isEmpty, .invalidReport(arguments))
            return value
        }
        let (driver, sdk, build, version, resources) = try await CompilerError.catching {
            async let driver = query("--find", "metal")
            async let sdk = query("--show-sdk-path")
            async let build = query("--show-sdk-build-version")
            async let version = query("metal", "--version")
            async let resources = query("metal", "-print-resource-dir")
            return try await (driver, sdk, build, version, resources)
        }
        let search = ["CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "MACOSX_DEPLOYMENT_TARGET"].compactMap { name in environment[name].map { value in "\(name)=\(value)" } }
        let host = Configuration(executable: .path(cmake), environment: .inherit)
        let metal = Configuration(executable: .path(FilePath(driver)), environment: discovery.updating(["SDKROOT": sdk]), workingDirectory: directory)
        return (host, metal, [driver, sdk, build, version, resources] + search, FilePath(sdk), FilePath(resources))
    }

    consuming func run<Output: OutputProtocol>(_ arguments: [String], output: Output) async throws(CompilerError) -> Output.OutputType {
        try CompilerError.checkCancellation()
        do {
            self.arguments = Arguments(arguments)
            let result = try await Subprocess.run(self, output: output, error: .currentStandardError)
            try CompilerError.checkCancellation()
            try CompilerError.require(result.terminationStatus.isSuccess, .failed(executable, result.terminationStatus))
            return result.standardOutput
        } catch let error as CompilerError { throw error } catch { throw Task.isCancelled || error is CancellationError ? .cancelled : .launch(executable, error) }
    }
}
