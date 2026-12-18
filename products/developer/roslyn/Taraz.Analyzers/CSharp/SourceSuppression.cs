using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SuppressionRule() : CompilationStartAnalyzer(Descriptors.Suppression) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> attributes = host.Members(
            $"T:{typeof(SuppressMessageAttribute).FullName}", "T:System.Diagnostics.CodeAnalysis.UnconditionalSuppressMessageAttribute");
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
                } && Among(type, attributes))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.Suppression, attribute.GetLocation(), attribute.Name,
                        arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value.ConstantValue is { HasValue: true, Value: string check }
                            ? $"`{check}`"
                            : "its check"));
            }),
        ];
    }
}
