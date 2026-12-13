using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NestedUnionCaseSuppressor() : RuleSuppressor(Descriptors.s_nestedUnionCase, Descriptors.s_generatedStatic) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken) is { } site && context.GetSemanticModel(site.SyntaxTree) is var model && Generated.For(context.Compilation) is var generated
        && site.AncestorsAndSelf().Select(node => model.GetDeclaredSymbol(node, context.CancellationToken)).FirstOrDefault(static symbol => symbol is not null) switch {
            INamedTypeSymbol { ContainingType: { } owner } nested when rule.Equals(Descriptors.s_nestedUnionCase) =>
                (Derives(nested, owner) && (owner.IsClosed || generated.RegularUnion(owner)
                    || owner.GetMembers().Any(static member => member.IsAbstract && member.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal)))
                || (generated.AdHoc is { } adHoc && generated.Closed(owner)?.AttributeClass is { } mark && Derives(mark, adHoc) && Among(nested, generated.Cases(owner))),
            { IsStatic: true, ContainingType: { } owner } member when rule.Equals(Descriptors.s_generatedStatic) =>
                (generated.Closed(owner) ?? generated.ValueObject(owner)) is not null
                || (member is IMethodSymbol method
                    && WellKnownTypeProvider.GetOrCreate(context.Compilation).GetOrCreateTypeByMetadataName("Thinktecture.IValidationError`1") is { } contract
                    && owner.AllInterfaces.Where(face => Same(face, contract) && SymbolEqualityComparer.Default.Equals(face.TypeArguments[0], owner))
                        .SelectMany(static face => face.GetMembers()).Any(required => required is { IsAbstract: true, IsStatic: true } && Implements(method, required))),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EnumSwitchSuppressor() : RuleSuppressor(Descriptors.s_coveredEnumSwitch, Descriptors.s_namedEnumSwitch) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken)?.FirstAncestorOrSelf<SwitchExpressionSyntax>() is { } node
        && context.GetSemanticModel(node.SyntaxTree).GetOperation(node, context.CancellationToken) is ISwitchExpressionOperation switched
        && (rule.Equals(Descriptors.s_namedEnumSwitch)
            ? switched.Value.Type is { TypeKind: TypeKind.Enum }
            : CatchAllArmAnalyzer.Enumerated(switched, context.Compilation) is { Unnamed.IsEmpty: true });
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrailingCommaSuppressor() : RuleSuppressor(Descriptors.s_measuredTrailingComma) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, SuppressionAnalysisContext context) => true;
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SuppressionAnalyzer() : RuleAnalyzer(Descriptors.s_suppression) {
    private static readonly ImmutableArray<string> s_attributes = [typeof(SuppressMessageAttribute).FullName, "System.Diagnostics.CodeAnalysis.UnconditionalSuppressMessageAttribute"];

    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        ImmutableArray<INamedTypeSymbol> attributes = [.. s_attributes.Select(WellKnownTypeProvider.GetOrCreate(compilation).GetOrCreateTypeByMetadataName).OfType<INamedTypeSymbol>()];
        return [
            new TreeRule(static (tree, analysis) =>
                tree.GetRoot(analysis.CancellationToken).DescendantTrivia(static node => node.ContainsDirectives)
                    .Where(static trivia => trivia.IsKind(SyntaxKind.PragmaWarningDirectiveTrivia))
                    .Select(static trivia => trivia.GetStructure()).OfType<PragmaWarningDirectiveTriviaSyntax>()
                    .Where(static pragma => pragma.IsActive && pragma.DisableOrRestoreKeyword.IsKind(SyntaxKind.DisableKeyword))
                    .Select(static pragma => Diagnostic.Create(Descriptors.s_suppression, pragma.GetLocation(), "#pragma warning disable", pragma.ErrorCodes switch {
                        [] => "every warning",
                        var codes => string.Join(", ", codes.Select(static code => $"`{code.WithoutTrivia().ToFullString()}`")),
                    }))),
            new SyntaxRule([SyntaxKind.Attribute], (node, analysis) =>
                node is AttributeSyntax attribute && Among(analysis.SemanticModel.GetSymbolInfo(attribute, analysis.CancellationToken).Symbol?.ContainingType, attributes)
                    ? [Diagnostic.Create(Descriptors.s_suppression, attribute.GetLocation(), attribute.Name,
                        analysis.SemanticModel.GetOperation(attribute, analysis.CancellationToken) is IAttributeOperation { Operation: IObjectCreationOperation { Arguments: var arguments } }
                        && arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { Value.ConstantValue: { HasValue: true, Value: string check } }
                            ? $"`{check}`"
                            : "its check")]
                    : []),
        ];
    }
}
