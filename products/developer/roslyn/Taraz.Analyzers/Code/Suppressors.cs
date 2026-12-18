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
                => ((Derives(nested, owner) || nested.AllInterfaces.Any(face => Same(face, owner))) && (owner.IsClosed || generated.RegularUnion(owner)
                    || owner.GetMembers().Any(static member => member.IsAbstract && member.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal)
                    || (owner.IsAbstract && owner.InstanceConstructors.All(constructor => constructor.DeclaredAccessibility is Accessibility.Private
                        || (constructor is { IsImplicitlyDeclared: true, Parameters: [{ Type: INamedTypeSymbol copied }] } && Same(copied, owner))))))
                || (generated.AdHoc is { } adHoc && generated.Closed(owner)?.AttributeClass is { } mark && Derives(mark, adHoc) && Among(nested, generated.Cases(owner))),
            { IsStatic: true } member when rule.Equals(Descriptors.s_staticContract) => member switch {
                IMethodSymbol method => method.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
                IPropertySymbol property => property.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
                IEventSymbol notification => notification.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
                _ => false,
            },
            { IsStatic: true } member when rule.Equals(Descriptors.s_generatedStatic)
                => (generated.Emitted(member) && (generated.Closed(owner) ?? generated.ValueObject(owner)) is not null)
                || (member is IMethodSymbol method && generated.ValidationError is { } contract
                    && owner.AllInterfaces.Where(face => Same(face, contract) && SymbolEqualityComparer.Default.Equals(face.TypeArguments[0], owner))
                        .SelectMany(static face => face.GetMembers()).Any(required => required is { IsAbstract: true, IsStatic: true } && Implements(method, required))),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnionArmSuppressor() : RuleSuppressor(Descriptors.s_unionArm) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, Host host, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken)?.AncestorsAndSelf().OfType<SwitchExpressionArmSyntax>().FirstOrDefault() is { Parent: SwitchExpressionSyntax selection } arm
        && arm.Span == diagnostic.Location.SourceSpan
        && context.GetSemanticModel(arm.SyntaxTree).GetTypeInfo(selection.GoverningExpression, context.CancellationToken).Type is { } governed
        && (governed.IsUnion || (governed is INamedTypeSymbol { IsTupleType: true, TupleElements: var elements } && elements.Any(static element => element.Type.IsUnion)));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignNullSuppressor() : RuleSuppressor(Descriptors.s_foreignNull) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, Host host, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken)?.AncestorsAndSelf().OfType<PostfixUnaryExpressionSyntax>().FirstOrDefault()
            is { RawKind: (int)SyntaxKind.SuppressNullableWarningExpression, Operand.RawKind: (int)SyntaxKind.NullLiteralExpression } forgiven
        && forgiven.Ancestors().OfType<AnonymousFunctionExpressionSyntax>().FirstOrDefault() is { } handler
        && context.GetSemanticModel(handler.SyntaxTree).GetTypeInfo(handler, context.CancellationToken).ConvertedType
            is INamedTypeSymbol {
                TypeKind: TypeKind.Delegate,
                DelegateInvokeMethod.ReturnType: { IsReferenceType: true, NullableAnnotation: NullableAnnotation.NotAnnotated }
            } declared
        && !SymbolEqualityComparer.Default.Equals(declared.ContainingAssembly, context.Compilation.Assembly);
}

public sealed class SuppressionRule() : RuleSource(Descriptors.s_suppression) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<ISymbol> attributes = host.Members(
            $"T:{typeof(SuppressMessageAttribute).FullName}", "T:System.Diagnostics.CodeAnalysis.UnconditionalSuppressMessageAttribute");
        return [
            new Rule.Tree(static analysis => {
                foreach (PragmaWarningDirectiveTriviaSyntax pragma in analysis.Tree.GetRoot(analysis.CancellationToken)
                    .DescendantTrivia(static node => node.ContainsDirectives).Where(static trivia => trivia.IsKind(SyntaxKind.PragmaWarningDirectiveTrivia))
                    .Select(static trivia => trivia.GetStructure()).OfType<PragmaWarningDirectiveTriviaSyntax>()
                    .Where(static directive => directive.IsActive && directive.DisableOrRestoreKeyword.IsKind(SyntaxKind.DisableKeyword)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_suppression, pragma.GetLocation(), "#pragma warning disable", pragma.ErrorCodes switch {
                        [] => "every warning",
                        var codes => string.Join(", ", codes.Select(static code => $"`{code.WithoutTrivia().ToFullString()}`")),
                    }));
            }),
            new Rule.Operation([OperationKind.Attribute], (operation, analysis) => {
                if (operation is IAttributeOperation {
                    Syntax: AttributeSyntax attribute, Operation: IObjectCreationOperation { Constructor.ContainingType: var type, Arguments: var arguments },
                } && Among(type, attributes))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_suppression, attribute.GetLocation(), attribute.Name,
                        arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value.ConstantValue is { HasValue: true, Value: string check }
                            ? $"`{check}`"
                            : "its check"));
            }),
        ];
    }
}
