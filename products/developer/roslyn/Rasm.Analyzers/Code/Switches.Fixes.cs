using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp.Syntax;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(CatchAllArmCodeFix))]
public sealed class CatchAllArmCodeFix() : RasmCodeFix(new Fix(
    Descriptors.CoveredCatchAll,
    static (site, _) => FormattableString.Invariant($"Delete `{site.FirstAncestorOrSelf<SwitchExpressionArmSyntax>()!}`"),
    Edited(static (editor, site, _, _) => editor.RemoveNode(site.FirstAncestorOrSelf<SwitchExpressionArmSyntax>()!, SyntaxRemoveOptions.KeepExteriorTrivia | SyntaxRemoveOptions.KeepUnbalancedDirectives | SyntaxRemoveOptions.AddElasticMarker))));
