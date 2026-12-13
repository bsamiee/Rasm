using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Editing;
using Microsoft.CodeAnalysis.Formatting;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.CodeFixes.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(ExpressionsCodeFix))]
public sealed class ExpressionsCodeFix() : RuleCodeFix(
    new Fix(Descriptors.EscapeCharacter, static (_, _) => @"Write `\e`", static async (document, diagnostics, cancellation) => {
        SourceText text = await document.GetTextAsync(cancellation).ConfigureAwait(false);
        SyntaxNode root = (await document.GetSyntaxRootAsync(cancellation).ConfigureAwait(false))!;
        SemanticModel model = (await document.GetSemanticModelAsync(cancellation).ConfigureAwait(false))!;
        return document.WithText(text.WithChanges(diagnostics.Select(diagnostic => diagnostic.Location.SourceSpan switch {
            var escape when text[escape.Start] is '\\' => new TextChange(escape, @"\e"),
            var value => new TextChange(value, model.GetTypeInfo(Site(root, diagnostic.Location), cancellation).Type?.SpecialType is SpecialType.System_String ? "\"\\e\"" : @"'\e'"),
        })));
    }),
    new Fix(Descriptors.TrailingComma, static (_, _) => "Place the trailing comma the list's lines call for", static async (document, diagnostics, cancellation) =>
        document.WithText((await document.GetTextAsync(cancellation).ConfigureAwait(false))
            .WithChanges(diagnostics.Select(static diagnostic => new TextChange(diagnostic.Location.SourceSpan, diagnostic.Location.SourceSpan.IsEmpty ? "," : ""))))),
    new Fix(Descriptors.QueryBind, static (site, _) => FormattableString.Invariant($"Write `{((QueryExpressionSyntax)site).FromClause.Expression}` with one continuation"), Edited(Bound)),
    new Fix(Descriptors.FoldedSum, static (site, _) => FormattableString.Invariant($"Write `{site.FirstAncestorOrSelf<InvocationExpressionSyntax>()!.Expression}` as `Sum`"), Edited(Summed))) {

    // --- [QUERIES]

    private static void Bound(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) =>
        Replaced(editor, site, (current, generator) =>
            current is QueryExpressionSyntax { FromClause: var first, Body.Clauses: [FromClauseSyntax second] }
                ? Invoked(Access(Parenthesized(first.Expression), Identifier(generator, diagnostic.Properties[nameof(Descriptors.QueryBind)]!)),
                        [SyntaxFactory.SimpleLambdaExpression(SyntaxFactory.Parameter(first.Identifier.WithoutTrivia()), second.Expression.WithoutTrivia())])
                    .WithTriviaFrom(current).WithAdditionalAnnotations(Formatter.Annotation)
                : current);

    // --- [FOLDS]

    private static void Summed(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) =>
        Replaced(editor, site.FirstAncestorOrSelf<InvocationExpressionSyntax>()!, (current, generator) =>
            (current, editor.OriginalRoot.FindNode(diagnostic.AdditionalLocations[0].SourceSpan, getInnermostNodeForTie: true), editor.OriginalRoot.FindToken(diagnostic.AdditionalLocations[1].SourceSpan.Start)) is
                (InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }, ExpressionSyntax term, { Parent: ParameterSyntax { Parent.Parent: LambdaExpressionSyntax step } item })
            && editor.SemanticModel.GetTypeInfo(term, cancellation) is var typed
                ? Invoked(access.WithName(Identifier(generator, nameof(Enumerable.Sum))), [
                        SyntaxFactory.SimpleLambdaExpression(default, step.Modifiers, SyntaxFactory.Parameter(item.Identifier.WithoutTrivia()), Punctuation(SyntaxKind.EqualsGreaterThanToken), block: null,
                            SymbolEqualityComparer.Default.Equals(typed.Type, typed.ConvertedType) || typed.ConvertedType is null
                                ? term.WithoutTrivia()
                                : (ExpressionSyntax)generator.CastExpression(typed.ConvertedType, term.WithoutTrivia())),
                    ])
                    .WithTriviaFrom(current).WithAdditionalAnnotations(Formatter.Annotation)
                : current);
}
