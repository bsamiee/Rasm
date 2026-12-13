using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Editing;
using Microsoft.CodeAnalysis.Formatting;
using Microsoft.CodeAnalysis.Operations;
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

    private static void Bound(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) {
        QueryExpressionSyntax query = (QueryExpressionSyntax)site;
        SemanticModel model = editor.SemanticModel;
        ISymbol? range = model.GetDeclaredSymbol(query.FromClause, cancellation);
        ExpressionSyntax body = ((FromClauseSyntax)query.Body.Clauses[0]).Expression;
        DataFlowAnalysis? flow = model.AnalyzeDataFlow(body);
        bool reads = range is null || flow is not { Succeeded: true } || flow.ReadInside.Contains(range, SymbolEqualityComparer.Default);
        bool captures = flow is not { Succeeded: true } || flow.DataFlowsIn.Any(symbol => !SymbolEqualityComparer.Default.Equals(symbol, range))
            || flow.UsedLocalFunctions.Any(static method => !method.IsStatic);
        bool forwarded = body is InvocationExpressionSyntax { Expression: IdentifierNameSyntax receiver, ArgumentList.Arguments: [{ Expression: IdentifierNameSyntax item }] }
            && SymbolEqualityComparer.Default.Equals(model.GetSymbolInfo(item, cancellation).Symbol, range)
            && model.GetSymbolInfo(receiver, cancellation).Symbol is IParameterSymbol { Type: INamedTypeSymbol { TypeKind: TypeKind.Delegate, NullableAnnotation: not NullableAnnotation.Annotated } } parameter
            && model.GetOperation(query, cancellation) is ITranslatedQueryOperation { Operation: IInvocationOperation original }
            && original.Arguments.Any(argument => SymbolEqualityComparer.Default.Equals(argument.Parameter?.Type, parameter.Type))
            && query.FirstAncestorOrSelf<ArrowExpressionClauseSyntax>() is { Parent: MethodDeclarationSyntax } method
            && model.AnalyzeDataFlow(method.Expression) is { Succeeded: true } scope && !scope.WrittenInside.Contains(parameter, SymbolEqualityComparer.Default);
        Replaced(editor, site.Parent is ParenthesizedExpressionSyntax parent ? parent : site, (current, generator) => {
            QueryExpressionSyntax held = current is ParenthesizedExpressionSyntax group ? (QueryExpressionSyntax)group.Expression : (QueryExpressionSyntax)current;
            FromClauseSyntax first = held.FromClause;
            FromClauseSyntax second = (FromClauseSyntax)held.Body.Clauses[0];
            ExpressionSyntax next = forwarded ? ((InvocationExpressionSyntax)second.Expression).Expression : second.Expression;
            SyntaxTriviaList Between(int start, int end) => Following(current.DescendantTrivia(TextSpan.FromBounds(start, end)));
            SyntaxTriviaList leading = Between(first.Expression.Span.End, next.SpanStart);
            ExpressionSyntax step = next.WithoutLeadingTrivia().WithTrailingTrivia(Between(next.Span.End, current.Span.End));
            return Invoked(Access(Parenthesized(first.Expression.WithoutTrivia()), Identifier(generator, diagnostic.Properties[nameof(Descriptors.QueryBind)]!)),
                    [forwarded ? step.WithLeadingTrivia(leading) : SyntaxFactory.SimpleLambdaExpression(default, captures ? default : SyntaxFactory.TokenList(Punctuation(SyntaxKind.StaticKeyword)),
                        SyntaxFactory.Parameter(reads ? first.Identifier.WithoutTrivia() : SyntaxFactory.Identifier("_").WithoutTrivia()), Punctuation(SyntaxKind.EqualsGreaterThanToken).WithTrailingTrivia(leading), block: null, step)])
                .WithLeadingTrivia(current.GetLeadingTrivia().Concat(Relocated(current.DescendantTrivia(TextSpan.FromBounds(current.SpanStart, first.Expression.SpanStart)))))
                .WithTrailingTrivia(current.GetTrailingTrivia()).WithAdditionalAnnotations(Formatter.Annotation);
        });
    }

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
