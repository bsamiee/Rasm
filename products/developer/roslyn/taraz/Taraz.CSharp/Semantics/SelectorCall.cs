using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;

namespace Taraz.CSharp.Semantics;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SelectorCall(ExpressionSyntax Source, ExpressionSyntax Body, SyntaxToken Parameter = default) {
    internal IMethodSymbol? Bind(SemanticModel model, int position, string method)
        => model.GetSpeculativeSymbolInfo(
            position,
            SyntaxFactory.InvocationExpression(
                SyntaxFactory.MemberAccessExpression(
                    SyntaxKind.SimpleMemberAccessExpression, SyntaxFactory.ParenthesizedExpression(Source.WithoutTrivia()), SyntaxFactory.IdentifierName(method)),
                SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(
                    Parameter.RawKind is 0 ? Body.WithoutTrivia() : SyntaxFactory.SimpleLambdaExpression(SyntaxFactory.Parameter(Parameter.WithoutTrivia()), Body.WithoutTrivia()))))),
            SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol bound ? bound : null;

    internal Edit Replace(SemanticModel model, SyntaxNode target, IMethodSymbol method, ISymbol? parameter) {
        bool IsInBody(ISymbol symbol)
            => SymbolEqualityComparer.Default.Equals(symbol, parameter)
            || symbol.Locations.Any(location => location.SourceTree == Body.SyntaxTree && Body.Span.Contains(location.SourceSpan));
        return model.AnalyzeDataFlow(Body) is { Succeeded: true } flow
            && flow.DataFlowsIn.Concat(flow.WrittenInside).Concat(flow.CapturedInside).All(IsInBody)
            && flow.UsedLocalFunctions.All(function => function.IsStatic || IsInBody(function))
                ? Edits.Replace(target, $"{Source}.{method}(static {Parameter} => {Body})")
                : Edits.Replace(target, $"{Source}.{method}({Parameter} => {Body})");
    }
}
