using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CatchAllArmRule() : CompilationStartAnalyzer(Descriptors.CoveredCatchAll, Descriptors.FallbackCatchAll) {
    private const string CatchAllArm = "Catch-all arm";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? flags = host.Type(typeof(FlagsAttribute));
        ThinktectureSymbols generated = host.Table(static start => new ThinktectureSymbols(start));
        ImmutableArray<ISymbol> unionValues = host.Members("P:System.Runtime.CompilerServices.IUnion.Value");
        bool HasSwitch(INamedTypeSymbol type) => !generated.Switches(type).IsEmpty;
        INamedTypeSymbol? CaseOwner(ITypeSymbol type)
            => type switch {
                INamedTypeSymbol { IsTupleType: true } tuple
                    => tuple.TupleElements.Select(element => CaseOwner(element.Type)).OfType<INamedTypeSymbol>().ToImmutableArray() is [var single] ? single : null,
                _ => UnderlyingType(type) is INamedTypeSymbol named && (IsClosedOrUnion(named) || HasSwitch(named)) ? named : null,
            };
        (INamedTypeSymbol Owner, IOperation Value)? Subject(IOperation value)
            => SkipConversions(value) switch {
                IPropertyReferenceOperation { Instance: { Type: INamedTypeSymbol owner } receiver, Property: var property }
                    when (owner.IsUnion && OverriddenOrImplementedMembers(property).Any(contract => IsOneOf(contract, unionValues)))
                        || (generated.IsUnionValue(property) && HasSwitch(owner)) => (owner, SkipConversions(receiver)),
                { Type: { } type } operand when CaseOwner(type) is { } owner => (owner, operand),
                _ => null,
            };
        bool IsCase(INamedTypeSymbol owner, ISymbol? symbol, CancellationToken token)
            => symbol switch {
                ITypeSymbol type when IsClosedOrUnion(owner)
                    => TraverseBreadthFirst<ITypeSymbol>(Cases(owner, token), nested => Cases(nested, token), SymbolEqualityComparer.Default).Any(nested => IsOrDerivesFrom(type, nested)),
                ITypeSymbol type => generated.Cases(owner).Contains(type, SymbolEqualityComparer.Default) || (!SymbolEqualityComparer.Default.Equals(type, owner) && IsOrDerivesFrom(type, owner)),
                IFieldSymbol item => generated.IsSmartEnum(owner) && generated.Cases(owner).Contains(item, SymbolEqualityComparer.Default),
                _ => false,
            };
        (INamedTypeSymbol Owner, Func<IOperation, bool> IsCaseTest)? CaseTest(IOperation subject, CancellationToken token)
            => SkipConversions(subject) switch {
                IMemberReferenceOperation { Instance.Type: INamedTypeSymbol owner, Member: var member } when generated.IsKeyMember(owner, member) && HasSwitch(owner)
                    => (owner, static test => test is IRelationalPatternOperation || (test is not IPatternOperation && test.ConstantValue is { HasValue: true, Value: not null })),
                _ when Subject(subject) is (var owner, _)
                    => (owner, test => IsCase(owner, test switch { IPatternOperation pattern => pattern.NarrowedType, IMemberReferenceOperation member => member.Member, _ => null }, token)),
                _ => null,
            };
        (IOperation Test, IOperation Value, INamedTypeSymbol Owner, ITypeSymbol Case)? ConditionalTest(IOperation operation, CancellationToken token)
            => (operation switch {
                IConditionalOperation { Type: not null, Condition: var condition } => TypeTest(SkipConversions(condition)),
                ICoalesceOperation { Value: var value } when SkipConversions(value) is IConversionOperation { IsTryCast: true } cast => cast,
                _ => null,
            }) is { } test
            && (test switch {
                IIsPatternOperation { Value: var value, Pattern.NarrowedType: var type } => (value, type),
                IIsTypeOperation { ValueOperand: var value, TypeOperand: var type } => (value, type),
                IConversionOperation { Operand: var value, Type: { } type } => (value, type),
                _ => default,
            }) is ( { } tested, { } narrowed)
            && Subject(tested) is (var owner, var subject) && IsCase(owner, narrowed, token)
                ? (test, subject, owner, narrowed)
                : null;
        IEnumerable<Diagnostic> Find(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                ISwitchExpressionOperation choice when UnderlyingType(choice.Value.Type)?.TypeKind is TypeKind.Enum => FindEnumArms(choice, flags, host, analysis),
                IConditionalOperation branch when EnumComparisons(branch, flags) is (var type, var subject, var fallback, var uncovered)
                    && !IsCapturedAsSyntax(branch, host) && !IsDeserialized(subject, type, host, analysis)
                    => [Diagnostic.Create(Descriptors.FallbackCatchAll, fallback.Syntax.GetLocation(), "Fallback branch", type.Name, CaseAdvice([.. uncovered.Select(EnumMemberName)]))],
                ISwitchExpressionOperation or ISwitchOperation when SwitchArms(operation) is (var subject, var arms)
                    && arms.Any(static arm => MatchesEverything(arm.Test, arm.Guard))
                    && CaseTest(subject, analysis.CancellationToken) is (var owner, var isCaseTest)
                    && arms.Any(arm => !MatchesEverything(arm.Test, arm.Guard)
                        && (arm.Test?.DescendantsAndSelf().Any(isCaseTest) is true || TestsSubject(arm.Guard, arm.Test, subject, isCaseTest)))
                    && !IsCapturedAsSyntax(operation, host)
                    => arms.Where(static arm => MatchesEverything(arm.Test, arm.Guard)).SelectMany(arm => FindCaseArm(operation, subject, arm.Arm, owner, analysis.CancellationToken)),
                _ when ConditionalTest(operation, analysis.CancellationToken) is (var test, var value, var owner, var type)
                    && !(ExplicitParent(operation) is { } enclosing && Fallback(enclosing) == operation
                        && ConditionalTest(enclosing, analysis.CancellationToken) is (_, var outerValue, var outerOwner, _)
                        && SymbolEqualityComparer.Default.Equals(outerOwner, owner) && IsSameValue(outerValue, value))
                    && Iterate(Fallback(operation), Fallback).Select(next => ConditionalTest(next, analysis.CancellationToken))
                        .TakeWhile(next => next is (_, var nextValue, var nextOwner, _) && SymbolEqualityComparer.Default.Equals(nextOwner, owner) && IsSameValue(nextValue, value))
                        .Any(next => next is (_, _, _, var nextType) && !SymbolEqualityComparer.Default.Equals(nextType, type))
                    && !IsCapturedAsSyntax(operation, host)
                    => [Diagnostic.Create(Descriptors.FallbackCatchAll, test.Syntax.GetLocation(), "Conditional dispatch", owner.Name, SwitchAdvice(owner, value))],
                _ => [],
            };
        return [new AnalyzerAction.Operation([OperationKind.SwitchExpression, OperationKind.Switch, OperationKind.Conditional, OperationKind.Coalesce], Find)];
    }

    private static bool TestsSubject(IOperation? guard, IOperation? pattern, IOperation subject, Func<IOperation, bool> isCaseTest)
        => guard?.DescendantsAndSelf().Any(isCaseTest) is true
        && guard.DescendantsAndSelf().Any(part => IsSameValue(part, subject)
            || (pattern is IDeclarationPatternOperation { DeclaredSymbol: { } local } && IsSame(Variable(part), local)));

    private static ITypeSymbol? UnderlyingType(ITypeSymbol? type)
        => type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] } ? underlying : type;

    // --- [PATTERNS]

    private static IEnumerable<object?> Constants(IPatternOperation pattern)
        => TypePatterns.Alternatives(pattern).OfType<IConstantPatternOperation>().Select(static alternative => alternative.Value.ConstantValue).Where(static constant => constant.HasValue)
            .Select(static constant => constant.Value);

    private static IEnumerable<ITypeSymbol> MatchedTypes(IPatternOperation pattern)
        => TypePatterns.Alternatives(pattern).Where(static item => !MatchesEverything(item, guard: null) && (item is not IRecursivePatternOperation recursive
            || recursive.DeconstructionSubpatterns.Concat(recursive.PropertySubpatterns.Select(static part => part.Pattern)).All(static part => MatchesEverything(part, guard: null))))
            .Select(TypePatterns.MatchedType).OfType<ITypeSymbol>();

    private static bool ReturnsSubject(ISwitchExpressionOperation choice, ISwitchExpressionArmOperation arm)
        => IsDerivedFrom(arm.Value, choice.Value, arm.Pattern is IDeclarationPatternOperation declaration ? declaration.DeclaredSymbol : null);

    // --- [ENUMS]

    private static INamedTypeSymbol? EnumType(ITypeSymbol? type, INamedTypeSymbol? flags)
        => type is INamedTypeSymbol { TypeKind: TypeKind.Enum } named && FindAttribute(named, flags) is null ? named : null;

    private static string EnumMemberName(ISymbol member) => $"`{member.ContainingType.Name}.{member.Name}`";

    private static ImmutableArray<ISymbol> UncoveredMembers(INamedTypeSymbol type, ImmutableHashSet<object?> covered)
        => [
            .. type.GetMembers().OfType<IFieldSymbol>().Where(member => member.HasConstantValue && !covered.Contains(member.ConstantValue))
                .GroupBy(static member => member.ConstantValue).Select(static aliases => aliases.First()),
        ];

    private static IEnumerable<Diagnostic> FindEnumArms(ISwitchExpressionOperation choice, INamedTypeSymbol? flags, CompilationStart host, OperationAnalysisContext analysis)
        => choice.SemanticModel is { } model && EnumType(UnderlyingType(choice.Value.Type), flags) is { } type
            && choice.Arms.Where(static arm => MatchesEverything(arm.Pattern, arm.Guard)
                    || (arm is { Guard: null, Pattern: INegatedPatternOperation { Pattern: var excluded } } && Constants(excluded).Any()))
                .ToImmutableArray() is { IsEmpty: false } catchAlls
            && choice.Arms.Where(static arm => arm.Guard is null).SelectMany(static arm => Constants(arm.Pattern)).Where(static value => value is not null).ToImmutableHashSet()
                is { IsEmpty: false } covered
            && UncoveredMembers(type, covered) is var uncovered
            && catchAlls.Where(arm => uncovered.IsEmpty || ((IsInSource(type) || uncovered.Length is 1) && !ReturnsSubject(choice, arm))).ToImmutableArray() is { IsEmpty: false } reported
            && !IsCapturedAsSyntax(choice, host) && !IsDeserialized(choice.Value, type, host, analysis)
            ? reported.Select(arm => CatchAll(choice, arm, owner: type, uncovered, model, analysis.CancellationToken))
            : [];

    private static bool IsDeserialized(IOperation value, INamedTypeSymbol type, CompilationStart host, OperationAnalysisContext analysis)
        => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).Any(origin => origin switch {
            IArgumentOperation { Parameter.OriginalDefinition: { Type: ITypeParameterSymbol result, ContainingSymbol: IMethodSymbol method } } => Deserializes(method, result),
            IAwaitOperation { Operation: var awaited }
                => Iterate(SkipConversions(awaited), static value => value is IInvocationOperation call ? Receiver(call) : null).OfType<IInvocationOperation>().Any(static call =>
                    call.TargetMethod.OriginalDefinition is { ReturnType: INamedTypeSymbol { TypeArguments: [ITypeParameterSymbol result] } } method && Deserializes(method, result)),
            IInvocationOperation { TargetMethod.OriginalDefinition: { ReturnType: ITypeParameterSymbol result } method } when Deserializes(method, result) => true,
            IArgumentOperation or IAssignmentOperation => false,
            { Type: { } source } => !SymbolEqualityComparer.Default.Equals(UnderlyingType(source), type),
            _ => false,
        });

    private static bool Deserializes(IMethodSymbol method, ITypeParameterSymbol result)
        => result.TypeParameterKind is TypeParameterKind.Method && !IsInSource(method)
        && !method.Parameters.Any(parameter => parameter.RefKind is not RefKind.Out && parameter.Type switch {
            INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var returned } => ContainsTypeParameter(returned, result),
            { OriginalDefinition.SpecialType: SpecialType.System_Collections_Generic_IEnumerable_T } items => ContainsTypeParameter(items, result),
            var type => SymbolEqualityComparer.Default.Equals(type, result) || type.AllInterfaces.Any(contract => ContainsTypeParameter(contract, result)),
        });

    // --- [BRANCHES]

    private static (INamedTypeSymbol Type, IOperation Subject, IOperation Fallback, ImmutableArray<ISymbol> Uncovered)? EnumComparisons(IConditionalOperation first, INamedTypeSymbol? flags)
        => ConstantTest(first.Condition) is ( { } subject, _) && EnumType(subject.Type, flags) is { } type
        && !(first.Parent is IConditionalOperation outer && outer.WhenFalse == first && IsTestOf(outer.Condition, subject))
        && !(Sibling(first, offset: -1) is IConditionalOperation { WhenFalse: null } previous && AlwaysExits(previous.WhenTrue) && IsTestOf(previous.Condition, subject))
        && Iterate(first, branch => NextBranch(branch) is IConditionalOperation next && IsTestOf(next.Condition, subject) ? next : null).ToImmutableArray() is var branches
        && NextBranch(branches[^1]) is { } fallback
        && UncoveredMembers(type, [.. branches.SelectMany(static branch => ConstantTest(branch.Condition) is (_, var constants) ? constants : [])]) is { IsEmpty: false } uncovered
        && (uncovered.Length is 1 || (branches.Length >= 2 && IsInSource(type)))
        && !IsDerivedFrom(fallback, subject)
            ? (type, subject, fallback, uncovered)
            : null;

    private static (IOperation Subject, ImmutableArray<object?> Constants)? ConstantTest(IOperation condition)
        => SkipConversions(condition) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, OperatorMethod: null } binary => (SkipConversions(binary.LeftOperand), SkipConversions(binary.RightOperand)) switch {
                ( { ConstantValue.HasValue: false } subject, { ConstantValue: { HasValue: true } constant }) => (subject, [constant.Value]),
                ( { ConstantValue: { HasValue: true } constant }, { ConstantValue.HasValue: false } subject) => (subject, [constant.Value]),
                _ => null,
            },
            IIsPatternOperation { Value: var subject, Pattern: var pattern }
                when TypePatterns.Alternatives(pattern).ToImmutableArray() is var alternatives
                    && alternatives.All(static alternative => alternative is IConstantPatternOperation { Value.ConstantValue.HasValue: true })
                => (SkipConversions(subject), [.. alternatives.OfType<IConstantPatternOperation>().Select(static constant => constant.Value.ConstantValue.Value)]),
            _ => null,
        };

    private static bool IsTestOf(IOperation condition, IOperation subject) => ConstantTest(condition) is ( { } tested, _) && SymbolEqualityComparer.Default.Equals(tested.Type, subject.Type) && IsSameValue(tested, subject);

    private static IOperation? NextBranch(IConditionalOperation branch) => branch.WhenFalse ?? (AlwaysExits(branch.WhenTrue) ? Sibling(branch, offset: 1) : null);

    private static IOperation? Sibling(IOperation statement, int offset)
        => statement.Parent is IBlockOperation { Operations: var statements } && statements.IndexOf(statement) + offset is var index and >= 0 && index < statements.Length
            ? statements[index]
            : null;

    // --- [CASES]

    private static bool IsClosedOrUnion(ITypeSymbol type) => type.IsUnion || type.IsClosed;

    private static bool IsOrDerivesFrom(ITypeSymbol type, ITypeSymbol ancestor) => BaseTypesAndSelf(type).Concat(type.AllInterfaces).Contains(ancestor, SymbolEqualityComparer.Default);

    private static ImmutableArray<ITypeSymbol> Cases(ITypeSymbol owner, CancellationToken token)
        => owner switch {
            { IsUnion: true } => [.. owner.UnionCaseTypes],
            { IsClosed: true } when owner.GetClosedDerivedTypeInfo(token) is { IsComplete: true } info => [.. info.ClosedDerivedTypes],
            _ => [],
        };

    private static IEnumerable<ITypeSymbol> UncoveredCases(
        ImmutableArray<ITypeSymbol> cases, ImmutableArray<ITypeSymbol> covered, ImmutableHashSet<ITypeSymbol> ancestors, CancellationToken token)
        => cases.Where(type => !covered.Any(ancestor => IsOrDerivesFrom(type, ancestor))).SelectMany(type =>
            !ancestors.Contains(type) && covered.Any(item => IsOrDerivesFrom(item, type)) && Cases(type, token) is { IsEmpty: false } nested
                ? UncoveredCases(nested, covered, ancestors.Add(type), token) : [type]);

    private static IEnumerable<Diagnostic> FindCaseArm(IOperation operation, IOperation subject, IOperation arm, INamedTypeSymbol owner, CancellationToken token)
        => (operation, arm) is not (ISwitchExpressionOperation { SemanticModel: { } model } choice, ISwitchExpressionArmOperation caught)
            || !IsClosedOrUnion(owner) || !SymbolEqualityComparer.Default.Equals(UnderlyingType(SkipConversions(subject).Type), owner)
            ? [Diagnostic.Create(Descriptors.FallbackCatchAll, arm.Syntax.GetLocation(), CatchAllArm, owner.Name, SwitchAdvice(owner, subject))]
            : Cases(owner, token) is { IsEmpty: false } cases
                && UncoveredCases(
                    cases, [.. choice.Arms.Where(other => other != caught && other.Guard is null).SelectMany(static other => MatchedTypes(other.Pattern))],
                    ImmutableHashSet.Create<ITypeSymbol>(SymbolEqualityComparer.Default, owner), token).ToImmutableArray<ISymbol>() is var uncovered
                && (uncovered.IsEmpty || (uncovered.All(type => model.IsAccessible(arm.Syntax.SpanStart, type)) && !ReturnsSubject(choice, caught)))
                ? [CatchAll(choice, caught, owner, uncovered, model, token)]
                : [];

    private static Diagnostic CatchAll(
        ISwitchExpressionOperation choice, ISwitchExpressionArmOperation arm, INamedTypeSymbol owner, ImmutableArray<ISymbol> uncovered, SemanticModel model, CancellationToken token)
        => (uncovered.Select(symbol => symbol is ITypeSymbol type ? $"`{type.ToMinimalDisplayString(model, arm.Syntax.SpanStart)}`" : EnumMemberName(symbol))
                .ToImmutableArray(),
            choice.Value.Type is { IsReferenceType: true } or { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T }
                && TypePatterns.MatchesNull(arm.Pattern) is true
                && !choice.Arms.Any(other => other != arm && other.Guard is null && TypePatterns.MatchesNull(other.Pattern) is true)
                && model.GetTypeInfo(choice.Value.Syntax, token).Nullability.FlowState is not NullableFlowState.NotNull) switch {
                    ([], false) when owner.TypeKind is TypeKind.Enum
                        => Descriptors.CoveredCatchAll.With(arm.Syntax.GetLocation(), model, [Edits.Remove(arm.Syntax, token)], token, owner.Name),
                    (var names, var lacksNull) => Descriptors.FallbackCatchAll.With(
                        arm.Syntax.GetLocation(), model,
                        (names, lacksNull, arm.Pattern, uncovered.OfType<ITypeSymbol>().ToImmutableArray()) switch {
                            ([], false, _, _) => [Edits.Remove(arm.Syntax, token)],
                            ([], true, IDiscardPatternOperation discard, _) => [Edits.Replace(discard.Syntax, $"null")],
                            (_, true, IDiscardPatternOperation discard, { IsEmpty: false } types) => [Edits.Replace(discard.Syntax, $"{types: or} or null")],
                            (_, false, IDiscardPatternOperation discard, { IsEmpty: false } types) => [Edits.Replace(discard.Syntax, $"{types: or}")],
                            _ => [],
                        },
                        token, CatchAllArm, owner.Name,
                        (names, lacksNull) switch {
                            ([], false) => "delete it, as every case has an arm",
                            ([], true) => "write `null` in its place",
                            (_, true) => CaseAdvice([.. names, "`null`"]),
                            _ => CaseAdvice(names),
                        }),
                };

    private static string CaseAdvice(ImmutableArray<string> names)
        => names switch {
            [var name] => $"name {name} in an arm of its own",
            _ => $"name {string.Join(separator: " and ", names)} in arms of their own",
        };

    private static string SwitchAdvice(INamedTypeSymbol owner, IOperation subject)
        => IsClosedOrUnion(owner) ? $"name every case in a `switch` expression over `{subject.Syntax}`" : "call generated `Switch`";

    // --- [CONDITIONALS]

    private static IOperation? TypeTest(IOperation condition)
        => condition switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, OperatorMethod: null, LeftOperand: var first } => TypeTest(SkipConversions(first)),
            IIsPatternOperation { Pattern: IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation } or IIsTypeOperation { IsNegated: false }
                => condition,
            _ => null,
        };

    private static IOperation? Fallback(IOperation operation)
        => operation switch {
            IConditionalOperation { Type: not null, WhenFalse: { } fallback } => SkipConversions(fallback),
            ICoalesceOperation { WhenNull: var fallback } => SkipConversions(fallback),
            _ => null,
        };
}
