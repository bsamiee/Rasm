using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Taraz.Analyzers.Thinktecture;

namespace Taraz.Analyzers.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class RuleSuppressor(params SuppressionDescriptor[] suppressions) : DiagnosticSuppressor {
    public sealed override ImmutableArray<SuppressionDescriptor> SupportedSuppressions { get; } = [.. suppressions];

    public sealed override void ReportSuppressions(SuppressionAnalysisContext context) {
        CompilationStart host = new(context.Compilation, context.Options, []);
        foreach (Diagnostic diagnostic in context.ReportedDiagnostics)
            foreach (SuppressionDescriptor rule in SupportedSuppressions)
                if (string.Equals(rule.SuppressedDiagnosticId, diagnostic.Id, StringComparison.Ordinal) && Suppresses(rule, diagnostic, host, context))
                    context.ReportSuppression(Suppression.Create(rule, diagnostic));
    }

    private protected abstract bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context);

    private protected static SyntaxNode? Site(Diagnostic diagnostic, CancellationToken token)
        => diagnostic.Location.SourceTree?.GetRoot(token).FindNode(diagnostic.Location.SourceSpan, getInnermostNodeForTie: true);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NestedUnionCaseSuppressor() : RuleSuppressor(Descriptors.NestedUnionCase, Descriptors.GeneratedStatic, Descriptors.StaticContract) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken) is { } site && context.GetSemanticModel(site.SyntaxTree) is var model
        && site.AncestorsAndSelf().Select(node => model.GetDeclaredSymbol(node, context.CancellationToken)).FirstOrDefault(static symbol => symbol is not null)
            is { ContainingType: { } owner } declared
        && host.Table(static held => new ThinktectureSymbols(held)) is var generated
        && declared switch {
            INamedTypeSymbol nested when rule.Equals(Descriptors.NestedUnionCase)
                => ((Derives(nested, owner) || nested.AllInterfaces.Any(face => Same(face, owner))) && (owner.IsClosed || generated.RegularUnion(owner)
                    || owner.GetMembers().Any(static member => member.IsAbstract && member.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal)
                    || (owner.IsAbstract && owner.InstanceConstructors.All(constructor => constructor.DeclaredAccessibility is Accessibility.Private
                        || (constructor is { IsImplicitlyDeclared: true, Parameters: [{ Type: INamedTypeSymbol copied }] } && Same(copied, owner))))))
                || (generated.AdHoc is { } adHoc && generated.Closed(owner)?.AttributeClass is { } mark && Derives(mark, adHoc) && Among(nested, generated.Cases(owner))),
            { IsStatic: true } member when rule.Equals(Descriptors.StaticContract) => member switch {
                IMethodSymbol method => method.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
                IPropertySymbol property => property.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
                IEventSymbol notification => notification.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
                _ => false,
            },
            { IsStatic: true } member when rule.Equals(Descriptors.GeneratedStatic)
                => (generated.Emitted(member) && (generated.Closed(owner) ?? generated.ValueObject(owner)) is not null)
                || (member is IMethodSymbol method && generated.ValidationError is { } contract
                    && owner.AllInterfaces.Where(face => Same(face, contract) && SymbolEqualityComparer.Default.Equals(face.TypeArguments[0], owner))
                        .SelectMany(static face => face.GetMembers()).Any(required => required is { IsAbstract: true, IsStatic: true } && Implements(method, required))),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnionArmSuppressor() : RuleSuppressor(Descriptors.UnionArm) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken)?.AncestorsAndSelf().OfType<SwitchExpressionArmSyntax>().FirstOrDefault() is { Parent: SwitchExpressionSyntax selection } arm
        && arm.Span == diagnostic.Location.SourceSpan
        && context.GetSemanticModel(arm.SyntaxTree).GetTypeInfo(selection.GoverningExpression, context.CancellationToken).Type is { } governed
        && (governed.IsUnion || (governed is INamedTypeSymbol { IsTupleType: true, TupleElements: var elements } && elements.Any(static element => element.Type.IsUnion)));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignNullSuppressor() : RuleSuppressor(Descriptors.ForeignNull) {
    private protected override bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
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
