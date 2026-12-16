using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NestedUnionCaseSuppressor() : RuleSuppressor(Descriptors.s_nestedUnionCase, Descriptors.s_generatedStatic, Descriptors.s_staticContract) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, Host host, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken) is { } site && context.GetSemanticModel(site.SyntaxTree) is var model
        && site.AncestorsAndSelf().Select(node => model.GetDeclaredSymbol(node, context.CancellationToken)).FirstOrDefault(static symbol => symbol is not null)
            is { ContainingType: { } owner } declared
        && host.Table(static held => new Generated(held)) is var generated
        && declared switch {
            INamedTypeSymbol nested when rule.Equals(Descriptors.s_nestedUnionCase)
                => (Derives(nested, owner) && (owner.IsClosed || generated.RegularUnion(owner)
                    || owner.GetMembers().Any(static member => member.IsAbstract && member.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal)))
                || (generated.AdHoc is { } adHoc && generated.Closed(owner)?.AttributeClass is { } mark && Derives(mark, adHoc) && Among(nested, generated.Cases(owner))),
            IMethodSymbol { IsStatic: true, ExplicitInterfaceImplementations: [{ IsAbstract: true }, ..] } or IPropertySymbol { IsStatic: true, ExplicitInterfaceImplementations: [{ IsAbstract: true }, ..] }
                when rule.Equals(Descriptors.s_staticContract) => true,
            { IsStatic: true } member when rule.Equals(Descriptors.s_generatedStatic)
                => (generated.Closed(owner) ?? generated.ValueObject(owner)) is not null
                || (member is IMethodSymbol method && generated.ValidationError is { } contract
                    && owner.AllInterfaces.Where(face => Same(face, contract) && SymbolEqualityComparer.Default.Equals(face.TypeArguments[0], owner))
                        .SelectMany(static face => face.GetMembers()).Any(required => required is { IsAbstract: true, IsStatic: true } && Implements(method, required))),
            _ => false,
        };
}

public sealed class SuppressionRule() : RuleSource(Descriptors.s_suppression) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<INamedTypeSymbol> attributes = [
            .. host.Members($"T:{typeof(SuppressMessageAttribute).FullName}", "T:System.Diagnostics.CodeAnalysis.UnconditionalSuppressMessageAttribute").OfType<INamedTypeSymbol>(),
        ];
        return [
            new Rule.Tree(static analysis => {
                foreach (Diagnostic finding in Disabled(analysis.Tree, analysis.CancellationToken)) analysis.ReportDiagnostic(finding);
            }),
            new Rule.Syntax([SyntaxKind.Attribute], (node, analysis) => {
                if (Attributed((AttributeSyntax)node, attributes, analysis) is { } finding) analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private static IEnumerable<Diagnostic> Disabled(SyntaxTree tree, CancellationToken token)
        => tree.GetRoot(token).DescendantTrivia(static node => node.ContainsDirectives)
            .Where(static trivia => trivia.IsKind(SyntaxKind.PragmaWarningDirectiveTrivia))
            .Select(static trivia => trivia.GetStructure()).OfType<PragmaWarningDirectiveTriviaSyntax>()
            .Where(static pragma => pragma.IsActive && pragma.DisableOrRestoreKeyword.IsKind(SyntaxKind.DisableKeyword))
            .Select(static pragma => Diagnostic.Create(Descriptors.s_suppression, pragma.GetLocation(), "#pragma warning disable", pragma.ErrorCodes switch {
                [] => "every warning",
                var codes => string.Join(", ", codes.Select(static code => $"`{code.WithoutTrivia().ToFullString()}`")),
            }));

    private static Diagnostic? Attributed(AttributeSyntax attribute, ImmutableArray<INamedTypeSymbol> attributes, SyntaxNodeAnalysisContext analysis)
        => Spelled(attribute, attributes) && Among(analysis.SemanticModel.GetSymbolInfo(attribute, analysis.CancellationToken).Symbol?.ContainingType, attributes)
            ? Diagnostic.Create(Descriptors.s_suppression, attribute.GetLocation(), attribute.Name,
                analysis.SemanticModel.GetOperation(attribute, analysis.CancellationToken) is IAttributeOperation { Operation: IObjectCreationOperation { Arguments: var arguments } }
                && arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { Value.ConstantValue: { HasValue: true, Value: string check } }
                    ? $"`{check}`"
                    : "its check")
            : null;

    private static bool Spelled(AttributeSyntax attribute, ImmutableArray<INamedTypeSymbol> attributes)
        => attribute.Name.GetLastToken().ValueText is var name
        && attributes.Any(type => string.Equals(type.Name, name, StringComparison.Ordinal) || string.Equals(type.Name, name + nameof(Attribute), StringComparison.Ordinal));
}
