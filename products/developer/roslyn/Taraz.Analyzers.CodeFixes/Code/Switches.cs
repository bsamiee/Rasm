using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp.Syntax;

namespace Taraz.Analyzers.CodeFixes.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(CatchAllArmCodeFix))]
public sealed class CatchAllArmCodeFix() : RuleCodeFix(new Fix(
    Descriptors.s_coveredCatchAll,
    static (site, _) => FormattableString.Invariant($"Delete `{site.FirstAncestorOrSelf<SwitchExpressionArmSyntax>()!}`"),
    Edited(static (editor, site, _, _) => editor.RemoveNode(site.FirstAncestorOrSelf<SwitchExpressionArmSyntax>()!, SyntaxRemoveOptions.KeepExteriorTrivia | SyntaxRemoveOptions.KeepUnbalancedDirectives | SyntaxRemoveOptions.AddElasticMarker))));
