internal import SwiftCompilerPlugin
internal import SwiftSyntaxMacros

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main struct EncodingMacrosPlugin: CompilerPlugin { let providingMacros: [any Macro.Type] = [DomainErrorMacro.self, ErrorReasonMacro.self, OptionSetMacro.self, TaggedCodableMacro.self] }
