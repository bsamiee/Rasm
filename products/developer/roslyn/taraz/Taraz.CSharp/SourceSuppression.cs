using System.Diagnostics.CodeAnalysis;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SuppressionRule() : CompilationStartAnalyzer(Descriptors.Suppression) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? conditional = host.Type(typeof(SuppressMessageAttribute));
        INamedTypeSymbol? unconditional = host.Type("T:System.Diagnostics.CodeAnalysis.UnconditionalSuppressMessageAttribute");
        return [
            new AnalyzerAction.SyntaxTree(static analysis => {
                foreach (PragmaWarningDirectiveTriviaSyntax pragma in analysis.Tree.GetRoot(analysis.CancellationToken)
                    .DescendantTrivia(static node => node.ContainsDirectives).Where(static trivia => trivia.IsKind(SyntaxKind.PragmaWarningDirectiveTrivia))
                    .Select(static trivia => trivia.GetStructure()).OfType<PragmaWarningDirectiveTriviaSyntax>()
                    .Where(static directive => directive.IsActive && directive.DisableOrRestoreKeyword.IsKind(SyntaxKind.DisableKeyword)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.Suppression, pragma.GetLocation(), "#pragma warning disable", pragma.ErrorCodes switch {
                        [] => "every warning",
                        var codes => string.Join(", ", codes.Select(static code => $"`{code.WithoutTrivia().ToFullString()}`")),
                    }));
            }),
            new AnalyzerAction.Operation([OperationKind.Attribute], (operation, analysis) => {
                if (operation is IAttributeOperation {
                    Syntax: AttributeSyntax attribute, Operation: IObjectCreationOperation { Constructor.ContainingType: var type, Arguments: var arguments },
                }
                    && (arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value.ConstantValue is { HasValue: true, Value: string stated } ? stated : null) is var check
                    && (IsSame(type, conditional) || (IsSame(type, unconditional) && check?.StartsWith("IL", StringComparison.Ordinal) is not true)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.Suppression, attribute.GetLocation(), attribute.Name, check is null ? "its check" : $"`{check}`"));
            }),
        ];
    }
}
