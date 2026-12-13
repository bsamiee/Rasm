internal import SwiftCompilerPlugin
internal import SwiftSyntaxMacros

// --- [COMPOSITION] ---------------------------------------------------------------------

@main struct EncodingMacrosPlugin: CompilerPlugin { let providingMacros: [any Macro.Type] = [DomainErrorMacro.self, ErrorReasonMacro.self, OptionSetMacro.self, TaggedCodableMacro.self] }
