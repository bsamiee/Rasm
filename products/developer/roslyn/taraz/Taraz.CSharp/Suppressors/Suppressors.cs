using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;
using Taraz.CSharp.ControlFlow;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp.Suppressors;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class NullResults(CompilationStart host) {
    private readonly TestSymbols _tests = host.Table(static start => new TestSymbols(start));

    private readonly ImmutableHashSet<ISymbol> _members = [
        with(DeclarationComparer.s_shared),
        .. UntestedResultRule.NullableMembers(host),
        .. host.Members([.. host.Rows(nameof(NullResults)).Select(static row => row[0])]),
    ];

    internal bool HasMembers => !_members.IsEmpty;

    internal bool MayBeNull(IOperation value, DataFlow flow)
        => flow.ReachingDefinitions(value).Where(source => TargetSymbol(source) is { } member && _members.Contains(member))
            .Select(source => new AssumedValue(flow, _tests, assumed: null, read => flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == source.Syntax))
            .Any(missing => !flow.Guarded(value, missing.Refutes, missing.Stops));
}

public abstract class RuleSuppressor(SuppressionDescriptor rule) : DiagnosticSuppressor {
    public sealed override ImmutableArray<SuppressionDescriptor> SupportedSuppressions { get; } = [rule];

    public sealed override void ReportSuppressions(SuppressionAnalysisContext context) {
        CompilationStart host = CompilationStart.For(context.Compilation, context.Options);
        foreach (Diagnostic diagnostic in context.ReportedDiagnostics.Where(diagnostic => IsSuppressed(diagnostic, host, context.CancellationToken)))
            context.ReportSuppression(Suppression.Create(rule, diagnostic));
    }

    private protected abstract bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, CancellationToken token);

    private protected static SyntaxNode? FindNode(Diagnostic diagnostic, CancellationToken token)
        => diagnostic.Location.SourceTree?.GetRoot(token).FindNode(diagnostic.Location.SourceSpan, getInnermostNodeForTie: true);

    private protected static ISymbol? DeclaredSymbol(Diagnostic diagnostic, CompilationStart host, CancellationToken token)
        => FindNode(diagnostic, token) is { } name && host.Model(name.SyntaxTree) is var model
            ? name.AncestorsAndSelf().Select(node => model.GetDeclaredSymbol(node, token)).FirstOrDefault(static symbol => symbol is not null)
            : null;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NestedUnionCaseSuppressor() : RuleSuppressor(Descriptors.NestedUnionCase) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, CancellationToken token)
        => DeclaredSymbol(diagnostic, host, token) is INamedTypeSymbol { ContainingType: { } owner } nested
        && host.Table(static start => new ThinktectureSymbols(start)) is var generated
        && ((owner.IsUnion && owner.UnionCaseTypes.Any(@case => IsSame(@case, nested)))
        || ((InheritsFrom(nested, owner) || nested.AllInterfaces.Any(contract => IsSame(contract, owner))) && (owner.IsClosed || generated.IsRegularUnion(owner)
            || owner.GetMembers().Any(static member => member.IsAbstract && member.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal)
            || (owner is { TypeKind: TypeKind.Class, IsAbstract: true, InstanceConstructors.IsEmpty: false }
                && owner.InstanceConstructors.All(constructor => constructor.DeclaredAccessibility is Accessibility.Private
                    || (constructor is { IsImplicitlyDeclared: true, Parameters: [{ Type: INamedTypeSymbol copied }] } && IsSame(copied, owner))))))
        || (generated.AdHoc is { } adHoc && generated.Closed(owner)?.AttributeClass is { } attribute && InheritsFrom(attribute, adHoc) && IsOneOf(nested, generated.Cases(owner))));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaticContractSuppressor() : RuleSuppressor(Descriptors.StaticContract) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, CancellationToken token)
        => DeclaredSymbol(diagnostic, host, token) is { IsStatic: true } member && ImplementedInterfaceMembers(member).Any(static contract => contract.IsAbstract);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class InContractSuppressor() : RuleSuppressor(Descriptors.InContract) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, CancellationToken token)
        => DeclaredSymbol(diagnostic, host, token) is IParameterSymbol { RefKind: RefKind.In, Ordinal: var index, ContainingSymbol: IMethodSymbol method }
        && OverriddenOrImplementedMembers(method).OfType<IMethodSymbol>().Any(contract => !IsInSource(contract) && contract.Parameters[index].RefKind is RefKind.In);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class GeneratedStaticSuppressor() : RuleSuppressor(Descriptors.GeneratedStatic) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, CancellationToken token)
        => DeclaredSymbol(diagnostic, host, token) is { IsStatic: true, ContainingType: { } owner } member
        && host.Table(static start => new ThinktectureSymbols(start)) is var generated
        && ((generated.IsGenerated(member) && (generated.Closed(owner) ?? generated.ValueObject(owner)) is not null)
            || (member is IMethodSymbol method && generated.ValidationError is { } error
                && owner.AllInterfaces.Where(contract => IsSame(contract, error) && SymbolEqualityComparer.Default.Equals(contract.TypeArguments[0], owner))
                    .SelectMany(static contract => contract.GetMembers()).Any(factory => factory is { IsAbstract: true, IsStatic: true } && IsOrImplements(method, factory))));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnionArmSuppressor() : RuleSuppressor(Descriptors.UnionArm) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, CancellationToken token)
        => FindNode(diagnostic, token) is { } node && node.Span == diagnostic.Location.SourceSpan && node switch {
            SwitchExpressionArmSyntax arm when host.Operation(arm, token) is ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choice, Pattern: var pattern }
                => choice.Value.Type?.IsUnion is true || pattern.DescendantsAndSelf().OfType<IPatternOperation>()
                    .Any(static item => item.InputType.IsUnion && item is not (IDiscardPatternOperation or IDeclarationPatternOperation { MatchesNull: true })),
            IsPatternExpressionSyntax test when host.Model(test.SyntaxTree).GetTypeInfo(test.Expression, token).Type is { IsUnion: true } source
                && host.Operation(test, token) is IIsPatternOperation { Pattern: IDeclarationPatternOperation or ITypePatternOperation } operation
                && TypePatterns.MatchedType(operation.Pattern) is { } matched
                => source.UnionCaseTypes.Length > 1 && source.UnionCaseTypes.Contains(matched, SymbolEqualityComparer.Default),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NullResultSuppressor() : RuleSuppressor(Descriptors.NullResult) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, CancellationToken token)
        => host.Table(static start => new NullResults(start)) is { HasMembers: true } results
        && FindNode(diagnostic, token) is { } node
        && node.AncestorsAndSelf().OfType<ExpressionSyntax>().Select(syntax => host.Operation(syntax, token)).OfType<IOperation>()
            .Select(test => TestedValue(test, diagnostic.Location.SourceSpan, host.Compilation)).FirstOrDefault(static value => value is not null) is { } tested
        && ControlFlowGraph.Create(Root(tested).Syntax, host.Model(node.SyntaxTree), token) is { } graph
        && results.MayBeNull(tested, host.Flow(tested, graph, token));

    private static IOperation? TestedValue(IOperation test, TextSpan reported, Compilation compilation)
        => test switch {
            IConditionalAccessOperation { Operation: var value } when At(value, reported) => value,
            ICoalesceOperation { Value: var value } when At(value, reported) => value,
            _ when test.Syntax.Span != reported => null,
            IIsNullOperation { Operand: var value } => value,
            IIsPatternOperation { Value: var value, Pattern: var pattern } when NullPattern(pattern, value.Type, compilation) => value,
            IIsTypeOperation { ValueOperand: var value, TypeOperand: var type } when NonNullMatches(value.Type, type, compilation) => value,
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null,
                LeftOperand: var left, RightOperand: var right,
            } when !IsDynamic(left) && !IsDynamic(right)
                => (IsNullConstant(left), IsNullConstant(right)) switch {
                    (true, false) => right,
                    (false, true) => left,
                    _ => null,
                },
            _ => null,
        };

    private static bool At(IOperation value, TextSpan reported) => value.Syntax.Span == reported || SkipConversions(value).Syntax.Span == reported;

    private static bool IsDynamic(IOperation value) => SkipConversions(value).Type?.TypeKind is TypeKind.Dynamic;

    private static bool NullPattern(IPatternOperation pattern, ITypeSymbol? type, Compilation compilation)
        => pattern switch {
            IConstantPatternOperation { Value: var value } => IsNullConstant(value),
            INegatedPatternOperation negated => NullPattern(negated.Pattern, type, compilation),
            IRecursivePatternOperation {
                Syntax: RecursivePatternSyntax { Type: null, PositionalPatternClause: null }, PropertySubpatterns.IsEmpty: true,
            } => true,
            ITypePatternOperation typed => NonNullMatches(type, typed.MatchedType, compilation),
            IDeclarationPatternOperation { MatchesNull: false } declaration => NonNullMatches(type, declaration.MatchedType, compilation),
            _ => false,
        };

    private static bool NonNullMatches(ITypeSymbol? source, ITypeSymbol? target, Compilation compilation)
        => source is { IsReferenceType: true, TypeKind: not (TypeKind.Dynamic or TypeKind.Error) }
        && target is { TypeKind: not (TypeKind.Dynamic or TypeKind.Error) }
        && compilation.ClassifyConversion(source, target) is { IsIdentity: true } or { IsReference: true, IsImplicit: true };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignNullSuppressor() : RuleSuppressor(Descriptors.ForeignNull) {
    private protected override bool IsSuppressed(Diagnostic diagnostic, CompilationStart host, CancellationToken token)
        => FindNode(diagnostic, token)?.AncestorsAndSelf().OfType<PostfixUnaryExpressionSyntax>().FirstOrDefault()
            is { RawKind: (int)SyntaxKind.SuppressNullableWarningExpression } suppression
        && host.Model(suppression.SyntaxTree) is var model
        && (model.GetEnclosingSymbol(suppression.SpanStart, token) switch {
            IMethodSymbol { IsAsync: false } enclosing => enclosing,
            IPropertySymbol { GetMethod: { IsAsync: false } getter } => getter,
            _ => null,
        }) is { } method
        && Iterate<SyntaxNode>(suppression, static value => value.Parent switch {
            ParenthesizedExpressionSyntax outer => outer,
            ConditionalExpressionSyntax choice when choice.Condition != value => choice,
            SwitchExpressionArmSyntax { Parent: { } selection } arm when arm.Expression == value => selection,
            BinaryExpressionSyntax { RawKind: (int)SyntaxKind.CoalesceExpression } fallback when fallback.Right == value => fallback,
            _ => null,
        }).Last() is var result
        && result.Parent switch {
            ReturnStatementSyntax or ArrowExpressionClauseSyntax or LambdaExpressionSyntax => method.MethodKind is MethodKind.AnonymousFunction
                ? result.Ancestors().OfType<AnonymousFunctionExpressionSyntax>().FirstOrDefault() is { } function && ReturnsToForeignCaller(model, function, host.Compilation.Assembly, token)
                : OverriddenOrImplementedMembers(method).OfType<IMethodSymbol>()
                    .Any(signature => IsForeignNonNull(signature.OriginalDefinition, signature.OriginalDefinition.ReturnType, host.Compilation.Assembly)),
            AssignmentExpressionSyntax { RawKind: (int)SyntaxKind.SimpleAssignmentExpression, Left: var target, Right: var assigned }
                when assigned == result
                    && model.GetSymbolInfo(target, token).Symbol is IParameterSymbol { RefKind: RefKind.Out, Ordinal: var ordinal, ContainingSymbol: IMethodSymbol owner }
                => OverriddenOrImplementedMembers(owner).OfType<IMethodSymbol>()
                    .Any(signature => IsForeignNonNull(signature.OriginalDefinition, signature.OriginalDefinition.Parameters[ordinal].Type, host.Compilation.Assembly)),
            _ => false,
        };

    private static bool ReturnsToForeignCaller(SemanticModel model, AnonymousFunctionExpressionSyntax syntax, IAssemblySymbol assembly, CancellationToken token)
        => (model.GetTypeInfo(syntax, token).ConvertedType
                    is INamedTypeSymbol { OriginalDefinition: { DelegateInvokeMethod.ReturnType: not ITypeParameterSymbol and var result } signature }
                && IsForeignNonNull(signature, result, assembly))
            || (model.GetOperation(syntax, token) is IAnonymousFunctionOperation { Symbol: var symbol } function
                && FirstAncestor<IArgumentOperation>(function, argument => IsSame(Lambda(argument.Value)?.Symbol, symbol))
                    is { Parameter.OriginalDefinition: { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: not ITypeParameterSymbol and var returned } } parameter }
                && IsForeignNonNull(parameter, returned, assembly));

    private static bool IsForeignNonNull(ISymbol contract, ITypeSymbol result, IAssemblySymbol assembly)
        => result is { IsValueType: false, NullableAnnotation: NullableAnnotation.NotAnnotated } and not ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Type }
        && !SymbolEqualityComparer.Default.Equals(contract.ContainingAssembly, assembly);
}
