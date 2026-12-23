using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.ControlFlow;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QueryBindRule() : CompilationStartAnalyzer(Descriptors.QueryBind) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        IAssemblySymbol? effects = host.Table(static start => new LanguageExtSymbols(start)).Prelude?.ContainingAssembly;
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        return [
            new AnalyzerAction.Syntax([SyntaxKind.QueryExpression], (node, analysis)
                => node is QueryExpressionSyntax {
                    ContainsDirectives: false,
                    FromClause: { Type: null } first,
                    Body: { Clauses: [FromClauseSyntax { Type: null } second], Continuation: null,
                        SelectOrGroup: SelectClauseSyntax { Expression: IdentifierNameSyntax selected } },
                }
                    && analysis.SemanticModel is var model
                    && IsSame(model.GetSymbolInfo(selected, analysis.CancellationToken).Symbol, model.GetDeclaredSymbol(second, analysis.CancellationToken))
                    && model.GetOperation(node, analysis.CancellationToken)
                        is ITranslatedQueryOperation { Operation: IInvocationOperation { TargetMethod: var query, Type: { } result } } translated
                    && !IsCapturedAsSyntax(translated, host)
                    && (IsSame(query.ContainingAssembly, effects) ? "Bind" : IsSame(query.ContainingType, enumerable) ? nameof(Enumerable.SelectMany) : null) is { } name
                    && new SelectorCall(first.Expression, second.Expression, first.Identifier) is var call
                    && call.Bind(model, node.SpanStart, name) is { } method
                    && IsSame(query.ContainingAssembly, method.ContainingAssembly) && SymbolEqualityComparer.Default.Equals(method.ReturnType, result)
                        ? [
                            Descriptors.QueryBind.With(
                                node.GetLocation(), model,
                                [call.Replace(model, node.Parent is ParenthesizedExpressionSyntax outer ? outer : node, method, model.GetDeclaredSymbol(first, analysis.CancellationToken))],
                                analysis.CancellationToken, second, selected, first.Expression, name, first.Identifier.ValueText, second.Expression),
                        ]
                        : []),
        ];
    }
}
