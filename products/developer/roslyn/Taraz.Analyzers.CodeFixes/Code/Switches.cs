using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Editing;

namespace Taraz.Analyzers.CodeFixes.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(CatchAllArmCodeFix))]
public sealed class CatchAllArmCodeFix() : RuleCodeFix(new Fix(
    Descriptors.s_coveredCatchAll,
    static (site, _) => FormattableString.Invariant($"Delete `{site.FirstAncestorOrSelf<SwitchExpressionArmSyntax>()!}`"),
    RemovedAsync)) {
    private static async Task<Document> RemovedAsync(Document document, ImmutableArray<Diagnostic> diagnostics, CancellationToken cancellation) {
        SyntaxNode root = (await document.GetSyntaxRootAsync(cancellation).ConfigureAwait(false))!;
        SemanticModel model = (await document.GetSemanticModelAsync(cancellation).ConfigureAwait(false))!;
        SyntaxGenerator generator = SyntaxGenerator.GetGenerator(document);
        ILookup<SwitchExpressionSyntax, int> removed = (from diagnostic in diagnostics
                                                        let arm = Site(root, diagnostic.Location).FirstAncestorOrSelf<SwitchExpressionArmSyntax>()!
                                                        let switched = (SwitchExpressionSyntax)arm.Parent!
                                                        select (Switch: switched, Position: switched.Arms.IndexOf(arm)))
            .ToLookup(static found => found.Switch, static found => found.Position);
        return document.WithSyntaxRoot(root.ReplaceNodes(removed.Select(static group => group.Key), (original, current) => {
            SwitchExpressionSyntax kept = current.RemoveNodes(current.Arms.Where((_, index) => removed[original].Contains(index)),
                SyntaxRemoveOptions.KeepExteriorTrivia | SyntaxRemoveOptions.KeepUnbalancedDirectives | SyntaxRemoveOptions.AddElasticMarker)!;
            TypeInfo previous = model.GetTypeInfo(original, cancellation);
            ITypeSymbol? inferred = model.GetSpeculativeTypeInfo(original.SpanStart, kept, SpeculativeBindingOption.BindAsExpression).Type;
            return SymbolEqualityComparer.IncludeNullability.Equals(previous.Type, inferred)
                ? kept
                : (previous.Type ?? previous.ConvertedType) switch {
                    ITypeSymbol type and ({ CanBeReferencedByName: true } or IArrayTypeSymbol or IDynamicTypeSymbol or IPointerTypeSymbol or IFunctionPointerTypeSymbol) =>
                        SyntaxFactory.CastExpression(Punctuation(SyntaxKind.OpenParenToken), TypeExpression(generator, type),
                            Punctuation(SyntaxKind.CloseParenToken), SyntaxFactory.ParenthesizedExpression(
                                Punctuation(SyntaxKind.OpenParenToken), kept.WithoutTrivia(), Punctuation(SyntaxKind.CloseParenToken)))
                        .WithTriviaFrom(kept),
                    _ => current,
                };
        }));
    }
}
