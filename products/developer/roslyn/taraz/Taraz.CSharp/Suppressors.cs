using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class SuppressionHost {
    private static readonly ConditionalWeakTable<Compilation, CompilationStart> s_hosts = new();

    internal static CompilationStart Of(SuppressionAnalysisContext context) => s_hosts.GetValue(context.Compilation, compilation => new(compilation, context.Options, []));
}

internal sealed class NullResults(CompilationStart host) {
    private readonly TestSymbols _tests = host.Table(static start => new TestSymbols(start));

    private readonly ImmutableHashSet<ISymbol> _members = [
        with(SymbolEqualityComparer.Default),
        .. new UntestedResultRule().Families(host).Where(static family => family.Values.Contains(null)).SelectMany(static family => family.Members),
        .. host.Members([.. host.Rows(nameof(NullResults)).Select(static row => row[0])]),
    ];

    internal bool MayBeNull(IOperation value, DataFlow flow)
        => flow.ReachingDefinitions(value).Where(source => TargetSymbol(source) is { } member && _members.Contains(OriginalDeclaration(member)))
            .Select(source => new AssumedValue(flow, _tests, assumed: null, read => flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == source.Syntax))
            .Any(missing => !flow.Guarded(value, missing.Refutes, missing.Stops));
}

public abstract class RuleSuppressor(SuppressionDescriptor rule) : DiagnosticSuppressor {
    public sealed override ImmutableArray<SuppressionDescriptor> SupportedSuppressions => [rule];

    public sealed override void ReportSuppressions(SuppressionAnalysisContext context) {
        CompilationStart host = SuppressionHost.Of(context);
        foreach (Diagnostic diagnostic in context.ReportedDiagnostics.Where(diagnostic => IsSuppressed(diagnostic, host, context)))
            context.ReportSuppression(Suppression.Create(rule, diagnostic));
    }

    private protected abstract bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context);

    private protected static SyntaxNode? FindNode(Diagnostic diagnostic, CancellationToken token)
        => diagnostic.Location.SourceTree?.GetRoot(token).FindNode(diagnostic.Location.SourceSpan, getInnermostNodeForTie: true);

    private protected static ISymbol? DeclaredSymbol(Diagnostic diagnostic, SuppressionAnalysisContext context)
        => FindNode(diagnostic, context.CancellationToken) is { } name && context.GetSemanticModel(name.SyntaxTree) is var model
            ? name.AncestorsAndSelf().Select(node => model.GetDeclaredSymbol(node, context.CancellationToken)).FirstOrDefault(static symbol => symbol is not null)
            : null;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NestedUnionCaseSuppressor() : RuleSuppressor(Descriptors.NestedUnionCase) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => DeclaredSymbol(diagnostic, context) is INamedTypeSymbol { ContainingType: { } owner } nested
        && host.Table(static start => new ThinktectureSymbols(start)) is var generated
        && (((InheritsFrom(nested, owner) || nested.AllInterfaces.Any(contract => IsSame(contract, owner))) && (owner.IsClosed || generated.IsRegularUnion(owner)
            || owner.GetMembers().Any(static member => member.IsAbstract && member.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal)
            || (owner.IsAbstract && owner.InstanceConstructors.All(constructor => constructor.DeclaredAccessibility is Accessibility.Private
                || (constructor is { IsImplicitlyDeclared: true, Parameters: [{ Type: INamedTypeSymbol copied }] } && IsSame(copied, owner))))))
        || (generated.AdHoc is { } adHoc && generated.Closed(owner)?.AttributeClass is { } attribute && InheritsFrom(attribute, adHoc) && IsOneOf(nested, generated.Cases(owner))));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaticContractSuppressor() : RuleSuppressor(Descriptors.StaticContract) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => DeclaredSymbol(diagnostic, context) switch {
            IMethodSymbol { IsStatic: true } method => method.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
            IPropertySymbol { IsStatic: true } property => property.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
            IEventSymbol { IsStatic: true } notification => notification.ExplicitInterfaceImplementations.Any(static contract => contract.IsAbstract),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class GeneratedStaticSuppressor() : RuleSuppressor(Descriptors.GeneratedStatic) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => DeclaredSymbol(diagnostic, context) is { IsStatic: true, ContainingType: { } owner } member
        && host.Table(static start => new ThinktectureSymbols(start)) is var generated
        && ((generated.IsGenerated(member) && (generated.Closed(owner) ?? generated.ValueObject(owner)) is not null)
            || (member is IMethodSymbol method && generated.ValidationError is { } error
                && owner.AllInterfaces.Where(contract => IsSame(contract, error) && SymbolEqualityComparer.Default.Equals(contract.TypeArguments[0], owner))
                    .SelectMany(static contract => contract.GetMembers()).Any(factory => factory is { IsAbstract: true, IsStatic: true } && IsOrImplements(method, factory))));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnionArmSuppressor() : RuleSuppressor(Descriptors.UnionArm) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => FindNode(diagnostic, context.CancellationToken)?.AncestorsAndSelf().OfType<SwitchExpressionArmSyntax>().FirstOrDefault() is { Parent: SwitchExpressionSyntax selection } arm
        && arm.Span == diagnostic.Location.SourceSpan
        && context.GetSemanticModel(arm.SyntaxTree).GetTypeInfo(selection.GoverningExpression, context.CancellationToken).Type is { } subject
        && (subject.IsUnion || (subject is INamedTypeSymbol { IsTupleType: true, TupleElements: var elements } && TestsUnion(arm.Pattern, elements)));

    private static bool TestsUnion(PatternSyntax pattern, ImmutableArray<IFieldSymbol> elements)
        => pattern switch {
            ParenthesizedPatternSyntax { Pattern: var inner } => TestsUnion(inner, elements),
            UnaryPatternSyntax { Pattern: var inner } => TestsUnion(inner, elements),
            BinaryPatternSyntax { Left: var left, Right: var right } => TestsUnion(left, elements) || TestsUnion(right, elements),
            RecursivePatternSyntax { PositionalPatternClause.Subpatterns: var parts }
                => parts.Zip(elements, static (part, element) => element.Type.IsUnion && part.Pattern is not (DiscardPatternSyntax or VarPatternSyntax)).Any(static isTest => isTest),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NullResultSuppressor() : RuleSuppressor(Descriptors.NullResult) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => FindNode(diagnostic, context.CancellationToken) is { } node && host.Operation(node, context.CancellationToken) is { } test
        && ControlFlowGraph.Create(Root(test).Syntax, host.Model(node.SyntaxTree), context.CancellationToken) is { } graph
        && host.Table(static start => new NullResults(start)).MayBeNull(
            test switch {
                IIsPatternOperation { Value: var value } => value,
                IIsTypeOperation { ValueOperand: var value } => value,
                IBinaryOperation { LeftOperand: var left, RightOperand: var right } => IsNullConstant(left) ? right : left,
                _ => test,
            },
            host.Flow(test, graph, context.CancellationToken));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignNullSuppressor() : RuleSuppressor(Descriptors.ForeignNull) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, SuppressionAnalysisContext context)
        => FindNode(diagnostic, context.CancellationToken)?.AncestorsAndSelf().OfType<PostfixUnaryExpressionSyntax>().FirstOrDefault()
            is { RawKind: (int)SyntaxKind.SuppressNullableWarningExpression } suppression
        && context.GetSemanticModel(suppression.SyntaxTree) is var model
        && model.GetEnclosingSymbol(suppression.SpanStart, context.CancellationToken) is IMethodSymbol { IsAsync: false } method
        && Iterate<SyntaxNode>(suppression, static value => value.Parent switch {
            ParenthesizedExpressionSyntax outer => outer,
            ConditionalExpressionSyntax choice when choice.Condition != value => choice,
            SwitchExpressionArmSyntax { Parent: { } selection } arm when arm.Expression == value => selection,
            BinaryExpressionSyntax { RawKind: (int)SyntaxKind.CoalesceExpression } fallback when fallback.Right == value => fallback,
            _ => null,
        }).Last() is var result
        && result.Parent switch {
            ReturnStatementSyntax or ArrowExpressionClauseSyntax or LambdaExpressionSyntax => method.MethodKind is MethodKind.AnonymousFunction
                ? result.Ancestors().OfType<AnonymousFunctionExpressionSyntax>().FirstOrDefault() is { } function && ReturnsToForeignCaller(model, function, context)
                : OverriddenOrImplementedMembers(method).OfType<IMethodSymbol>()
                    .Any(signature => IsForeignNonNull(signature.OriginalDefinition, signature.OriginalDefinition.ReturnType, context)),
            AssignmentExpressionSyntax { RawKind: (int)SyntaxKind.SimpleAssignmentExpression, Left: var target }
                when model.GetSymbolInfo(target, context.CancellationToken).Symbol is IParameterSymbol { RefKind: RefKind.Out, Ordinal: var ordinal, ContainingSymbol: IMethodSymbol owner }
                => OverriddenOrImplementedMembers(owner).OfType<IMethodSymbol>()
                    .Any(signature => IsForeignNonNull(signature.OriginalDefinition, signature.OriginalDefinition.Parameters[ordinal].Type, context)),
            _ => false,
        };

    private static bool ReturnsToForeignCaller(SemanticModel model, AnonymousFunctionExpressionSyntax syntax, SuppressionAnalysisContext context)
        => (model.GetTypeInfo(syntax, context.CancellationToken).ConvertedType
                    is INamedTypeSymbol { OriginalDefinition: { DelegateInvokeMethod.ReturnType: not ITypeParameterSymbol and var result } signature }
                && IsForeignNonNull(signature, result, context))
            || (model.GetOperation(syntax, context.CancellationToken) is IAnonymousFunctionOperation { Symbol: var symbol } function
                && FirstAncestor<IArgumentOperation>(function, argument => IsSame(Lambda(argument.Value)?.Symbol, symbol))
                    is { Parameter.OriginalDefinition: { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: not ITypeParameterSymbol and var returned } } parameter }
                && IsForeignNonNull(parameter, returned, context));

    private static bool IsForeignNonNull(ISymbol contract, ITypeSymbol result, SuppressionAnalysisContext context)
        => result is { IsValueType: false, NullableAnnotation: NullableAnnotation.NotAnnotated } and not ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Type }
        && !SymbolEqualityComparer.Default.Equals(contract.ContainingAssembly, context.Compilation.Assembly);
}
