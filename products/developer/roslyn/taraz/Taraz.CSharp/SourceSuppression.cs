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
            new AnalyzerAction.SyntaxTree(static analysis
                => from pragma in analysis.Tree.GetRoot(analysis.CancellationToken).DescendantTrivia(static node => node.ContainsDirectives)
                       .Select(static trivia => trivia.GetStructure()).OfType<PragmaWarningDirectiveTriviaSyntax>()
                   where pragma.IsActive && pragma.DisableOrRestoreKeyword.IsKind(SyntaxKind.DisableKeyword)
                   let codes = pragma.ErrorCodes.Select(static code => $"`{code.WithoutTrivia().ToFullString()}`")
                   select Diagnostic.Create(
                       Descriptors.Suppression, pragma.GetLocation(), "#pragma warning disable", pragma.ErrorCodes.Count is 0 ? "every warning" : string.Join(", ", codes))),
            new AnalyzerAction.Operation([OperationKind.Attribute], (operation, _)
                => operation is IAttributeOperation {
                    Syntax: AttributeSyntax attribute, Operation: IObjectCreationOperation { Constructor.ContainingType: var type, Arguments: var arguments },
                }
                    && arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value.ConstantValue.Value is var check
                    && (IsSame(type, conditional)
                        || (IsSame(type, unconditional) && !(check is string id && id.StartsWith("IL", StringComparison.Ordinal))))
                        ? [Diagnostic.Create(Descriptors.Suppression, attribute.GetLocation(), attribute.Name, check is null ? "its check" : $"`{check}`")]
                        : []),
        ];
    }
}
