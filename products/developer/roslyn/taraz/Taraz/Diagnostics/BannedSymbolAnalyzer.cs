using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class BannedSymbolAnalyzer(DiagnosticDescriptor rule) : CompilationStartAnalyzer(rule) {
    internal sealed override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ILookup<ISymbol, string> reasons = (
            from row in host.Rows("BannedSymbols")
            where row is [_, { Length: > 0 }]
            from symbol in host.Members(row[0])
            select (Symbol: symbol, Reason: row[1])).ToLookup(static row => row.Symbol, static row => row.Reason, DeclarationComparer.s_shared);
        ImmutableArray<ISymbol> members = [.. from entry in reasons where entry.Key is not INamedTypeSymbol select entry.Key];
        DiagnosticDescriptor descriptor = SupportedDiagnostics[0];
        if (!members.IsEmpty)
            yield return new AnalyzerAction.MemberReference(members, (operation, _)
                => TargetSymbol(operation) is { } target && reasons[target].FirstOrDefault() is { } reason
                    ? [Diagnostic.Create(descriptor, operation.Syntax.GetLocation(), DisplayName(target), reason)]
                    : []);
        if (members.Length == reasons.Count) yield break;
        yield return new AnalyzerAction.Syntax([SyntaxKind.IdentifierName, SyntaxKind.GenericName], (node, analysis)
            => BannedType(analysis.SemanticModel.GetSymbolInfo(node, analysis.CancellationToken).Symbol) is { } type
                && reasons[type].FirstOrDefault() is { } reason && !IsExcluded(node, analysis.SemanticModel, analysis.CancellationToken)
                ? [Diagnostic.Create(descriptor, node.GetLocation(), type.Name, reason)]
                : []);
        yield return new AnalyzerAction.Operation([OperationKind.ObjectCreation], (operation, _)
            => operation.Syntax is ImplicitObjectCreationExpressionSyntax && operation.Type is INamedTypeSymbol type && reasons[type].FirstOrDefault() is { } reason
                ? [Diagnostic.Create(descriptor, operation.Syntax.GetLocation(), type.Name, reason)]
                : []);
    }

    private static INamedTypeSymbol? BannedType(ISymbol? symbol)
        => symbol switch {
            INamedTypeSymbol type => type,
            IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: { } owner } => owner,
            _ => null,
        };

    private static bool IsExcluded(SyntaxNode node, SemanticModel model, CancellationToken token)
        => node.Ancestors().Any(ancestor => ancestor is CrefSyntax
            || (ancestor is InvocationExpressionSyntax { Expression: IdentifierNameSyntax { Identifier.ValueText: "nameof" } } invocation
                && model.GetOperation(invocation, token) is INameOfOperation));
}
