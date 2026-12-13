using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NestedUnionCaseSuppressor : DiagnosticSuppressor {
    private static readonly SuppressionDescriptor s_nested = new("RASMS1034", "CA1034", "Thinktecture union cases nest inside the union they close over, and callers name each case through its union.");

    private static readonly SuppressionDescriptor s_factory = new("RASMS1000", "CA1000", "Thinktecture generates static factories and members on its generic types, which callers reach through the type's arguments.");

    public override ImmutableArray<SuppressionDescriptor> SupportedSuppressions { get; } = [s_nested, s_factory];

    public override void ReportSuppressions(SuppressionAnalysisContext context) {
        Generated generated = Generated.For(context.Compilation);
        bool Marked(ITypeSymbol? type) => type is not null && (generated.Closed(type) ?? generated.ValueObject(type)) is not null;
        ISymbol? Declared(Diagnostic diagnostic) =>
            diagnostic.Location.SourceTree is { } tree && context.GetSemanticModel(tree) is var model
                ? tree.GetRoot(context.CancellationToken).FindNode(diagnostic.Location.SourceSpan, getInnermostNodeForTie: true).AncestorsAndSelf()
                    .Select(node => model.GetDeclaredSymbol(node, context.CancellationToken)).FirstOrDefault(static symbol => symbol is not null)
                : null;
        context.ReportedDiagnostics.SelectMany(diagnostic => (diagnostic.Id, Declared(diagnostic)) switch {
            ("CA1034", INamedTypeSymbol { ContainingType: { } owner }) when generated.RegularUnion(owner) || (generated.AdHoc is { } adHoc && generated.Closed(owner)?.AttributeClass is { } mark && Derives(mark, adHoc)) =>
                [Suppression.Create(s_nested, diagnostic)],
            ("CA1000", { IsStatic: true, ContainingType: var owner }) when Marked(owner) => [Suppression.Create(s_factory, diagnostic)],
            _ => Enumerable.Empty<Suppression>(),
        }).ToList().ForEach(context.ReportSuppression);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SuppressionAnalyzer() : RasmAnalyzer(Descriptors.Suppression) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<INamedTypeSymbol> attributes = [
            .. new[] { "System.Diagnostics.CodeAnalysis.SuppressMessageAttribute", "System.Diagnostics.CodeAnalysis.UnconditionalSuppressMessageAttribute" }
                .Select(start.Compilation.GetTypeByMetadataName).OfType<INamedTypeSymbol>(),
        ];
        start.RegisterSyntaxTreeAction(tree =>
            tree.Tree.GetRoot(tree.CancellationToken).DescendantTrivia(descendIntoTrivia: true).Select(static trivia => trivia.GetStructure()).OfType<PragmaWarningDirectiveTriviaSyntax>()
                .Where(static pragma => pragma.DisableOrRestoreKeyword.IsKind(SyntaxKind.DisableKeyword))
                .Select(static pragma => Diagnostic.Create(Descriptors.Suppression, pragma.GetLocation(), "#pragma warning disable",
                    pragma.ErrorCodes.Count == 0 ? "every warning" : string.Join(", ", pragma.ErrorCodes.Select(static code => $"`{code}`"))))
                .ToList().ForEach(tree.ReportDiagnostic));
        start.RegisterSyntaxNodeAction(node =>
            (node.Node is AttributeSyntax attribute && node.SemanticModel.GetSymbolInfo(attribute, node.CancellationToken).Symbol?.ContainingType is { } type && Among(type, attributes)
                ? [Diagnostic.Create(Descriptors.Suppression, attribute.GetLocation(), attribute.Name,
                    attribute.ArgumentList?.Arguments.Skip(1).Select(argument => node.SemanticModel.GetConstantValue(argument.Expression, node.CancellationToken))
                        .FirstOrDefault(static value => value.HasValue) is { HasValue: true, Value: string check } ? $"`{check}`" : "its check")]
                : Enumerable.Empty<Diagnostic>()).ToList().ForEach(node.ReportDiagnostic), SyntaxKind.Attribute);
    }
}
