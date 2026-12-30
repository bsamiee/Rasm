using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class BannedSymbolAnalyzer(DiagnosticDescriptor rule) : CompilationStartAnalyzer(rule) {
    internal sealed override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        (ISymbol Symbol, string Reason)[] entries = [
            .. from row in host.Rows("BannedSymbols")
               where row.Length is 2 && row[1].Length > 0
               from symbol in host.Members(row[0])
               select (symbol, Reason: row[1]),
        ];
        ImmutableDictionary<ISymbol, string> members = entries
            .Where(static entry => entry.Symbol is not INamedTypeSymbol)
            .GroupBy(static entry => entry.Symbol, DeclarationComparer.s_shared)
            .ToImmutableDictionary(static group => group.Key, static group => group.First().Reason, DeclarationComparer.s_shared, StringComparer.Ordinal);
        ImmutableDictionary<ISymbol, string> types = entries
            .Where(static entry => entry.Symbol is INamedTypeSymbol)
            .GroupBy(static entry => entry.Symbol, DeclarationComparer.s_shared)
            .ToImmutableDictionary(static group => group.Key, static group => group.First().Reason, DeclarationComparer.s_shared, StringComparer.Ordinal);
        DiagnosticDescriptor descriptor = SupportedDiagnostics[0];
        return [
            .. members.IsEmpty
                ? ImmutableArray<AnalyzerAction>.Empty
                : [new AnalyzerAction.MemberReference([.. members.Keys], (operation, _)
                    => TargetSymbol(operation) is { } target && members.TryGetValue(target, out string? reason)
                        ? [Diagnostic.Create(descriptor, operation.Syntax.GetLocation(), DisplayName(target), reason)]
                        : [])],
            .. types.IsEmpty
                ? ImmutableArray<AnalyzerAction>.Empty
                : [
                    new AnalyzerAction.Syntax([SyntaxKind.IdentifierName, SyntaxKind.GenericName], (node, analysis)
                        => !IsExcluded(node, analysis.SemanticModel, analysis.CancellationToken)
                            && BannedType(analysis.SemanticModel.GetSymbolInfo(node, analysis.CancellationToken).Symbol) is { } type
                            && types.TryGetValue(type.OriginalDefinition, out string? reason)
                            ? [Diagnostic.Create(descriptor, node.GetLocation(), type.Name, reason)]
                            : []),
                    new AnalyzerAction.Operation([OperationKind.ObjectCreation], (operation, _)
                        => operation.Syntax is ImplicitObjectCreationExpressionSyntax
                            && operation.Type is INamedTypeSymbol type
                            && types.TryGetValue(type.OriginalDefinition, out string? reason)
                            ? [Diagnostic.Create(descriptor, operation.Syntax.GetLocation(), type.Name, reason)]
                            : []),
                ],
        ];
    }

    private static INamedTypeSymbol? BannedType(ISymbol? symbol)
        => symbol switch {
            INamedTypeSymbol type => type,
            IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: { } owner } => owner,
            _ => null,
        };

    private static bool IsExcluded(SyntaxNode node, SemanticModel model, CancellationToken token)
        => node.Ancestors().Any(static ancestor => ancestor is CrefSyntax)
        || node.Ancestors().OfType<InvocationExpressionSyntax>().Any(invocation
            => invocation.Expression is IdentifierNameSyntax { Identifier.ValueText: "nameof" }
            && model.GetOperation(invocation, token) is INameOfOperation);
}
