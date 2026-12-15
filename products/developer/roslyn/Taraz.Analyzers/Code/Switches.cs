using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class CatchAllArmRule() : RuleSource(Descriptors.s_coveredCatchAll, Descriptors.s_fallbackCatchAll) {
    internal override IEnumerable<Rule> Rules(Host host) {
        INamedTypeSymbol? flags = host.Type(typeof(FlagsAttribute));
        return [
            new Rule.Operation([OperationKind.SwitchExpression], (found, analysis) => {
                foreach (Diagnostic finding in Armed((ISwitchExpressionOperation)found, flags, host, analysis)) analysis.ReportDiagnostic(finding);
            }),
            new Rule.Operation([OperationKind.Conditional], (found, analysis) => {
                if (Fallback((IConditionalOperation)found, flags) is ({ } subject, { } fallback, var unnamed))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_fallbackCatchAll, fallback.Syntax.GetLocation(), subject.Name, Listed(subject, unnamed)));
            }),
        ];
    }

    // --- [ARMS]

    private static IEnumerable<Diagnostic> Armed(ISwitchExpressionOperation switched, INamedTypeSymbol? flags, Host host, OperationAnalysisContext analysis)
        => switched.SemanticModel is { } model && Enumerated(switched, flags) is ( { } subject, var unnamed)
            ? from arm in switched.Arms
              where CatchesAll(arm.Pattern, arm.Guard) || (arm is { Guard: null, Pattern: INegatedPatternOperation { Pattern: var excluded } } && Constants(excluded).Any())
              where unnamed.IsEmpty
                  ? !(Stripped(arm.Value) is IThrowOperation && Decoded(switched.Value, host, analysis))
                  : (Sourced(subject) || Single(unnamed)) && !Projects(arm.Value, switched.Value, (arm.Pattern as IDeclarationPatternOperation)?.DeclaredSymbol)
              select unnamed.IsEmpty
                  ? Descriptors.s_coveredCatchAll.With(arm.Syntax.GetLocation(), model, [Edits.Remove(arm.Syntax, analysis.CancellationToken)], analysis.CancellationToken, subject.Name)
                  : Diagnostic.Create(Descriptors.s_fallbackCatchAll, arm.Syntax.GetLocation(), subject.Name, Listed(subject, unnamed))
            : [];

    internal static bool CatchesAll(IOperation? test, IOperation? guard)
        => guard is null && test switch {
            null => true,
            IPatternOperation pattern => Open(pattern),
            _ => false,
        };

    private static bool Open(IPatternOperation pattern)
        => pattern switch {
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => Open(either.LeftPattern) || Open(either.RightPattern),
            IBinaryPatternOperation both => Open(both.LeftPattern) && Open(both.RightPattern),
            IRecursivePatternOperation recursive => Whole(recursive.MatchedType, recursive) && recursive.PropertySubpatterns.IsEmpty && recursive.DeconstructionSubpatterns.All(Open),
            IDiscardPatternOperation => true,
            IDeclarationPatternOperation declaration => Whole(declaration.MatchedType, declaration),
            ITypePatternOperation type => Whole(type.MatchedType, type),
            INegatedPatternOperation { Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } } } => true,
            _ => false,
        };

    private static bool Whole(ITypeSymbol? matched, IPatternOperation tested)
        => matched is null or { SpecialType: SpecialType.System_Object } || SymbolEqualityComparer.Default.Equals(matched, tested.InputType);

    private static bool Decoded(IOperation value, Host host, OperationAnalysisContext analysis)
        => host.Flow(value, analysis.GetControlFlowGraph()).Origins(value).Any(static origin => origin.Type is { TypeKind: not TypeKind.Enum });

    // --- [ENUMS]

    private static (INamedTypeSymbol Subject, ImmutableArray<IFieldSymbol> Unnamed)? Enumerated(ISwitchExpressionOperation switched, INamedTypeSymbol? flags)
        => Exhaustible(switched.Value.Type, flags) is { } subject
        && switched.Arms.Where(static arm => arm.Guard is null).SelectMany(static arm => Constants(arm.Pattern)).ToImmutableHashSet() is { IsEmpty: false } named
            ? (subject, Unnamed(subject, named))
            : null;

    private static INamedTypeSymbol? Exhaustible(ITypeSymbol? type, INamedTypeSymbol? flags)
        => type is INamedTypeSymbol { TypeKind: TypeKind.Enum } subject && Marked(subject, flags) is null ? subject : null;

    private static ImmutableArray<IFieldSymbol> Unnamed(INamedTypeSymbol subject, IReadOnlyCollection<object?> named)
        => [.. subject.GetMembers().OfType<IFieldSymbol>().Where(member => member.HasConstantValue && !named.Contains(member.ConstantValue))];

    private static bool Single(ImmutableArray<IFieldSymbol> unnamed) => unnamed.Select(static member => member.ConstantValue).Distinct().Count() is 1;

    private static string Listed(INamedTypeSymbol subject, ImmutableArray<IFieldSymbol> unnamed) => string.Join(", ", unnamed.Select(member => $"`{subject.Name}.{member.Name}`"));

    private static IEnumerable<object?> Constants(IPatternOperation test)
        => test switch {
            IConstantPatternOperation { Value.ConstantValue: { HasValue: true } constant } => [constant.Value],
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => [.. Constants(either.LeftPattern), .. Constants(either.RightPattern)],
            _ => [],
        };

    // --- [BRANCHES]

    private static (INamedTypeSymbol Subject, IOperation Fallback, ImmutableArray<IFieldSymbol> Unnamed)? Fallback(IConditionalOperation top, INamedTypeSymbol? flags)
        => Opened(top.Condition) is ( { } opened, _) && Exhaustible(opened.Type, flags) is { } subject
        && !(top.Parent is IConditionalOperation outer && outer.WhenFalse == top && Retests(outer.Condition, opened))
        && !(Sibling(top, offset: -1) is IConditionalOperation { WhenFalse: null } previous && Exits(previous.WhenTrue) && Retests(previous.Condition, opened))
        && Chain(top, link => Successor(link) is IConditionalOperation next && Retests(next.Condition, opened) ? next : null).ToImmutableArray() is var links
        && Successor(links[^1]) is { } fallback
        && Unnamed(subject, [.. links.SelectMany(static link => Opened(link.Condition) is (_, var named) ? named : [])]) is { IsEmpty: false } unnamed
        && (Single(unnamed) || (links.Length >= 2 && Sourced(subject)))
        && !Projects(fallback, opened)
            ? (subject, fallback, unnamed)
            : null;

    private static (IOperation Subject, ImmutableArray<object?> Named)? Opened(IOperation condition)
        => Stripped(condition) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals } binary => (Stripped(binary.LeftOperand), Stripped(binary.RightOperand)) switch {
                ( { ConstantValue.HasValue: false } subject, { ConstantValue: { HasValue: true } constant }) => (subject, [constant.Value]),
                ( { ConstantValue: { HasValue: true } constant }, { ConstantValue.HasValue: false } subject) => (subject, [constant.Value]),
                _ => null,
            },
            IIsPatternOperation { Value: var subject, Pattern: var pattern } when Disjunction(pattern) is { IsEmpty: false } named => (Stripped(subject), named),
            _ => null,
        };

    private static ImmutableArray<object?> Disjunction(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation { Value.ConstantValue: { HasValue: true } constant } => [constant.Value],
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either when Disjunction(either.LeftPattern) is { IsEmpty: false } left
                && Disjunction(either.RightPattern) is { IsEmpty: false } right => left.AddRange(right),
            _ => [],
        };

    private static bool Retests(IOperation condition, IOperation opened)
        => Opened(condition) is ( { } held, _) && Same(held.Type, opened.Type) && SameValue(held, opened);

    private static IOperation? Successor(IConditionalOperation link) => link.WhenFalse ?? (Exits(link.WhenTrue) ? Sibling(link, offset: 1) : null);

    private static IOperation? Sibling(IOperation link, int offset)
        => link.Parent is IBlockOperation { Operations: var steps } && steps.IndexOf(link) + offset is var at and >= 0 && at < steps.Length ? steps[at] : null;

    private static bool Exits(IOperation? branch)
        => branch switch {
            IReturnOperation or IThrowOperation or IBranchOperation or IExpressionStatementOperation { Operation: IThrowOperation } => true,
            IBlockOperation { Operations: [.., var last] } => Exits(last),
            _ => false,
        };

    // --- [VALUES]

    internal static bool Projects(IOperation result, IOperation subject, ISymbol? bound = null)
        => Stripped(result) switch {
            IBlockOperation { Operations: [.., IReturnOperation last] } => Projects(last, subject, bound),
            IReturnOperation { ReturnedValue: { } value } => Projects(value, subject, bound),
            IInvocationOperation call when !call.TargetMethod.ReturnsVoid
                => (call.Instance is { } instance && Projects(instance, subject, bound)) || call.Arguments.Any(argument => Projects(argument.Value, subject, bound)),
            IObjectCreationOperation made => made.Arguments.Any(argument => Projects(argument.Value, subject, bound)),
            IConversionOperation conversion => Projects(conversion.Operand, subject, bound),
            var value => SameValue(value, subject) || Same(Variable(value), bound),
        };

    private static bool SameValue(IOperation? left, IOperation? right)
        => (left, right) switch {
            (ILocalReferenceOperation { Local: { RefKind: RefKind.None } first }, ILocalReferenceOperation second) => Same(first, second.Local),
            (IParameterReferenceOperation { Parameter: { RefKind: RefKind.None } first }, IParameterReferenceOperation second) => Same(first, second.Parameter),
            (IFieldReferenceOperation { Field: { IsReadOnly: true } first, Instance: var receiver }, IFieldReferenceOperation second)
                => Same(first, second.Field) && SameValue(receiver, second.Instance),
            (IInstanceReferenceOperation first, IInstanceReferenceOperation second) => first.ReferenceKind == second.ReferenceKind && Same(first.Type, second.Type),
            (null, null) => true,
            _ => false,
        };
}
