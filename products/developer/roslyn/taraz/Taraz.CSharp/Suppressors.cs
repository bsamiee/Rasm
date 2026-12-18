using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class SuppressionHost {
    private static readonly ConditionalWeakTable<Compilation, CompilationStart> s_hosts = new();

    internal static CompilationStart Of(SuppressionAnalysisContext context) => s_hosts.GetValue(context.Compilation, compilation => new(compilation, context.Options, []));
}

public abstract class RuleSuppressor(SuppressionDescriptor rule) : DiagnosticSuppressor {
    public sealed override ImmutableArray<SuppressionDescriptor> SupportedSuppressions => [rule];

    public sealed override void ReportSuppressions(SuppressionAnalysisContext context) {
        CompilationStart host = SuppressionHost.Of(context);
        foreach (Diagnostic diagnostic in context.ReportedDiagnostics.Where(held => Suppresses(held, host, context)))
            context.ReportSuppression(Suppression.Create(rule, diagnostic));
    }

    private protected abstract bool Suppresses(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context);

    private protected static SyntaxNode? Site(Diagnostic diagnostic, CancellationToken token)
        => diagnostic.Location.SourceTree?.GetRoot(token).FindNode(diagnostic.Location.SourceSpan, getInnermostNodeForTie: true);

    private protected static ISymbol? Declared(Diagnostic diagnostic, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken) is { } site && context.GetSemanticModel(site.SyntaxTree) is var model
            ? site.AncestorsAndSelf().Select(node => model.GetDeclaredSymbol(node, context.CancellationToken)).FirstOrDefault(static symbol => symbol is not null)
            : null;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NestedUnionCaseSuppressor() : RuleSuppressor(Descriptors.NestedUnionCase) {
    private protected override bool Suppresses(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => Declared(diagnostic, context) is INamedTypeSymbol { ContainingType: { } owner } nested
        && host.Table(static held => new ThinktectureSymbols(held)) is var generated
        && (((InheritsFrom(nested, owner) || nested.AllInterfaces.Any(face => IsSame(face, owner))) && (owner.IsClosed || generated.RegularUnion(owner)
            || owner.GetMembers().Any(static member => member.IsAbstract && member.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal)
            || (owner.IsAbstract && owner.InstanceConstructors.All(constructor => constructor.DeclaredAccessibility is Accessibility.Private
                || (constructor is { IsImplicitlyDeclared: true, Parameters: [{ Type: INamedTypeSymbol copied }] } && IsSame(copied, owner))))))
        || (generated.AdHoc is { } adHoc && generated.Closed(owner)?.AttributeClass is { } mark && InheritsFrom(mark, adHoc) && IsOneOf(nested, generated.Cases(owner))));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaticContractSuppressor() : RuleSuppressor(Descriptors.StaticContract) {
    private protected override bool Suppresses(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => Declared(diagnostic, context) switch {
            IMethodSymbol { IsStatic: true } method => method.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
            IPropertySymbol { IsStatic: true } property => property.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
            IEventSymbol { IsStatic: true } notification => notification.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class GeneratedStaticSuppressor() : RuleSuppressor(Descriptors.GeneratedStatic) {
    private protected override bool Suppresses(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => Declared(diagnostic, context) is { IsStatic: true, ContainingType: { } owner } member
        && host.Table(static held => new ThinktectureSymbols(held)) is var generated
        && ((generated.Emitted(member) && (generated.Closed(owner) ?? generated.ValueObject(owner)) is not null)
            || (member is IMethodSymbol method && generated.ValidationError is { } contract
                && owner.AllInterfaces.Where(face => IsSame(face, contract) && SymbolEqualityComparer.Default.Equals(face.TypeArguments[0], owner))
                    .SelectMany(static face => face.GetMembers()).Any(required => required is { IsAbstract: true, IsStatic: true } && IsOrImplements(method, required))));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnionArmSuppressor() : RuleSuppressor(Descriptors.UnionArm) {
    private protected override bool Suppresses(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken)?.AncestorsAndSelf().OfType<SwitchExpressionArmSyntax>().FirstOrDefault() is { Parent: SwitchExpressionSyntax selection } arm
        && arm.Span == diagnostic.Location.SourceSpan
        && context.GetSemanticModel(arm.SyntaxTree).GetTypeInfo(selection.GoverningExpression, context.CancellationToken).Type is { } governed
        && (governed.IsUnion || (governed is INamedTypeSymbol { IsTupleType: true, TupleElements: var elements } && Tested(arm.Pattern, elements)));

    private static bool Tested(PatternSyntax pattern, ImmutableArray<IFieldSymbol> elements)
        => pattern switch {
            ParenthesizedPatternSyntax { Pattern: var held } => Tested(held, elements),
            UnaryPatternSyntax { Pattern: var held } => Tested(held, elements),
            BinaryPatternSyntax { Left: var left, Right: var right } => Tested(left, elements) || Tested(right, elements),
            RecursivePatternSyntax { PositionalPatternClause.Subpatterns: var parts }
                => parts.Zip(elements, static (part, element) => element.Type.IsUnion && part.Pattern is not (DiscardPatternSyntax or VarPatternSyntax)).Any(static tested => tested),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignNullSuppressor() : RuleSuppressor(Descriptors.ForeignNull) {
    private protected override bool Suppresses(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => Site(diagnostic, context.CancellationToken)?.AncestorsAndSelf().OfType<PostfixUnaryExpressionSyntax>().FirstOrDefault()
            is { RawKind: (int)SyntaxKind.SuppressNullableWarningExpression } forgiven
        && context.GetSemanticModel(forgiven.SyntaxTree) is var model
        && model.GetEnclosingSymbol(forgiven.SpanStart, context.CancellationToken) is IMethodSymbol { IsAsync: false } within
        && Iterate<SyntaxNode>(forgiven, Outer).Last() is var value
        && value.Parent switch {
            ReturnStatementSyntax or ArrowExpressionClauseSyntax or LambdaExpressionSyntax => within.MethodKind is MethodKind.AnonymousFunction
                ? value.Ancestors().OfType<AnonymousFunctionExpressionSyntax>().FirstOrDefault() is { } handler && Handled(model, handler, context)
                : OverriddenOrImplementedMembers(within).OfType<IMethodSymbol>().Any(signature => Refused(signature.OriginalDefinition, signature.OriginalDefinition.ReturnType, context)),
            AssignmentExpressionSyntax { RawKind: (int)SyntaxKind.SimpleAssignmentExpression, Left: var target }
                when model.GetSymbolInfo(target, context.CancellationToken).Symbol is IParameterSymbol { RefKind: RefKind.Out, Ordinal: var ordinal, ContainingSymbol: IMethodSymbol owner }
                => OverriddenOrImplementedMembers(owner).OfType<IMethodSymbol>()
                    .Any(signature => Refused(signature.OriginalDefinition, signature.OriginalDefinition.Parameters[ordinal].Type, context)),
            _ => false,
        };

    private static SyntaxNode? Outer(SyntaxNode value)
        => value.Parent switch {
            ParenthesizedExpressionSyntax outer => outer,
            ConditionalExpressionSyntax choice when choice.Condition != value => choice,
            SwitchExpressionArmSyntax { Parent: { } selection } arm when arm.Expression == value => selection,
            BinaryExpressionSyntax { RawKind: (int)SyntaxKind.CoalesceExpression } fallback when fallback.Right == value => fallback,
            _ => null,
        };

    private static bool Handled(SemanticModel model, AnonymousFunctionExpressionSyntax handler, SuppressionAnalysisContext context)
        => (model.GetTypeInfo(handler, context.CancellationToken).ConvertedType
                    is INamedTypeSymbol { OriginalDefinition: { DelegateInvokeMethod.ReturnType: not ITypeParameterSymbol and var result } declared }
                && Refused(declared, result, context))
            || (model.GetOperation(handler, context.CancellationToken) is IAnonymousFunctionOperation { Symbol: var function } held
                && FirstAncestor<IArgumentOperation>(held, argument => IsSame(Lambda(argument.Value)?.Symbol, function))
                    is { Parameter.OriginalDefinition: { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: not ITypeParameterSymbol and var stated } } parameter }
                && Refused(parameter, stated, context));

    private static bool Refused(ISymbol contract, ITypeSymbol stated, SuppressionAnalysisContext context)
        => stated is { IsValueType: false, NullableAnnotation: NullableAnnotation.NotAnnotated } and not ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Type }
        && !SymbolEqualityComparer.Default.Equals(contract.ContainingAssembly, context.Compilation.Assembly);
}
