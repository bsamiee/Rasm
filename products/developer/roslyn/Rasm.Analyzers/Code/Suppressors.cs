using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NestedUnionCaseSuppressor() : RasmSuppressor(Descriptors.NestedUnionCase, Descriptors.GeneratedStatic) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, SuppressionAnalysisContext context) =>
        Site(diagnostic, context.CancellationToken) is { } site && context.GetSemanticModel(site.SyntaxTree) is var model && Generated.For(context.Compilation) is var generated
        && site.AncestorsAndSelf().Select(node => model.GetDeclaredSymbol(node, context.CancellationToken)).FirstOrDefault(static symbol => symbol is not null) switch {
            INamedTypeSymbol { ContainingType: { } owner } when rule == Descriptors.NestedUnionCase =>
                generated.RegularUnion(owner) || (generated.AdHoc is { } adHoc && generated.Closed(owner)?.AttributeClass is { } mark && Derives(mark, adHoc)),
            { IsStatic: true, ContainingType: { } owner } when rule == Descriptors.GeneratedStatic => (generated.Closed(owner) ?? generated.ValueObject(owner)) is not null,
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EnumSwitchSuppressor() : RasmSuppressor(Descriptors.CoveredEnumSwitch, Descriptors.NamedEnumSwitch) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, SuppressionAnalysisContext context) =>
        Site(diagnostic, context.CancellationToken)?.AncestorsAndSelf().OfType<SwitchExpressionSyntax>().FirstOrDefault() is { } node
        && context.GetSemanticModel(node.SyntaxTree).GetOperation(node, context.CancellationToken) is ISwitchExpressionOperation switched
        && (rule == Descriptors.NamedEnumSwitch
            ? switched.Value.Type is { TypeKind: TypeKind.Enum }
            : CatchAllArmAnalyzer.Enumerated(switched, context.Compilation) is { Unnamed.IsEmpty: true });
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrailingCommaSuppressor() : RasmSuppressor(Descriptors.MeasuredTrailingComma) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, SuppressionAnalysisContext context) => true;
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SuppressionAnalyzer() : RasmAnalyzer(Descriptors.Suppression) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        ImmutableArray<INamedTypeSymbol> attributes = [
            .. new[] { "System.Diagnostics.CodeAnalysis.SuppressMessageAttribute", "System.Diagnostics.CodeAnalysis.UnconditionalSuppressMessageAttribute" }
                .Select(compilation.GetTypeByMetadataName).OfType<INamedTypeSymbol>(),
        ];
        return [
            new Rule.Trees(static (tree, analysis) =>
                tree.GetRoot(analysis.CancellationToken).DescendantNodes(descendIntoTrivia: true).OfType<PragmaWarningDirectiveTriviaSyntax>()
                    .Where(static pragma => pragma.DisableOrRestoreKeyword.IsKind(SyntaxKind.DisableKeyword))
                    .Select(static pragma => Diagnostic.Create(Descriptors.Suppression, pragma.GetLocation(), "#pragma warning disable",
                        pragma.ErrorCodes.Count == 0 ? "every warning" : string.Join(", ", pragma.ErrorCodes.Select(static code => $"`{code}`"))))),
            new Rule.Nodes([SyntaxKind.Attribute], (node, analysis) =>
                node is AttributeSyntax attribute && analysis.SemanticModel.GetSymbolInfo(attribute, analysis.CancellationToken).Symbol?.ContainingType is { } type && Among(type, attributes)
                    ? [Diagnostic.Create(Descriptors.Suppression, attribute.GetLocation(), attribute.Name,
                        attribute.ArgumentList?.Arguments.Skip(1).Select(argument => analysis.SemanticModel.GetConstantValue(argument.Expression, analysis.CancellationToken))
                            .FirstOrDefault(static value => value.HasValue) is { HasValue: true, Value: string check } ? $"`{check}`" : "its check")]
                    : []),
        ];
    }
}
