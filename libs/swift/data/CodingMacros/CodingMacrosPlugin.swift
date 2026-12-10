import SwiftCompilerPlugin
import SwiftSyntaxMacros

// --- [COMPOSITION] ---------------------------------------------------------------------

@main
struct CodingMacrosPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [
        TaggedEncodableMacro.self,
        TaggedDecodableMacro.self,
    ]
}
