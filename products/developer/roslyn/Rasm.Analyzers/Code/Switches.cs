using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CatchAllArmAnalyzer() : RasmAnalyzer(Descriptors.CoveredCatchAll, Descriptors.FallbackCatchAll) {
    protected override void Start(CompilationStartAnalysisContext start) {
        INamedTypeSymbol? flags = WellKnownTypeProvider.GetOrCreate(start.Compilation).GetOrCreateTypeByMetadataName("System.FlagsAttribute");
        static IEnumerable<object?> Constants(IOperation test, CancellationToken token) {
            token.ThrowIfCancellationRequested();
            IEnumerable<object?> found = test switch {
                IConstantPatternOperation { Value.ConstantValue: { HasValue: true } constant } => [constant.Value],
                IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => Constants(either.RightPattern, token).Concat(Constants(either.LeftPattern, token)),
                _ => [],
            };
            foreach (object? constant in found) yield return constant;
        }
        INamedTypeSymbol? Exhaustible(ITypeSymbol? type) =>
            type is INamedTypeSymbol { TypeKind: TypeKind.Enum } subject && Sourced(subject) && (flags is null || Marked(subject, flags) is null) ? subject : null;
        static ImmutableArray<IFieldSymbol> Unnamed(INamedTypeSymbol subject, IReadOnlyCollection<object?> named) =>
            [.. subject.GetMembers().OfType<IFieldSymbol>().Where(member => member.HasConstantValue && !named.Contains(member.ConstantValue))];
        static string Listed(INamedTypeSymbol subject, ImmutableArray<IFieldSymbol> unnamed) => string.Join(", ", unnamed.Select(member => $"`{subject.Name}.{member.Name}`"));
        IEnumerable<Diagnostic> Enumerated(IOperation operation, ImmutableArray<(IOperation Arm, IOperation? Test, IOperation? Guard)> arms, CancellationToken token) =>
            operation is ISwitchExpressionOperation { Value.Type: var type } && Exhaustible(type) is { } subject
            && arms.Where(static arm => arm.Guard is null).Select(static arm => arm.Test).OfType<IOperation>().SelectMany(test => Constants(test, token)).ToImmutableHashSet() is { IsEmpty: false } named
            && Unnamed(subject, named) is var unnamed && (unnamed.IsEmpty ? Descriptors.CoveredCatchAll : Descriptors.FallbackCatchAll) is var rule
                ? arms.Where(arm => CatchesAll(arm, token) || (arm is { Guard: null, Test: INegatedPatternOperation { Pattern: var excluded } } && Constants(excluded, token).Any()))
                    .Select(arm => Diagnostic.Create(rule, arm.Arm.Syntax.GetLocation(), subject.Name, Listed(subject, unnamed)))
                : [];
        IEnumerable<Diagnostic> Chained(IConditionalOperation top, CancellationToken token) {
            IOperation? Next(IConditionalOperation link) => link.WhenFalse ?? (Exits(link.WhenTrue) ? Sibling(link, 1) : null);
            return Tested(top.Condition) is ( { } opened, _) && Exhaustible(opened.Type) is { } subject
                && !(top.Parent is IConditionalOperation outer && outer.WhenFalse == top && Tested(outer.Condition, opened) is not null)
                && !(Sibling(top, -1) is IConditionalOperation { WhenFalse: null } previous && Exits(previous.WhenTrue) && Tested(previous.Condition, opened) is not null)
                && Chain(top, link => {
                    token.ThrowIfCancellationRequested();
                    return Next(link) is IConditionalOperation next && Tested(next.Condition, opened) is not null ? next : null;
                }).ToImmutableArray() is { Length: >= 2 } links && Next(links.Last()) is { } fallback
                && Unnamed(subject, [.. links.SelectMany(link => Tested(link.Condition, opened) is (_, var more) ? more : [])]) is { IsEmpty: false } unnamed
                    ? [Diagnostic.Create(Descriptors.FallbackCatchAll, fallback.Syntax.GetLocation(), subject.Name, Listed(subject, unnamed))]
                    : [];
        }
        Report<IConditionalOperation>(start, [OperationKind.Conditional], (conditional, analysis) => Chained(conditional, analysis.CancellationToken));
        Report<IOperation>(start, [OperationKind.SwitchExpression], (operation, analysis) =>
            Dispatch(operation) is (_, var arms) ? Enumerated(operation, arms, analysis.CancellationToken) : []);
    }

    // --- [BRANCHES]

    private static (IOperation Subject, ImmutableArray<object?> Named)? Tested(IOperation condition, IOperation? opened = null) {
        (IOperation Subject, ImmutableArray<object?> Named)? tested = Stripped(condition) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals } binary => (Stripped(binary.LeftOperand), Stripped(binary.RightOperand)) switch {
                ( { ConstantValue.HasValue: false } subject, { ConstantValue: { HasValue: true } constant }) => (subject, [constant.Value]),
                ( { ConstantValue: { HasValue: true } constant }, { ConstantValue.HasValue: false } subject) => (subject, [constant.Value]),
                _ => null,
            },
            IIsPatternOperation { Value: var subject, Pattern: var pattern } when Disjunction(pattern) is { IsEmpty: false } named => (Stripped(subject), named),
            _ => null,
        };
        return tested is ( { } held, _) && (opened is null || (SymbolEqualityComparer.Default.Equals(held.Type, opened.Type) && held.Syntax.IsEquivalentTo(opened.Syntax))) ? tested : null;
    }

    private static ImmutableArray<object?> Disjunction(IPatternOperation pattern) =>
        pattern switch {
            IConstantPatternOperation { Value.ConstantValue: { HasValue: true } constant } => [constant.Value],
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either when Disjunction(either.LeftPattern) is { IsEmpty: false } left
                && Disjunction(either.RightPattern) is { IsEmpty: false } right => left.AddRange(right),
            _ => [],
        };

    private static IOperation? Sibling(IOperation link, int offset) =>
        link.Parent is IBlockOperation { Operations: var steps } && steps.IndexOf(link) + offset is var at and >= 0 && at < steps.Length ? steps[at] : null;

    private static bool Exits(IOperation? branch) =>
        branch is IReturnOperation or IThrowOperation or IBranchOperation or IExpressionStatementOperation { Operation: IThrowOperation }
        || (branch is IBlockOperation { Operations: { IsEmpty: false } steps } && Exits(steps[steps.Length - 1]));

    // --- [ARMS]

    internal static bool CatchesAll((IOperation Arm, IOperation? Test, IOperation? Guard) arm, CancellationToken cancellation) =>
        arm is { Guard: null, Test: null or IPatternOperation } && (arm.Test is not IPatternOperation pattern || Open(pattern, cancellation));

    private static bool Open(IPatternOperation pattern, CancellationToken cancellation) {
        static bool Whole(ITypeSymbol? matched, IPatternOperation tested) =>
            matched is null or { SpecialType: SpecialType.System_Object } || SymbolEqualityComparer.Default.Equals(matched, tested.InputType);
        cancellation.ThrowIfCancellationRequested();
        return pattern switch {
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => Open(either.LeftPattern, cancellation) || Open(either.RightPattern, cancellation),
            IBinaryPatternOperation both => Open(both.LeftPattern, cancellation) && Open(both.RightPattern, cancellation),
            IRecursivePatternOperation recursive => Whole(recursive.MatchedType, recursive) && recursive.PropertySubpatterns.IsEmpty
                && recursive.DeconstructionSubpatterns.All(child => Open(child, cancellation)),
            IDiscardPatternOperation => true,
            IDeclarationPatternOperation declaration => Whole(declaration.MatchedType, declaration),
            ITypePatternOperation type => Whole(type.MatchedType, type),
            INegatedPatternOperation { Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } } } => true,
            _ => false,
        };
    }
}
