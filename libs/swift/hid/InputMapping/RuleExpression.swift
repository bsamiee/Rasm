internal import Algorithms
internal import Darwin
internal import Encoding
internal import Expressions
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct RuleExpression: Codable, Hashable, Sendable {
    public struct Fault: CustomStringConvertible, Hashable, Sendable {
        public enum Kind: Hashable, Sendable {
            case unknown
            case syntax
            case token
            case numeric
            case symbol
            case lexer
            case synthesis
            case helper
            case parser

            fileprivate init(_ fault: expression_fault) {
                self =
                    switch fault {
                    case .unknown: .unknown
                    case .syntax: .syntax
                    case .token: .token
                    case .numeric: .numeric
                    case .symbol: .symbol
                    case .lexer: .lexer
                    case .synthesis: .synthesis
                    case .helper: .helper
                    case .parser: .parser
                    }
            }
        }

        public let kind: Kind
        public let offset: Int
        public let line: Int
        public let column: Int
        public let token: String
        public let message: String

        public var description: String { "\(line):\(column) \(message)" }
    }

    private enum Root: Sendable {
        case constant(Double)
        case program(Program)
    }

    private struct Dialect: Sendable {
        static let karabiner = Self(loopLimit: 100, textSuffix: "_string", features: [.language, .constants, .vector_bounds])

        let loopLimit: UInt64
        let textSuffix: String
        let features: expression_feature_flags
    }

    public let source: String
    private let root: Root

    public init(constant value: Int64) {
        source = String(value)
        root = .constant(Double(value))
    }

    public init(_ source: String) throws(InputMappingError) {
        self.source = source
        root = try .program(Program(source))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source }

    public func hash(into hasher: inout Hasher) { hasher.combine(source) }

    public init(from decoder: any Decoder) throws(any Error) { try self.init(decoder.singleValueContainer().decode(String.self)) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.singleValueContainer()
        try container.encode(source)
    }

    public func evaluate(in context: RuleContext, binding values: [String: Double] = [:]) -> Double? {
        switch root {
        case .constant(let value): value
        case .program(let program): program.value(in: context, binding: values)
        }
    }

    private final class Library: Sendable {
        private static let found = AtomicLazyReference<Library>()

        let table: expression_interface

        @unsafe private init?(_ path: String?) {
            let image = unsafe dlopen(path, path == nil ? RTLD_LAZY : RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE)
            let verify = unsafe image.flatMap { image in unsafe dlsym(image, "expression_interface_verify") }
            let read = unsafe image.flatMap { image in unsafe dlsym(image, "expression_interface_read") }
            switch unsafe (verify, read) {
            case (let verify?, let read?) where unsafe unsafeBitCast(verify, to: expression_interface_verifier.self)(interfaceDigestForExpressions) == .done:
                unsafe table = unsafeBitCast(read, to: expression_interface_reader.self)().pointee
            case (.some, .some), (.some, nil), (nil, .some), (nil, nil): return nil
            }
        }

        static func loaded() throws(InputMappingError) -> Library {
            switch found.load() {
            case let library?: return library
            case nil:
                let name = "lib\(libraryNameForExpressions).dylib"
                let folders = [Bundle.main.privateFrameworksURL, Bundle.main.executableURL?.deletingLastPathComponent()]
                let paths: [String?] = [nil, "@rpath/\(name)", name] + folders.compactMap { $0?.appending(component: name).path(percentEncoded: false) }
                let opened = paths.lazy.compactMap { path in unsafe Library(path) }.first
                return try found.storeIfNil(InputMappingError.require(opened, or: .expressionsUnavailable))
            }
        }
    }

    @safe private final class Program: Sendable {
        private let library: Library
        @unsafe private let owner: Mutex<expression_program>
        private let numbers: [(name: String, place: Int)]
        private let texts: [(name: String, place: Int)]

        init(_ source: String) throws(InputMappingError) {
            let library = try Library.loaded()
            let bytes = Array(source.utf8)
            var table = unsafe expression_symbol_table(
                symbols: nil, symbol_count: 0, constants: nil, constant_count: 0, functions: nil, function_count: 0,
                resolve: { _, name in unsafe String(cString: name).hasSuffix(Dialect.karabiner.textSuffix) ? .string : .scalar }, context: nil)
            let dialect = Dialect.karabiner
            var settings = expression_settings(iterations: dialect.loopLimit, stack_depth: 0, node_depth: 0, vector_size: 0, compilation: 0, features: dialect.features)
            var made: expression_program?
            var failure: expression_error?
            let status = unsafe library.table.program_create(bytes, bytes.count, &table, &settings, &made, &failure)
            let fault = unsafe failure.flatMap { error -> Fault? in
                var rows: UnsafePointer<expression_diagnostic>?
                var count = 0
                unsafe library.table.error_diagnostics_read(error, &rows, &count)
                let first = unsafe UnsafeBufferPointer(start: rows, count: count).first.map { row in
                    unsafe Fault(kind: Fault.Kind(row.fault), offset: row.offset, line: row.line, column: row.column, token: String(cString: row.token), message: String(cString: row.message))
                }
                unsafe library.table.error_destroy(error)
                return first
            }
            let unexplained = Fault(kind: .unknown, offset: 0, line: 0, column: 0, token: "", message: "")
            let program = try unsafe InputMappingError.require(status == .done ? made : nil, or: .invalidExpression(fault ?? unexplained))
            var rows: UnsafePointer<expression_symbol>?
            var count = 0
            unsafe library.table.program_symbols_read(program, &rows, &count)
            let listed = unsafe UnsafeBufferPointer(start: rows, count: count).enumerated().map { place, row in unsafe (name: String(cString: row.name), place: place, kind: row.kind) }
            numbers = listed.filter { $0.kind == .scalar }.map { ($0.name, $0.place) }
            texts = listed.filter { $0.kind == .string }.map { ($0.name, $0.place) }
            self.library = library
            unsafe owner = Mutex(program)
        }

        deinit { unsafe owner.withLock { program in unsafe library.table.program_destroy(program) } }

        func value(in context: RuleContext, binding values: [String: Double]) -> Double? {
            let strings = texts.map { symbol in Array(Self.text(symbol.name, in: context).utf8) }
            let starts = strings.reductions(0) { start, string in start + string.count }
            let arena = Array(strings.joined())
            let scalars: [(place: Int, scalar: Double)] = numbers.map { symbol in (symbol.place, values[symbol.name] ?? Self.number(symbol.name, in: context)) }
            let spans: [(place: Int, start: Int, size: Int)] = zip(texts, zip(starts, strings)).map { symbol, span in (symbol.place, span.0, span.1.count) }
            return unsafe owner.withLock { program in
                arena.withUnsafeBytes { bytes -> Double? in
                    let frame =
                        unsafe scalars.map { slot in unsafe expression_value(symbol: slot.place, bytes: nil, size: 0, elements: nil, count: 0, scalar: slot.scalar, kind: .scalar) }
                        + spans.map { slot in
                            unsafe expression_value(
                                symbol: slot.place, bytes: bytes.baseAddress.map { base in unsafe base + slot.start }, size: slot.size, elements: nil, count: 0, scalar: 0, kind: .string)
                        }
                    var result = unsafe expression_result()
                    let status = unsafe library.table.program_evaluate(program, frame, frame.count, &result, nil)
                    let answer: Double = unsafe result.value
                    return status == .done && !answer.isNaN ? answer : nil
                }
            }
        }

        private static func variable(_ name: String, in context: RuleContext) -> VariableValue? {
            context[variable: name] ?? context.variables.lazy.filter { key, _ in key.caseInsensitiveCompare(name) == .orderedSame }.min { first, second in first.key < second.key }?.value
        }

        private static func number(_ name: String, in context: RuleContext) -> Double {
            switch variable(name, in: context) {
            case .integer(let value)?: Double(value)
            case .boolean(true)?: 1
            case .boolean(false)?, .string?, nil: 0
            }
        }

        private static func text(_ name: String, in context: RuleContext) -> String {
            switch variable(name, in: context) {
            case .string(let value)?: value
            case .integer?, .boolean?, nil: ""
            }
        }
    }
}
