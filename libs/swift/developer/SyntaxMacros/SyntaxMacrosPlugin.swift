internal import SwiftCompilerPlugin
internal import SwiftSyntaxMacros

// --- [COMPOSITION] ---------------------------------------------------------------------

@main
struct SyntaxMacrosPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [
        ErrorReasonMacro.self,
        TaggedEncodableMacro.self,
        TaggedDecodableMacro.self,
        TaggedCodableMacro.self,
    ]
}
