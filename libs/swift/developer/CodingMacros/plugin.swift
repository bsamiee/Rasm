internal import SwiftCompilerPlugin
internal import SwiftSyntaxMacros

// --- [COMPOSITION] ---------------------------------------------------------------------

@main struct CodingMacrosPlugin: CompilerPlugin { let providingMacros: [any Macro.Type] = [ErrorReasonMacro.self, TaggedEncodableMacro.self, TaggedDecodableMacro.self, TaggedCodableMacro.self] }
