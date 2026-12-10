import SwiftCompilerPlugin
import SwiftSyntaxMacros

// --- [COMPOSITION] ---------------------------------------------------------------------

@main
struct ErrorsMacrosPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [ErrorReasonMacro.self]
}
