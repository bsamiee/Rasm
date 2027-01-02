internal import Algorithms
internal import Darwin
public import Encoding
public import Files
public import Foundation
internal import JavaScriptCore

// --- [COMMANDS] ------------------------------------------------------------------------

public struct MappingCommand: Sendable {
    public enum Operation: Codable, Hashable, Sendable {
        case select(String)
        case current, profiles, devices, systemVariables, multitouch
        case watch(Duration)
        case assign([String: VariableValue])
        case stream
        case publish, remove, guidance
        case lint([String])
        case format([String])
        case evaluate([String])
        case render(String)
        case version, versionNumber, help
    }

    private enum Option: String, CaseIterable {
        case select = "--select-profile"
        case current = "--show-current-profile-name"
        case profiles = "--list-profile-names"
        case devices = "--list-connected-devices"
        case systemVariables = "--list-system-variables"
        case multitouch = "--list-multitouch-extension-variables"
        case watch = "--watch-multitouch-extension-variables"
        case assign = "--set-variables"
        case stream = "--set-variables-from-stdin"
        case publish = "--copy-current-profile-to-system-default-profile"
        case remove = "--remove-system-default-profile"
        case guidance = "--show-settings-window-guidance"
        case lint = "--lint-complex-modifications"
        case format = "--format-json"
        case evaluate = "--eval-js"
        case render = "--eval-js-to-json"
        case version = "--version"
        case versionNumber = "--version-number"
        case help = "--help"
        case silent = "--silent"
        case verbose = "--verbose"
    }

    public let operation: Operation
    public let silent: Bool
    public let verbose: Bool

    private struct Argument {
        let text: String
        let option: Option?
        let attached: String?

        init(_ text: String) {
            self.text = text
            let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            option = parts.first.flatMap { Option(rawValue: String($0)) }
            attached = parts.dropFirst().first.map(String.init)
        }

        var outputOption: Option? {
            switch option {
            case .silent, .verbose: option
            default: nil
            }
        }
    }

    public static func recognizes(_ argument: String) -> Bool { Argument(argument).option != nil }

    public init(_ arguments: [String]) throws(MappingRefusal) {
        let parsed = arguments.map(Argument.init)
        let options = Set(parsed.compactMap(\.outputOption))
        silent = options.contains(.silent)
        verbose = options.contains(.verbose)
        let operands = parsed.filter { $0.outputOption == nil }
        let command = operands.first ?? Argument(Option.help.rawValue)
        let option = try MappingRefusal.require(command.option, or: MappingRefusal([], .unknownName(command.text)))
        let flag = option.rawValue
        let values = [command.attached].compactMap(\.self) + operands.dropFirst().map(\.text)
        func single() throws(MappingRefusal) -> String {
            try MappingRefusal.require(values.count == 1, MappingRefusal([flag], .malformed))
            return try MappingRefusal.require(values.first, or: MappingRefusal([flag], .missing))
        }
        func paths() throws(MappingRefusal) -> [String] {
            try MappingRefusal.require(!values.isEmpty, MappingRefusal([flag], .missing))
            return values
        }
        switch option {
        case .select: operation = try .select(single())
        case .watch:
            let interval = try values.isEmpty ? 500 : MappingRefusal.require(Int(single()), or: MappingRefusal([flag], .malformed))
            operation = .watch(.milliseconds(interval))
        case .assign: operation = try .assign(Self.variables(in: single()))
        case .lint: operation = try .lint(paths())
        case .format: operation = try .format(paths())
        case .evaluate: operation = try .evaluate(paths())
        case .render: operation = try .render(single())
        default:
            try MappingRefusal.require(values.isEmpty, MappingRefusal([flag], .malformed))
            let commands: [Option: Operation] = [
                .current: .current, .profiles: .profiles, .devices: .devices, .systemVariables: .systemVariables, .multitouch: .multitouch, .stream: .stream, .publish: .publish, .remove: .remove,
                .guidance: .guidance, .version: .version, .versionNumber: .versionNumber, .help: .help
            ]
            operation = try MappingRefusal.require(commands[option], or: MappingRefusal([flag], .missing))
        }
    }

    public static func variables(in line: String) throws(MappingRefusal) -> [String: VariableValue] {
        let value = try MappingDocument.parse(Data(line.utf8))
        let entries = try MappingValue(value).record().map { key, raw throws(MappingRefusal) in try (key, MappingValue(raw, at: [key]).variable) }
        return Dictionary(uniqueKeysWithValues: entries)
    }

    public static func versionNumber(_ version: String) throws(MappingRefusal) -> Int {
        try version.split(separator: ".").folded(from: 0) { result, part throws(MappingRefusal) in
            let value = try MappingRefusal.require(Int(part), or: MappingRefusal([], .malformed))
            let product = result.multipliedReportingOverflow(by: 100)
            let next = product.partialValue.addingReportingOverflow(value)
            try MappingRefusal.require(!product.overflow && !next.overflow, MappingRefusal([], .malformed))
            return next.partialValue
        }
    }

    public static var help: String {
        Option.allCases.map { option in
            let argument =
                switch option {
                case .select: " NAME"
                case .assign: " JSON"
                case .watch: "[=MILLISECONDS]"
                case .lint, .format, .evaluate: " PATTERNS..."
                case .render: " FILE"
                default: ""
                }
            return option.rawValue + argument
        }.joined(separator: "\n")
    }

    public static func json(_ values: [String: VariableValue]) -> JSONValue { .object(values.mapValues(\.json)) }

    public func fileOutput() throws(MappingRefusal) -> [String]? {
        let patterns: [String]
        switch operation {
        case .lint(let files), .format(let files), .evaluate(let files): patterns = files
        case .render(let path): return try [process(DocumentReference(URL(filePath: path)))]
        default: return nil
        }
        let files = try patterns.map(Self.expand).flatMap(\.self)
        return try files.map(process).filter { !$0.isEmpty }
    }

    private static func expand(_ pattern: String) throws(MappingRefusal) -> [DocumentReference] {
        var matches = unsafe glob_t()
        defer { unsafe globfree(&matches) }
        let status = unsafe glob(pattern, GLOB_TILDE | GLOB_BRACE, nil, &matches)
        switch status {
        case GLOB_NOMATCH: return []
        case 0:
            let pointers = unsafe UnsafeBufferPointer(start: matches.gl_pathv, count: matches.gl_pathc)
            return unsafe pointers.compactMap { pointer in unsafe pointer.map { name in unsafe DocumentReference(URL(filePath: String(cString: name))) } }
        default: throw MappingRefusal([pattern], .malformed)
        }
    }

    private func process(_ reference: DocumentReference) throws(MappingRefusal) -> String {
        let url = reference.url
        let path = url.path(percentEncoded: false)
        func progress(_ line: String) -> String { silent ? "" : line }
        do {
            switch operation {
            case .lint:
                let document = try MappingDocument.read(reference)
                try document.refusals.first?.raise()
                return progress("\(path): ok")
            case .format:
                let contents = try url.contents(maximumBytes: MappingDocument.documentLimit)
                let source = try MappingRefusal.require(contents, or: MappingRefusal([], .missing))
                try url.writeAtomically(Self.formatted(source), permissions: nil)
                return ""
            case .evaluate, .render:
                let contents = try url.contents(maximumBytes: MappingDocument.scriptLimit)
                let script = try MappingRefusal.require(contents.flatMap { String(data: $0, encoding: .utf8) }, or: MappingRefusal([], .malformed))
                switch operation {
                case .evaluate: return try MappingDocument.evaluate(script, mode: .console(reference)).console
                default:
                    let value = try MappingDocument.evaluate(script, mode: .document).value
                    _ = try MappingValue(value).record()
                    return String(decoding: try MappingDocument.data(value), as: UTF8.self)
                }
            default: throw MappingRefusal([], .unsupported)
            }
        } catch let issue as MappingRefusal { throw MappingRefusal([path] + issue.path, issue.reason) } catch { throw MappingRefusal([path], .document(error.localizedDescription)) }
    }

    public static func formatted(_ source: Data) throws(MappingRefusal) -> Data { try MappingDocument.data(MappingDocument.parse(source)) + Data([UInt8(ascii: "\n")]) }
}

// --- [GENERATORS] ----------------------------------------------------------------------

extension MappingDocument {
    static let scriptLimit = 1024 * 1024

    public enum Evaluation: Sendable {
        case document
        case preview
        case console(DocumentReference)
    }

    public static func evaluate(_ script: String, at path: [String] = [], mode: Evaluation = .preview) throws(MappingRefusal) -> (value: JSONValue, console: String) {
        let limit = scriptLimit
        try MappingRefusal.require(script.utf8.count <= limit, MappingRefusal(path, .sizeLimit(limit)))
        let context = try MappingRefusal.require(JSContext(), or: MappingRefusal(path, .script("JavaScriptCore")))
        let filename: String?
        let capture: Bool
        switch mode {
        case .document: (filename, capture) = (nil, false)
        case .preview: (filename, capture) = (nil, true)
        case .console(let file): (filename, capture) = (file.url.resolvingSymlinksInPath().path(percentEncoded: false), true)
        }
        var output = ""
        let log: @convention(block) ([String]) -> Bool = { arguments in
            let prefix = output.isEmpty ? "" : "\n"
            let remaining = limit - output.utf8.count - prefix.utf8.count
            let offsets = arguments.lazy.map { $0.utf8.count + 1 }.reductions(0, +)
            let required =
                zip(arguments, offsets).lazy.map { argument, offset in
                    let supplementary = argument.unicodeScalars.count { $0.value > UInt16.max }
                    let cesu8Bytes = argument.utf8.count + 2 * supplementary
                    return offset + cesu8Bytes
                }.max() ?? 0
            switch required {
            case ...remaining:
                output.append(prefix + arguments.joined(separator: " "))
                return true
            default: return false
            }
        }
        context.setObject(log, forKeyedSubscript: "writeLine" as NSString)
        let module: @convention(block) (String) -> String? = { location in
            let url = URL(filePath: location)
            do { return try url.contents(maximumBytes: limit).flatMap { String(data: $0, encoding: .utf8) } } catch { return nil }
        }
        let modules: Any? = filename.map { _ in module }
        context.setObject(modules, forKeyedSubscript: "moduleSource" as NSString)
        let evaluator = context.evaluateScript(
            #"""
            (function(source, file, capture) {
              const global = this;
              global.console = {log(...args) {
                if (!capture) return;
                if (!writeLine(args.map(String))) throw new RangeError("console output");
              }};
              if (file) {
                const cache = Object.create(null);
                const importer = parent => id => {
                  const path = parent.slice(0, parent.lastIndexOf("/") + 1) + id + ".js";
                  if (cache[path]) return cache[path].exports;
                  const code = moduleSource(path);
                  if (code == null) throw new Error("Cannot load " + path);
                  const module = cache[path] = {exports:{}};
                  Function("module", "exports", "require", "__filename", code)(module, module.exports, importer(path), path);
                  return module.exports;
                };
                global.__main = global.__filename = file;
                global.require = importer(file);
              }
              const result = (0,eval)(source);
              return file ? "null" : JSON.stringify(result === undefined ? null : result);
            })
            """#)
        let result = evaluator?.call(withArguments: [script, filename ?? "", capture])?.toString()
        switch (context.exception, result) {
        case (let exception?, _): throw MappingRefusal(path, .script(exception.toString() ?? "JavaScript"))
        case (nil, let text?): return try (parse(Data(text.utf8)), output)
        case (nil, nil): throw MappingRefusal(path, .malformed)
        }
    }
}

// --- [VARIABLES] -----------------------------------------------------------------------

extension VariableValue {
    var json: JSONValue {
        switch self {
        case .integer(let number): .integer(Int128(number))
        case .boolean(let flag): .bool(flag)
        case .string(let text): .string(text)
        }
    }
}

extension RuleContext {
    public var systemVariables: [String: VariableValue] {
        let fields: [Fact] = [.milliseconds, .scrollsNaturally, .language, .usesStandardFunctionKeys]
        return Dictionary(uniqueKeysWithValues: fields.map { ($0.rawValue, self[$0]) })
    }

    public var multitouchVariables: [String: VariableValue] { contacts.facts }
}
