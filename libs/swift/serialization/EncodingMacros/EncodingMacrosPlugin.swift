internal import SwiftCompilerPlugin
internal import SwiftSyntaxMacros

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main struct EncodingMacrosPlugin: CompilerPlugin { let providingMacros: [any Macro.Type] = [CaseDescriptionMacro.self, DefaultedCodableMacro.self, DomainErrorMacro.self, TaggedCodableMacro.self] }
