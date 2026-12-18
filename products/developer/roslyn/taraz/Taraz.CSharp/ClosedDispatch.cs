using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeParameterTestRule() : CompilationStartAnalyzer(Descriptors.TypeParameterTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? typeClass = host.Type(typeof(Type));
        ImmutableArray<IMethodSymbol> typeReads = GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));
        bool IsConcrete(ITypeSymbol? type) => type is INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct, IsAbstract: false } && IsSame(type.ContainingAssembly, host.Compilation.Assembly);
        ITypeSymbol? ParameterOf(IOperation value, OperationAnalysisContext analysis)
            => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).Select(origin => SkipConversions(origin) switch {
                ITypeOfOperation { TypeOperand: ITypeParameterSymbol parameter } => parameter,
                IInvocationOperation { Instance: { } instance } call when IsOneOf(call.TargetMethod, typeReads) => SkipConversions(instance).Type as ITypeParameterSymbol,
                _ => null,
            }).Distinct(SymbolEqualityComparer.Default).ToImmutableArray() is [ITypeParameterSymbol single] ? single : null;
        IEnumerable<(IOperation Site, ITypeSymbol? Input, ITypeSymbol? Type)> TypeTests(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                IDeclarationPatternOperation { MatchesNull: true } => [],
                IPatternOperation { Parent: IIsPatternOperation test } pattern => [(test, pattern.InputType, pattern.NarrowedType)],
                IPatternOperation pattern => [(pattern, pattern.InputType, pattern.NarrowedType)],
                IIsTypeOperation test => [(test, test.ValueOperand.Type, test.TypeOperand)],
                IConversionOperation { IsTryCast: true } cast => [(cast, cast.Operand.Type, cast.Type)],
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    when IsSame(left.Type, typeClass) && IsSame(right.Type, typeClass)
                    => from side in new[] { (Compared: left, Constant: right), (Compared: right, Constant: left) }
                       let type = (SkipConversions(side.Constant) as ITypeOfOperation)?.TypeOperand
                       where IsConcrete(type)
                       select (operation, ParameterOf(side.Compared, analysis), type),
                _ => [],
            };
        return [
            new AnalyzerAction.Operation([
                OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern, OperationKind.IsType, OperationKind.Conversion, OperationKind.Binary,
            ], (operation, analysis) => TypeTests(operation, analysis).Select(test =>
                test is (var site, ITypeParameterSymbol parameter, { } type) && IsConcrete(type)
                && OverriddenOrImplementedMembers(AssociatedMember(analysis.ContainingSymbol)).All(static contract => IsInSource(contract))
                    ? Diagnostic.Create(Descriptors.TypeParameterTest, site.Syntax.GetLocation(), site.Syntax, parameter.Name, type.Name)
                    : null).OfType<Diagnostic>()),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NamedValueRule() : CompilationStartAnalyzer(Descriptors.NamedValue) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Operation([OperationKind.SwitchExpression], (operation, analysis) => operation is ISwitchExpressionOperation {
                IsExhaustive: true, Arms: [{ Guard: null } arm], Value: var subject, SemanticModel: { } model,
                Syntax: SwitchExpressionSyntax { GoverningExpression: var governing, Arms: [{ Expression: var result }] } choice,
            } && arm.Pattern.DescendantsAndSelf().OfType<IPatternOperation>().All(static pattern => SymbolEqualityComparer.Default.Equals(pattern.InputType, pattern.NarrowedType))
                && !IsCapturedAsSyntax(operation, host)
                    ? [
                        arm switch {
                            { Pattern: IDiscardPatternOperation }
                                when subject is ILocalReferenceOperation or IParameterReferenceOperation or IInstanceReferenceOperation or ILiteralOperation
                                => Descriptors.NamedValue.With(
                                    choice.GetLocation(), model, [Edits.Replace(choice, $"{result}")], analysis.CancellationToken, governing, "write the arm"),
                            { Pattern: IDeclarationPatternOperation { MatchesNull: true }, Locals: [var local] }
                                when References(arm, local).ToImmutableArray() is [var read]
                                    && Iterate(read, static operand => operand.Parent).TakeWhile(operand => operand.Parent != arm).All(static operand =>
                                        operand.Parent is { } parent && parent.ChildOperations.First() == operand
                                        && parent is not (IAnonymousFunctionOperation or INameOfOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                                            or IArgumentOperation { Parameter.RefKind: not RefKind.None }))
                                => Descriptors.NamedValue.With(
                                    choice.GetLocation(), model, [Edits.Replace(choice, $"{result}"), Edits.Replace(read.Syntax, $"{governing}")],
                                    analysis.CancellationToken, governing, $"write the value where `{local.Name}` is read"),
                            { Locals.IsEmpty: true }
                                => Diagnostic.Create(Descriptors.NamedValue, choice.GetLocation(), governing, "preserve evaluation of the subject before the arm"),
                            { Locals: var locals } => Diagnostic.Create(
                                Descriptors.NamedValue, choice.GetLocation(), governing,
                                $"declare {string.Join(", ", locals.Select(static local => $"`{local.Name}`"))} in a local or a query `let`"),
                        },
                    ]
                    : []),
        ];
}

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
                ITypeSymbol type => generated.Cases(owner).Contains(type, SymbolEqualityComparer.Default) || (!IsSame(type, owner) && InheritsFrom(type, owner)),
                IFieldSymbol item => generated.IsSmartEnum(owner) && generated.Cases(owner).Contains(item, SymbolEqualityComparer.Default),
                _ => false,
            };
        (INamedTypeSymbol Owner, Func<IOperation, bool> IsCaseTest)? CaseTest(IOperation subject, CancellationToken token)
            => SkipConversions(subject) switch {
                IMemberReferenceOperation { Instance.Type: INamedTypeSymbol owner, Member: var member } when generated.IsKeyMember(owner, member) && HasSwitch(owner)
                    => (owner, static test => test is IRelationalPatternOperation || (test is not IPatternOperation && test.ConstantValue is { HasValue: true, Value: not null })),
                _ when Subject(subject) is (var owner, _)
                    => (owner, test => IsCase(owner, (test as IPatternOperation)?.NarrowedType ?? (test as IMemberReferenceOperation)?.Member, token)),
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
        return [
            new AnalyzerAction.Operation([OperationKind.SwitchExpression], (operation, analysis) => FindEnumArms((ISwitchExpressionOperation)operation, flags, host, analysis)),
            new AnalyzerAction.Operation([OperationKind.Conditional], (operation, analysis) =>
                !IsCapturedAsSyntax(operation, host) && EnumComparisons((IConditionalOperation)operation, flags) is ({ } type, { } subject, { } fallback, var uncovered)
                && !IsDeserialized(subject, type, host, analysis)
                    ? [Diagnostic.Create(Descriptors.FallbackCatchAll, fallback.Syntax.GetLocation(), "Fallback branch", type.Name, CaseAdvice([.. uncovered.Select(EnumMemberName)]))]
                    : []),
            new AnalyzerAction.Operation([OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) =>
                SwitchArms(operation) is ({ } subject, var arms) && CaseTest(subject, analysis.CancellationToken) is ({ } owner, var isCaseTest)
                && arms.Any(arm => !MatchesEverything(arm.Test, arm.Guard)
                    && new[] { arm.Test, arm.Guard }.OfType<IOperation>().Any(test => test.DescendantsAndSelf().Any(isCaseTest)))
                    ? arms.Where(static arm => MatchesEverything(arm.Test, arm.Guard)).SelectMany(arm => FindCaseArm(operation, subject, arm.Arm, owner, analysis.CancellationToken))
                    : []),
            new AnalyzerAction.Operation([OperationKind.Conditional, OperationKind.Coalesce], (operation, analysis) =>
                ConditionalTest(operation, analysis.CancellationToken) is (var test, var value, var owner, var type)
                && !(ExplicitParent(operation) is { } enclosing && Fallback(enclosing) == operation
                    && ConditionalTest(enclosing, analysis.CancellationToken) is (_, var outerValue, var outerOwner, _) && IsSame(outerOwner, owner) && IsSameVariable(outerValue, value))
                && Iterate(Fallback(operation), Fallback).Select(next => ConditionalTest(next, analysis.CancellationToken))
                    .TakeWhile(next => next is (_, var nextValue, var nextOwner, _) && IsSame(nextOwner, owner) && IsSameVariable(nextValue, value))
                    .Any(next => next is (_, _, _, var nextType) && !IsSame(nextType, type))
                    ? [Diagnostic.Create(Descriptors.FallbackCatchAll, test.Syntax.GetLocation(), "Conditional dispatch", owner.Name, SwitchAdvice(owner, value))]
                    : []),
        ];
    }

    private static ITypeSymbol? UnderlyingType(ITypeSymbol? type)
        => type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] } ? underlying : type;

    // --- [PATTERNS]

    private static IEnumerable<IPatternOperation> Alternatives(IPatternOperation pattern)
        => pattern is IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either ? [.. Alternatives(either.LeftPattern), .. Alternatives(either.RightPattern)] : [pattern];

    private static IEnumerable<object?> Constants(IPatternOperation pattern)
        => Alternatives(pattern).OfType<IConstantPatternOperation>().Select(static alternative => alternative.Value.ConstantValue).Where(static constant => constant.HasValue)
            .Select(static constant => constant.Value);

    private static IEnumerable<ITypeSymbol> MatchedTypes(IPatternOperation pattern)
        => Alternatives(pattern).Where(static alternative => !MatchesEverything(alternative, guard: null)).Select(static alternative => alternative switch {
            IDeclarationPatternOperation { MatchedType: var type } => type,
            ITypePatternOperation { MatchedType: var type } => type,
            IRecursivePatternOperation { MatchedType: var type } recursive
                when recursive.DeconstructionSubpatterns.Concat(recursive.PropertySubpatterns.Select(static part => part.Pattern)).All(static part => MatchesEverything(part, guard: null))
                => type,
            _ => null,
        }).OfType<ITypeSymbol>();

    private static bool IsOnlyNullArm(ISwitchExpressionOperation choice, ISwitchExpressionArmOperation arm, CancellationToken token)
        => choice.Value.Type is { IsReferenceType: true } or { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T }
        && !(arm.Pattern is INegatedPatternOperation { Pattern: var excluded } && Constants(excluded).Contains(value: null))
        && !choice.Arms.Any(other => other != arm && other.Guard is null && Constants(other.Pattern).Contains(value: null))
        && choice.SemanticModel!.GetTypeInfo(choice.Value.Syntax, token).Nullability.FlowState is not NullableFlowState.NotNull;

    private static bool ReturnsSubject(ISwitchExpressionOperation choice, ISwitchExpressionArmOperation arm)
        => IsDerivedFrom(arm.Value, choice.Value, (arm.Pattern as IDeclarationPatternOperation)?.DeclaredSymbol);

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
        => choice.SemanticModel is not null && EnumType(UnderlyingType(choice.Value.Type), flags) is { } type
            && choice.Arms.Where(static arm => arm.Guard is null).SelectMany(static arm => Constants(arm.Pattern)).Where(static value => value is not null).ToImmutableHashSet()
                is { IsEmpty: false } covered
            && UncoveredMembers(type, covered) is var uncovered && !IsCapturedAsSyntax(choice, host) && !IsDeserialized(choice.Value, type, host, analysis)
            ? from arm in choice.Arms
              where MatchesEverything(arm.Pattern, arm.Guard) || (arm is { Guard: null, Pattern: INegatedPatternOperation { Pattern: var excluded } } && Constants(excluded).Any())
              where uncovered.IsEmpty || ((IsInSource(type) || uncovered.Length is 1) && !ReturnsSubject(choice, arm))
              select CatchAll(choice, arm, type, uncovered, analysis.CancellationToken)
            : [];

    private static bool IsDeserialized(IOperation value, INamedTypeSymbol type, CompilationStart host, OperationAnalysisContext analysis)
        => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value).Any(origin => origin switch {
            IArgumentOperation { Parameter.OriginalDefinition: { Type: ITypeParameterSymbol result, ContainingSymbol: IMethodSymbol method } } => Deserializes(method, result),
            IAwaitOperation { Operation: var awaited }
                => Iterate(SkipConversions(awaited) as IInvocationOperation, static call => Receiver(call) as IInvocationOperation).Any(static call =>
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
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals } binary => (SkipConversions(binary.LeftOperand), SkipConversions(binary.RightOperand)) switch {
                ( { ConstantValue.HasValue: false } subject, { ConstantValue: { HasValue: true } constant }) => (subject, [constant.Value]),
                ( { ConstantValue: { HasValue: true } constant }, { ConstantValue.HasValue: false } subject) => (subject, [constant.Value]),
                _ => null,
            },
            IIsPatternOperation { Value: var subject, Pattern: var pattern }
                when Alternatives(pattern).All(static alternative => alternative is IConstantPatternOperation { Value.ConstantValue.HasValue: true })
                => (SkipConversions(subject), [.. Constants(pattern)]),
            _ => null,
        };

    private static bool IsTestOf(IOperation condition, IOperation subject) => ConstantTest(condition) is ( { } tested, _) && IsSame(tested.Type, subject.Type) && IsSameValue(tested, subject);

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
            { IsClosed: true } => [.. owner.GetClosedDerivedTypeInfo(token).ClosedDerivedTypes],
            _ => [],
        };

    private static IEnumerable<ITypeSymbol> UncoveredCases(
        ImmutableArray<ITypeSymbol> cases, ImmutableArray<ITypeSymbol> covered, ImmutableHashSet<ITypeSymbol> ancestors, CancellationToken token)
        => cases.Where(type => !covered.Any(ancestor => IsOrDerivesFrom(type, ancestor))).SelectMany(type =>
            !ancestors.Contains(type) && Cases(type, token) is { IsEmpty: false } nested
                && UncoveredCases(nested, covered, ancestors.Add(type), token).ToImmutableArray() is var uncovered && uncovered.Length < nested.Length ? uncovered : [type]);

    private static IEnumerable<Diagnostic> FindCaseArm(IOperation operation, IOperation subject, IOperation arm, INamedTypeSymbol owner, CancellationToken token)
        => (operation, arm) is not (ISwitchExpressionOperation choice, ISwitchExpressionArmOperation caught)
            || !IsClosedOrUnion(owner) || !SymbolEqualityComparer.Default.Equals(UnderlyingType(SkipConversions(subject).Type), owner)
            ? [Diagnostic.Create(Descriptors.FallbackCatchAll, arm.Syntax.GetLocation(), CatchAllArm, owner.Name, SwitchAdvice(owner, subject))]
            : Cases(owner, token) is { IsEmpty: false } cases && (!owner.IsClosed || owner.GetClosedDerivedTypeInfo(token).IsComplete)
                && UncoveredCases(
                    cases, [.. choice.Arms.Where(other => other != caught && other.Guard is null).SelectMany(static other => MatchedTypes(other.Pattern))],
                    ImmutableHashSet.Create<ITypeSymbol>(SymbolEqualityComparer.Default, owner), token).ToImmutableArray<ISymbol>() is var uncovered
                && (uncovered.IsEmpty || (uncovered.All(type => choice.SemanticModel!.IsAccessible(arm.Syntax.SpanStart, type)) && !ReturnsSubject(choice, caught)))
                ? [CatchAll(choice, caught, owner, uncovered, token)]
                : [];

    private static Diagnostic CatchAll(
        ISwitchExpressionOperation choice, ISwitchExpressionArmOperation arm, INamedTypeSymbol owner, ImmutableArray<ISymbol> uncovered, CancellationToken token)
        => (uncovered, IsOnlyNullArm(choice, arm, token)) switch {
            ([], false) when owner.TypeKind is TypeKind.Enum
                => Descriptors.CoveredCatchAll.With(arm.Syntax.GetLocation(), choice.SemanticModel!, [Edits.Remove(arm.Syntax, token)], token, owner.Name),
            ([], false) => Descriptors.FallbackCatchAll.With(
                arm.Syntax.GetLocation(), choice.SemanticModel!, [Edits.Remove(arm.Syntax, token)], token, CatchAllArm, owner.Name, "delete it, as every case has an arm"),
            ([], true) => Descriptors.FallbackCatchAll.With(
                arm.Syntax.GetLocation(), choice.SemanticModel!, arm.Pattern is IDiscardPatternOperation ? [Edits.Replace(arm.Pattern.Syntax, $"null")] : [], token,
                CatchAllArm, owner.Name, "write `null` in its place"),
            (_, var lacksNull) => Descriptors.FallbackCatchAll.With(
                arm.Syntax.GetLocation(), choice.SemanticModel!, (arm.Pattern, uncovered.OfType<ITypeSymbol>().ToImmutableArray(), lacksNull) switch {
                    (IDiscardPatternOperation discard, { IsEmpty: false } types, true) => [Edits.Replace(discard.Syntax, $"{types: or} or null")],
                    (IDiscardPatternOperation discard, { IsEmpty: false } types, false) => [Edits.Replace(discard.Syntax, $"{types: or}")],
                    _ => [],
                }, token, CatchAllArm, owner.Name, CaseAdvice([
                    .. uncovered.Select(symbol => symbol is ITypeSymbol type ? $"`{type.ToMinimalDisplayString(choice.SemanticModel!, arm.Syntax.SpanStart)}`" : EnumMemberName(symbol)),
                    .. lacksNull ? ["`null`"] : ImmutableArray<string>.Empty,
                ])),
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

    private static bool IsSameVariable(IOperation left, IOperation right)
        => IsSame(Variable(left), Variable(right))
        || (left is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
            && right is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance });
}
