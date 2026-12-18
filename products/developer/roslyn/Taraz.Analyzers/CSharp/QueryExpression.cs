using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.LanguageExt;

namespace Taraz.Analyzers.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Closures {
    internal static bool Static(SemanticModel model, ExpressionSyntax body, ISymbol? parameter)
        => model.AnalyzeDataFlow(body) is { Succeeded: true } flow && flow.DataFlowsIn.All(symbol => SymbolEqualityComparer.Default.Equals(symbol, parameter))
        && flow.UsedLocalFunctions.All(static method => method.IsStatic);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QueryBindRule() : CompilationStartAnalyzer(Descriptors.QueryBind) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        IAssemblySymbol? effects = host.Table(static held => new LanguageExtSymbols(held)).Prelude?.ContainingAssembly;
        INamedTypeSymbol? sequence = host.Type(typeof(Enumerable));
        return [new AnalyzerAction.SyntaxNode([SyntaxKind.QueryExpression], (node, analysis) => {
            if (node is QueryExpressionSyntax {
                    ContainsDirectives: false,
                    FromClause: { Type: null } first,
                    Body: { Clauses: [FromClauseSyntax { Type: null } second], Continuation: null,
                        SelectOrGroup: SelectClauseSyntax { Expression: IdentifierNameSyntax selected } },
                }
                && analysis.SemanticModel is var model
                && model.GetSymbolInfo(selected, analysis.CancellationToken).Symbol is IRangeVariableSymbol returned
                && model.GetDeclaredSymbol(first, analysis.CancellationToken) is var range
                && Same(returned, model.GetDeclaredSymbol(second, analysis.CancellationToken))
                && model.GetOperation(node, analysis.CancellationToken)
                    is ITranslatedQueryOperation { Operation: IInvocationOperation { TargetMethod: var query, Type: { } result } } translated
                && !Quoted(translated, host)
                && (Same(query.ContainingAssembly, effects) ? "Bind" : Same(query.ContainingType, sequence) ? nameof(Enumerable.SelectMany) : null) is { } name
                && SyntaxFactory.InvocationExpression(
                    SyntaxFactory.MemberAccessExpression(
                        SyntaxKind.SimpleMemberAccessExpression, SyntaxFactory.ParenthesizedExpression(first.Expression.WithoutTrivia()), SyntaxFactory.IdentifierName(name)),
                    SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(
                        SyntaxFactory.SimpleLambdaExpression(SyntaxFactory.Parameter(first.Identifier.WithoutTrivia()), second.Expression.WithoutTrivia()))))) is var bound
                && model.GetSpeculativeSymbolInfo(node.SpanStart, bound, SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol target
                && Same(query.ContainingAssembly, target.ContainingAssembly) && SymbolEqualityComparer.Default.Equals(target.ReturnType, result)
                && (node.Parent as ParenthesizedExpressionSyntax ?? node) is var held)
                analysis.ReportDiagnostic(Descriptors.QueryBind.With(
                    node.GetLocation(), model,
                    [
                        Closures.Static(model, second.Expression, range)
                            ? Edits.Replace(held, $"{first.Expression}.{target}(static {first.Identifier} => {second.Expression})")
                            : Edits.Replace(held, $"{first.Expression}.{target}({first.Identifier} => {second.Expression})"),
                    ],
                    analysis.CancellationToken, second, selected, first.Expression, name, first.Identifier.ValueText, second.Expression));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QueryKeywordNameRule() : CompilationStartAnalyzer(Descriptors.QueryKeywordName) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [new AnalyzerAction.SyntaxNode([SyntaxKind.QueryExpression], static (node, analysis) => {
            foreach (IdentifierNameSyntax name in node.DescendantNodes(child => child == node || child is not QueryExpressionSyntax).OfType<IdentifierNameSyntax>()
                .Where(held => held.Parent is not NameColonSyntax && SyntaxFacts.IsQueryContextualKeyword(SyntaxFacts.GetContextualKeywordKind(held.Identifier.ValueText))
                    && analysis.SemanticModel.GetSymbolInfo(held, analysis.CancellationToken).Symbol is ILocalSymbol or IParameterSymbol or IRangeVariableSymbol))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.QueryKeywordName, name.GetLocation(), name.Identifier.ValueText));
        })];
}
