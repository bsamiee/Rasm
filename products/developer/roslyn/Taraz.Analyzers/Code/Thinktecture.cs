using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ClosedCatchAllRule() : RuleSource(Descriptors.s_closedCatchAll) {
    private const string Arm = "Catch-all arm";

    private const string Conditional = "Conditional dispatch";

    private const string Called = "call generated `Switch`";

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Generated generated = host.Table(static held => new Generated(held));
        ImmutableArray<ISymbol> payloads = host.Members("P:System.Runtime.CompilerServices.IUnion.Value");
        bool Switching(INamedTypeSymbol owner) => !generated.Switches(owner).IsEmpty;
        INamedTypeSymbol? Owned(ITypeSymbol type)
            => type switch {
                INamedTypeSymbol { IsTupleType: true } tuple
                    => tuple.TupleElements.Select(element => Owned(element.Type)).OfType<INamedTypeSymbol>().ToImmutableArray() is [var sole] ? sole : null,
                INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } nullable => Owned(nullable.TypeArguments[0]),
                INamedTypeSymbol named when Native(named) || Switching(named) => named,
                _ => null,
            };
        (INamedTypeSymbol Owner, IOperation Value)? Subject(IOperation value)
            => Stripped(value) switch {
                IPropertyReferenceOperation { Instance: { Type: INamedTypeSymbol { IsUnion: true } owner } receiver, Property: var payload }
                    when Fulfilled(payload).Any(contract => Among(contract, payloads)) => (owner, Stripped(receiver)),
                IPropertyReferenceOperation { Instance: { Type: INamedTypeSymbol owner } receiver, Property: var payload } when generated.Payload(payload) && Switching(owner)
                    => (owner, Stripped(receiver)),
                { Type: { } type } held when Owned(type) is { } owner => (owner, held),
                _ => null,
            };
        bool Case(INamedTypeSymbol owner, ISymbol? held, CancellationToken token)
            => held switch {
                ITypeSymbol type when Native(owner)
                    => Reached<ITypeSymbol>(Cases(owner, token), known => Cases(known, token), SymbolEqualityComparer.Default)
                        .Any(known => Within(type, known)),
                ITypeSymbol type => generated.Cases(owner).Contains(type, SymbolEqualityComparer.Default) || (!Same(type, owner) && Derives(type, owner)),
                IFieldSymbol item => generated.SmartEnum(owner) && generated.Cases(owner).Contains(item, SymbolEqualityComparer.Default),
                _ => false,
            };
        (INamedTypeSymbol Owner, Func<IOperation, bool> Names)? Union(IOperation subject, CancellationToken token)
            => Stripped(subject) switch {
                IMemberReferenceOperation { Instance.Type: INamedTypeSymbol owner, Member: var member } when generated.KeyMember(owner, member) && Switching(owner)
                    => (owner, static test => test is IRelationalPatternOperation || (test is not IPatternOperation && test.ConstantValue is { HasValue: true, Value: not null })),
                _ when Subject(subject) is (var owner, _)
                    => (owner, test => Case(owner, (test as IPatternOperation)?.NarrowedType ?? (test as IMemberReferenceOperation)?.Member, token)),
                _ => null,
            };
        (IOperation Test, IOperation Value, INamedTypeSymbol Owner, ITypeSymbol Case)? Choice(IOperation operation, CancellationToken token)
            => (operation switch {
                IConditionalOperation { Type: not null, Condition: var condition } => Test(Stripped(condition)),
                ICoalesceOperation { Value: var value } when Stripped(value) is IConversionOperation { IsTryCast: true } cast => cast,
                _ => null,
            }) is { } test
            && (test switch {
                IIsPatternOperation { Value: var value, Pattern.NarrowedType: var narrowed } => (value, narrowed),
                IIsTypeOperation { ValueOperand: var value, TypeOperand: var narrowed } => (value, narrowed),
                IConversionOperation { Operand: var value, Type: { } narrowed } => (value, narrowed),
                _ => default,
            }) is ( { } tested, { } held)
            && Subject(tested) is (var owner, var subject) && Case(owner, held, token)
                ? (test, subject, owner, held)
                : null;
        return [
            new Rule.Operation([OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) => {
                if (Dispatch(operation) is ({ } subject, var arms) && Union(subject, analysis.CancellationToken) is ({ } owner, var names)
                    && arms.Any(arm => !CatchesAll(arm.Test, arm.Guard) && new[] { arm.Test, arm.Guard }.OfType<IOperation>().Any(part => part.DescendantsAndSelf().Any(names))))
                    foreach (Diagnostic found in arms.Where(static arm => CatchesAll(arm.Test, arm.Guard))
                        .Select(arm => Caught(operation, subject, arm.Arm, owner, analysis.CancellationToken)).OfType<Diagnostic>())
                        analysis.ReportDiagnostic(found);
            }),
            new Rule.Operation([OperationKind.Conditional, OperationKind.Coalesce], (operation, analysis) => {
                if (Choice(operation, analysis.CancellationToken) is (var test, var value, var owner, var held)
                    && !(Consumer(operation) is { } enclosing && Fallback(enclosing) == operation
                        && Choice(enclosing, analysis.CancellationToken) is (_, var before, var earlier, _) && Same(earlier, owner) && Reads(before, value))
                    && Chain(Fallback(operation), Fallback).Select(next => Choice(next, analysis.CancellationToken))
                        .TakeWhile(next => next is (_, var other, var target, _) && Same(target, owner) && Reads(other, value))
                        .Any(next => next is (_, _, _, var named) && !Same(named, held)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_closedCatchAll, test.Syntax.GetLocation(), Conditional, owner.Name, Native(owner) ? Expressed(value) : Called));
            }),
        ];
    }

    // --- [CASES]

    private static bool Native(ITypeSymbol type) => type.IsUnion || type.IsClosed;

    private static bool Within(ITypeSymbol type, ITypeSymbol known) => Bases(type).Concat(type.AllInterfaces).Contains(known, SymbolEqualityComparer.Default);

    private static ImmutableArray<ITypeSymbol> Cases(ITypeSymbol owner, CancellationToken token)
        => owner switch {
            { IsUnion: true } => [.. owner.UnionCaseTypes],
            { IsClosed: true } => [.. owner.GetClosedDerivedTypeInfo(token).ClosedDerivedTypes],
            _ => [],
        };

    private static IEnumerable<ITypeSymbol> Unnamed(
        ImmutableArray<ITypeSymbol> cases, ImmutableArray<ITypeSymbol> named, ImmutableHashSet<ITypeSymbol> path, CancellationToken token)
        => cases.Where(known => !named.Any(held => Within(known, held))).SelectMany(known =>
            !path.Contains(known) && Cases(known, token) is { IsEmpty: false } children
                && Unnamed(children, named, path.Add(known), token).ToImmutableArray() is var inner && inner.Length < children.Length ? inner : [known]);

    private static bool CoversNull(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation constant => Null(constant.Value),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => CoversNull(either.LeftPattern) || CoversNull(either.RightPattern),
            _ => false,
        };

    private static IEnumerable<ITypeSymbol> Listed(IPatternOperation pattern)
        => pattern switch {
            _ when CatchesAll(pattern, guard: null) => [],
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => [.. Listed(either.LeftPattern), .. Listed(either.RightPattern)],
            IDeclarationPatternOperation { MatchedType: { } type } => [type],
            ITypePatternOperation { MatchedType: var type } => [type],
            IRecursivePatternOperation { MatchedType: var type } whole
                when whole.DeconstructionSubpatterns.Concat(whole.PropertySubpatterns.Select(static part => part.Pattern)).All(static part => CatchesAll(part, guard: null))
                => [type],
            _ => [],
        };

    // --- [ARMS]

    private static Diagnostic? Caught(IOperation switched, IOperation subject, IOperation arm, INamedTypeSymbol owner, CancellationToken token)
        => (Native(owner), switched, arm) switch {
            (true, ISwitchExpressionOperation expression, ISwitchExpressionArmOperation caught) when SymbolEqualityComparer.Default.Equals(Stripped(subject).Type, owner)
                => Covered(expression, caught, owner, token),
            (true, _, _) => Diagnostic.Create(Descriptors.s_closedCatchAll, arm.Syntax.GetLocation(), Arm, owner.Name, Expressed(subject)),
            _ => Diagnostic.Create(Descriptors.s_closedCatchAll, arm.Syntax.GetLocation(), Arm, owner.Name, Called),
        };

    private static Diagnostic? Covered(ISwitchExpressionOperation switched, ISwitchExpressionArmOperation arm, INamedTypeSymbol owner, CancellationToken token) {
        SemanticModel model = switched.SemanticModel!;
        ImmutableArray<IPatternOperation> patterns = [.. switched.Arms.Where(held => held != arm && held.Guard is null).Select(static held => held.Pattern)];
        ImmutableArray<ITypeSymbol> cases = Cases(owner, token);
        ImmutableArray<ITypeSymbol> unnamed = [.. Unnamed(cases, [.. patterns.SelectMany(Listed)],
            ImmutableHashSet.Create<ITypeSymbol>(SymbolEqualityComparer.Default, owner), token)];
        bool absent = switched.Value.Type is { IsReferenceType: true } && !patterns.Any(CoversNull)
            && model.GetTypeInfo(switched.Value.Syntax, token).Nullability.FlowState is not NullableFlowState.NotNull;
        Location site = arm.Syntax.GetLocation();
        return (unnamed, absent) switch {
            _ when cases.IsEmpty || (owner.IsClosed && !owner.GetClosedDerivedTypeInfo(token).IsComplete) => null,
            ([], false) => Descriptors.s_closedCatchAll.With(site, model, [Edits.Remove(arm.Syntax, token)], token, Arm, owner.Name, "delete it, as every case has an arm"),
            ([], true) => Descriptors.s_closedCatchAll.With(
                site, model, arm.Pattern is IDiscardPatternOperation ? [Edits.Replace(arm.Pattern.Syntax, $"null")] : [], token, Arm, owner.Name, "write `null` in its place"),
            _ when unnamed.Any(known => !model.IsAccessible(arm.Syntax.SpanStart, known))
                || Projects(arm.Value, switched.Value, (arm.Pattern as IDeclarationPatternOperation)?.DeclaredSymbol) => null,
            _ => Descriptors.s_closedCatchAll.With(
                site, model, (arm.Pattern, absent) switch {
                    (IDiscardPatternOperation discard, true) => [Edits.Replace(discard.Syntax, $"{unnamed: or} or null")],
                    (IDiscardPatternOperation discard, false) => [Edits.Replace(discard.Syntax, $"{unnamed: or}")],
                    _ => [],
                }, token,
                Arm, owner.Name, Naming([.. unnamed.Select(known => $"`{known.ToMinimalDisplayString(model, arm.Syntax.SpanStart)}`").Concat(absent ? ["`null`"] : [])])),
        };
    }

    private static string Naming(ImmutableArray<string> cases)
        => cases switch {
            [var sole] => $"name {sole} in an arm of its own",
            _ => $"name {string.Join(separator: " and ", cases)} in arms of their own",
        };

    // --- [CONDITIONALS]

    private static string Expressed(IOperation value) => $"name every case in a `switch` expression over `{value.Syntax}`";

    private static IOperation? Test(IOperation operation)
        => operation switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, OperatorMethod: null, LeftOperand: var first } => Test(Stripped(first)),
            IIsPatternOperation { Pattern: IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation } or IIsTypeOperation { IsNegated: false }
                => operation,
            _ => null,
        };

    private static IOperation? Fallback(IOperation operation)
        => operation switch {
            IConditionalOperation { Type: not null, WhenFalse: { } fallback } => Stripped(fallback),
            ICoalesceOperation { WhenNull: var fallback } => Stripped(fallback),
            _ => null,
        };

    private static bool Reads(IOperation left, IOperation right)
        => Same(Variable(left), Variable(right))
        || (left is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
            && right is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance });
}

public sealed class ThrowingFactoryRule() : RuleSource(Descriptors.s_throwingFactory) {
    private const string Hooked = $"caller data inside `{Generated.Hook}`";

    private const string Assign = "assign `validationError` and return";

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Generated generated = host.Table(static held => new Generated(held));
        Raisers raisers = host.Table(static held => new Raisers(held));
        bool lifting = host.Table(static held => new LanguageExtTypes(held)).Fin is not null;
        bool Throwing(IMethodSymbol method)
            => generated.Factory(method) && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType)
            && method.ContainingType.GetMembers(Generated.Hook).OfType<IMethodSymbol>().Any(hook => generated.ValidationHook(hook.PartialImplementationPart ?? hook) is not null);
        string Returned(IMethodSymbol method) => lifting ? $"return `Fin<{method.ContainingType.Name}>` through `Validate`" : "return the error `Validate` gives";
        (string Call, string Data, string Remedy)? Found(IOperation operation, ISymbol container)
            => (operation, generated.ValidationHook(container) is not null) switch {
                (IThrowOperation, true) => ("throw", Hooked, Assign),
                (IInvocationOperation { TargetMethod: var method }, true) when raisers.Raises(method) || Throwing(method) => (Label(method), Hooked, Assign),
                (IConversionOperation { OperatorMethod: { Name: WellKnownMemberNames.ExplicitConversionName, ContainingType: var owner } method }, true)
                    when SymbolEqualityComparer.Default.Equals(method.ReturnType, owner) && generated.Emitted(method)
                        && (generated.ValueObject(owner) is not null || generated.SmartEnum(owner))
                    => ($"({owner.Name})", Hooked, Assign),
                (_, true) => null,
                _ when Member(Enclosing(container)) is IFieldSymbol { IsStatic: true } or IPropertySymbol { IsStatic: true }
                    or IMethodSymbol { MethodKind: MethodKind.StaticConstructor }
                    => null,
                (IInvocationOperation { TargetMethod: var method } call, _) when Throwing(method)
                    && call.Arguments.SelectMany(static argument => argument.Value.DescendantsAndSelf()).Select(Variable)
                        .FirstOrDefault(static held => held is not (null or ILocalSymbol { HasConstantValue: true })) is { } read
                    => (Label(method), $"`{read.Name}` from the caller", Returned(method)),
                (IMethodReferenceOperation { Method: var method } group, _) when Throwing(method) => (Label(method), $"`{Passed(group)}` from the caller", Returned(method)),
                _ => null,
            };
        return [
            new Rule.Operation([OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) => {
                if (Found(operation, analysis.ContainingSymbol) is (var call, var data, var remedy))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_throwingFactory, operation.Syntax.GetLocation(), call, data, remedy));
            }),
        ];
    }

    private static string Passed(IMethodReferenceOperation group)
        => (Consumer(group) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation call }
            && Receiver(call) is { } receiver
            ? receiver.Syntax
            : group.Syntax).ToString();

    // --- [TABLES]

    private sealed class Raisers(Host host) {
        private readonly ImmutableArray<IMethodSymbol> _guards = [
            .. new[] { typeof(ArgumentException), typeof(ArgumentNullException), typeof(ArgumentOutOfRangeException), typeof(ObjectDisposedException) }
                .Select(host.Type).OfType<INamedTypeSymbol>().SelectMany(static owner => owner.GetMembers().OfType<IMethodSymbol>())
                .Where(static method => method is { IsStatic: true, ReturnsVoid: true } && method.Name.StartsWith("ThrowIf", StringComparison.Ordinal)),
        ];
        private readonly INamedTypeSymbol? _ending = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnAttribute");
        private readonly ImmutableArray<ISymbol> _lookups = host.Table(static held => new Generated(held)).Gets;
        private readonly ImmutableArray<ISymbol> _parses = host.Members(
            "M:System.IParsable`1.Parse(System.String,System.IFormatProvider)", "M:System.ISpanParsable`1.Parse(System.ReadOnlySpan{System.Char},System.IFormatProvider)");

        internal bool Raises(IMethodSymbol method)
            => Marked(method, _ending) is not null
            || Among(method, _guards)
            || Fulfills(method, contract => Among(contract, _lookups))
            || (method.IsStatic && method.Name is nameof(int.Parse) or nameof(DateTime.ParseExact)
                    && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType)
                && method.ContainingType.GetMembers().OfType<IMethodSymbol>()
                    .Any(parse => Fulfills(parse, contract => Among(contract, _parses))));
    }
}

public sealed class OneSidedBoundRule() : RuleSource(Descriptors.s_oneSidedBound) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Generated generated = host.Table(static held => new Generated(held));
        Infinities infinities = host.Table(static held => new Infinities(held));
        return [
            new Rule.Body(block => {
                if (generated.ValidationHook(block.OwningSymbol) is { Parameters: [var error, .. var inputs] } && infinities.Floating is { } floating) {
                    ImmutableArray<IOperation> operations = [.. block.OperationBlocks.SelectMany(static body => body.DescendantsAndSelf())];
                    ImmutableArray<ISymbol> switches = [.. operations.Where(static held => held.Type?.SpecialType is SpecialType.System_Boolean)
                        .GroupBy(Variable, SymbolEqualityComparer.Default)
                        .Where(static group => group.Key is not null && group.Skip(1).Any() && !group.Any(Written))
                        .Select(static group => group.Key!)];
                    foreach (IParameterSymbol bounded in inputs.Where(input => input.Type.AllInterfaces.Any(face => Same(face, floating))
                        && !operations.Any(held => Refers(held, input) && Written(held))
                        && operations.Any(held => Bounded(held, input))
                        && new[] { double.NegativeInfinity, double.PositiveInfinity }.Any(infinity => block.OperationBlocks
                            .Any(body => new Probe(error, input, infinity, infinities).Accepts(body, switches, block.CancellationToken)))))
                        block.ReportDiagnostic(Diagnostic.Create(
                            Descriptors.s_oneSidedBound, bounded.Locations.FirstOrDefault(), bounded.Name, bounded.Type.ToDisplayString(s_shown)));
                }
            }),
        ];
    }

    // --- [VALUES]

    private static bool Refers(IOperation operation, IParameterSymbol parameter) => Stripped(operation) is IParameterReferenceOperation read && Same(read.Parameter, parameter);

    private static double? Constant(IOperation operation)
        => Stripped(operation).ConstantValue.Value is IConvertible value and not (string or bool or char) ? value.ToDouble(CultureInfo.InvariantCulture) : null;

    private static IEnumerable<IOperation?> Choices(bool? condition, IOperation whenTrue, IOperation? otherwise)
        => condition switch {
            true => [whenTrue],
            false => [otherwise],
            null => [whenTrue, otherwise],
        };

    private static bool Bounded(IOperation operation, IParameterSymbol input)
        => operation switch {
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual
                or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual
            } binary
                => Refers(binary.LeftOperand, input) || Refers(binary.RightOperand, input),
            IIsPatternOperation test when Refers(test.Value, input) => test.Pattern.DescendantsAndSelf().Any(static pattern => pattern is IRelationalPatternOperation),
            ISwitchExpressionOperation test when Refers(test.Value, input)
                => test.Arms.Any(static arm => arm.Pattern.DescendantsAndSelf().Any(static pattern => pattern is IRelationalPatternOperation)),
            _ => false,
        };

    // --- [MODELS]

    private sealed record Infinities(Host Host) {
        private static readonly ImmutableArray<(string Id, Func<double, bool> Holds)> s_tests = [
            ("M:System.Numerics.INumberBase`1.IsFinite(`0)", static value => !double.IsInfinity(value) && !double.IsNaN(value)),
            ("M:System.Numerics.INumberBase`1.IsNormal(`0)", static value => !double.IsInfinity(value) && !double.IsNaN(value) && value is not 0d),
            ("M:System.Numerics.INumberBase`1.IsNaN(`0)", double.IsNaN),
            ("M:System.Numerics.INumberBase`1.IsInfinity(`0)", double.IsInfinity),
            ("M:System.Numerics.INumberBase`1.IsPositiveInfinity(`0)", double.IsPositiveInfinity),
            ("M:System.Numerics.INumberBase`1.IsNegativeInfinity(`0)", double.IsNegativeInfinity),
        ];

        internal INamedTypeSymbol? Floating { get; } = Host.Type("T:System.Numerics.IFloatingPointIeee754`1");

        internal ImmutableArray<(ISymbol Test, Func<double, bool> Holds)> Tests { get; } = [.. from row in s_tests from test in Host.Members(row.Id) select (test, row.Holds)];
    }

    private sealed record Probe(IParameterSymbol Error, IParameterSymbol Input, double Infinity, Infinities Infinities) {
        private ImmutableDictionary<ISymbol, bool> Known { get; init; } = ImmutableDictionary.Create<ISymbol, bool>(SymbolEqualityComparer.Default);
        private ImmutableDictionary<ISymbol, double> Values { get; init; } = ImmutableDictionary.Create<ISymbol, double>(SymbolEqualityComparer.Default).Add(Input, Infinity);

        internal bool Accepts(IOperation body, ImmutableArray<ISymbol> switches, CancellationToken token) {
            token.ThrowIfCancellationRequested();
            return Paths(body, (Accepted: true, Returned: false)).Any(static path => path.Accepted is true)
                && (switches is not [var flag, .. var rest]
                    || (this with { Known = Known.Add(flag, value: true) }).Accepts(body, rest, token)
                    || (this with { Known = Known.Add(flag, value: false) }).Accepts(body, rest, token));
        }

        private IEnumerable<(bool? Accepted, bool Returned)> Paths(IOperation? operation, (bool? Accepted, bool Returned) path)
            => (operation, path.Returned) switch {
                (null or IAnonymousFunctionOperation or ILocalFunctionOperation, _) or (_, true) => [path],
                (IMethodBodyBaseOperation { BlockBody: { } body }, _) => Paths(body, path),
                (IMethodBodyBaseOperation { ExpressionBody: { } body }, _) => Paths(body, path),
                (IBlockOperation body, _) => body.Operations.Aggregate(ImmutableArray.Create(path), (paths, step) => [.. paths.SelectMany(held => Paths(step, held)).Distinct()]),
                (IExpressionStatementOperation statement, _) => Paths(statement.Operation, path),
                (IConditionalOperation { Type: null } branch, _) => Choices(Condition(branch.Condition), branch.WhenTrue, branch.WhenFalse).SelectMany(step => Paths(step, path)),
                (ISimpleAssignmentOperation { Target: var target, Value: var value }, _) when Refers(target, Error) => Assigned(value).Select(static result => (result, false)),
                (IReturnOperation, _) => [(path.Accepted, true)],
                (IThrowOperation, _) => [],
                ( { } held, _) when held.DescendantsAndSelf().Any(item => item is IReturnOperation or IThrowOperation || (Refers(item, Error) && Written(item))) => [(null, false)],
                _ => [path],
            };

        private bool? Condition(IOperation operation)
            => Stripped(operation) switch {
                { ConstantValue.Value: bool known } => known,
                var read when Variable(read) is { } variable && Known.TryGetValue(variable, out bool set) => set,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var test } => !Condition(test),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And, OperatorMethod: null } both
                    => Joined([.. Conjuncts(both)]),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.Or, OperatorMethod: null } either
                    => Condition(either.LeftOperand) | Condition(either.RightOperand),
                IBinaryOperation binary => Numeric.Compare(binary.OperatorKind, Number(binary.LeftOperand), Number(binary.RightOperand)),
                IIsPatternOperation { Value: var value, Pattern: var pattern } => Numeric.Pattern(pattern, Number(value), Constant),
                IInvocationOperation { Arguments: [{ Value: var value }], TargetMethod: var method } when Held(value) is { } held
                    && Infinities.Tests.FirstOrDefault(row => Fulfills(method, contract => Same(contract, row.Test))) is { Holds: { } holds }
                    => holds(held),
                _ => null,
            };

        private IEnumerable<bool?> Assigned(IOperation operation)
            => Stripped(operation) switch {
                IConditionalOperation branch => Choices(Condition(branch.Condition), branch.WhenTrue, branch.WhenFalse).OfType<IOperation>().SelectMany(Assigned),
                ISwitchExpressionOperation dispatched => Dispatched(dispatched, Number(dispatched.Value)),
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => [true],
                IObjectCreationOperation => [false],
                IThrowOperation => [],
                _ => [null],
            };

        private IEnumerable<bool?> Dispatched(ISwitchExpressionOperation switched, double? value)
            => switched.Arms.Aggregate((Matches: Enumerable.Empty<bool?>(), Remaining: true), (held, arm) =>
                held.Remaining && (Numeric.Pattern(arm.Pattern, value, Constant) & (arm.Guard is null ? true : Condition(arm.Guard))) is var match && match is not false
                    ? (held.Matches.Concat(Assigned(arm.Value)), match is null)
                    : held).Matches;

        private double? Number(IOperation operation) => Held(operation) ?? Constant(operation);

        private double? Held(IOperation operation)
            => Stripped(operation) is IParameterReferenceOperation { Parameter: var parameter } && Values.TryGetValue(parameter, out double value) ? value : null;

        private static IEnumerable<IOperation> Conjuncts(IOperation operation)
            => Stripped(operation) is IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And, OperatorMethod: null } both
                ? Conjuncts(both.LeftOperand).Concat(Conjuncts(both.RightOperand))
                : [operation];

        private bool? Joined(ImmutableArray<IOperation> conjuncts)
            => conjuncts.Select(Forced).OfType<(IParameterSymbol Parameter, double Value)>().ToImmutableArray() switch {
                [] => conjuncts.Aggregate((bool?)true, (all, conjunct) => all & Condition(conjunct)),
                var forced => (this with { Values = Values.SetItems(forced.Select(static pair => new KeyValuePair<ISymbol, double>(pair.Parameter, pair.Value))) })
                    .Joined(conjuncts),
            };

        private (IParameterSymbol Parameter, double Value)? Forced(IOperation operation)
            => Stripped(operation) is IBinaryOperation { OperatorMethod: null } binary
                && (Stripped(binary.LeftOperand), Stripped(binary.RightOperand)) is var (left, right)
                ? (binary.OperatorKind, Number(left), Number(right), left, right) switch {
                    (BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.Equals, double.PositiveInfinity, null, _, IParameterReferenceOperation { Parameter: var held })
                        => (held, double.PositiveInfinity),
                    (BinaryOperatorKind.GreaterThanOrEqual or BinaryOperatorKind.Equals, double.NegativeInfinity, null, _, IParameterReferenceOperation { Parameter: var held })
                        => (held, double.NegativeInfinity),
                    (BinaryOperatorKind.GreaterThanOrEqual or BinaryOperatorKind.Equals, null, double.PositiveInfinity, IParameterReferenceOperation { Parameter: var held }, _)
                        => (held, double.PositiveInfinity),
                    (BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.Equals, null, double.NegativeInfinity, IParameterReferenceOperation { Parameter: var held }, _)
                        => (held, double.NegativeInfinity),
                    _ => null,
                }
                : null;
    }
}

public sealed class EnumScanRule() : RuleSource(Descriptors.s_enumScan) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Generated generated = host.Table(static held => new Generated(held));
        Scans scans = host.Table(static held => new Scans(held, held.Table(static package => new LanguageExtTypes(package))));
        bool Listed(IPropertySymbol property) => property.IsStatic && Fulfilled(property).Any(contract => Among(contract, generated.Listings));
        IPropertyReferenceOperation? Items(IOperation source)
            => Stripped(source) switch {
                IPropertyReferenceOperation { Property: var property } listing when Listed(property) => listing,
                IInvocationOperation { TargetMethod: var method, Arguments: [{ Value: var input }] } when Among(method, scans.Sequences)
                    && Stripped(input) is IPropertyReferenceOperation { Property: var property } listing && Listed(property) => listing,
                _ => null,
            };
        bool ReadsKey(IOperation read, IParameterSymbol item, ITypeSymbol owner)
            => Stripped(read) switch {
                IMemberReferenceOperation { Instance: { } instance, Member: var member } => Same(Variable(Stripped(instance)), item) && generated.KeyMember(owner, member),
                IInvocationOperation { Instance: { } instance, TargetMethod: var method } when Among(method, generated.Keys)
                    && owner is INamedTypeSymbol named && named.FindImplementationForInterfaceMember(method) is IMethodSymbol implementation && generated.Emitted(implementation)
                    => Same(Variable(Stripped(instance is IConversionOperation { Conversion.IsReference: true, Operand: var operand } ? operand : instance)), item),
                _ => false,
            };
        bool Keyed(IOperation read, IOperation value, IParameterSymbol item, ITypeSymbol owner, StringComparison comparison)
            => Stripped(read).Type is { } type && ReadsKey(read, item, owner)
            && Stripped(value) is { } probe && SymbolEqualityComparer.Default.Equals(probe.Type, type)
            && (probe.ConstantValue.HasValue || (probe is ILocalReferenceOperation { Local.RefKind: RefKind.None }
                or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
                or IFieldReferenceOperation { Field.IsReadOnly: true, Instance: null or IInstanceReferenceOperation } && !Same(Variable(probe), item)))
            && (type.SpecialType, Marked(owner, generated.KeyComparer)?.AttributeClass) switch {
                (SpecialType.System_String, null) => comparison is StringComparison.OrdinalIgnoreCase,
                (SpecialType.System_String, { TypeArguments: [var comparer, _] }) when Same(comparer, generated.OrdinalAccessor) => comparison is StringComparison.Ordinal,
                (SpecialType.System_String, { TypeArguments: [var comparer, _] }) when Same(comparer, generated.OrdinalIgnoreCaseAccessor)
                    => comparison is StringComparison.OrdinalIgnoreCase,
                (_, null) => type.TypeKind is TypeKind.Enum || type.SpecialType is SpecialType.System_Boolean or SpecialType.System_Char
                    or SpecialType.System_Byte or SpecialType.System_SByte or SpecialType.System_Int16 or SpecialType.System_UInt16
                    or SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Int64 or SpecialType.System_UInt64,
                _ => false,
            };
        (IOperation Left, IOperation Right, StringComparison Comparison)? Compared(IOperation? body)
            => body is IInvocationOperation call
                ? (call, call.Arguments.Sort(static (first, second) => Nullable.Compare(first.Parameter?.Ordinal, second.Parameter?.Ordinal))) switch {
                    ( { Instance: { } read, TargetMethod: var method }, [var right, { Value.ConstantValue.Value: int kind }]) when Among(method, scans.StringEquals)
                        => (read, right.Value, (StringComparison)kind),
                    ( { Instance: null, TargetMethod: var method }, [var left, var right, { Value.ConstantValue.Value: int kind }]) when Among(method, scans.StringEquals)
                        => (left.Value, right.Value, (StringComparison)kind),
                    ( { Instance: IPropertyReferenceOperation { Property: var comparer }, TargetMethod: var method }, [var left, var right])
                        when Among(method, scans.ComparerEquals) && Among(comparer, scans.Ordinal) => (left.Value, right.Value, StringComparison.Ordinal),
                    ( { Instance: IPropertyReferenceOperation { Property: var comparer }, TargetMethod: var method }, [var left, var right])
                        when Among(method, scans.ComparerEquals) && Among(comparer, scans.OrdinalIgnoreCase) => (left.Value, right.Value, StringComparison.OrdinalIgnoreCase),
                    ( { Instance: { } read, TargetMethod: var method }, [var probe]) when Fulfills(method, held => Among(held, scans.OrdinaryEquals))
                        => (read, probe.Value, StringComparison.Ordinal),
                    ( { Instance: null, TargetMethod: var method }, [var left, var right]) when Fulfills(method, held => Among(held, scans.OrdinaryEquals))
                        => (left.Value, right.Value, StringComparison.Ordinal),
                    _ => null,
                }
                : body switch {
                    IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, LeftOperand: var left, RightOperand: var right } => (left, right, StringComparison.Ordinal),
                    IIsPatternOperation { Value: var read, Pattern: IConstantPatternOperation { Value: var probe } } => (read, probe, StringComparison.Ordinal),
                    _ => null,
                };
        ImmutableArray<Edit> Lookup(IInvocationOperation call, IPropertyReferenceOperation listing, IOperation key)
            => (Among(call.TargetMethod, scans.Required), listing.Syntax, listing.Property.ContainingType) switch {
                (true, MemberAccessExpressionSyntax, var owner) when Scans.Lookup(owner, generated.Gets) is { } get => [Edits.Replace(call.Syntax, $"{owner}.{get}({key})")],
                (true, _, var owner) when Scans.Lookup(owner, generated.Gets) is { } get => [Edits.Replace(call.Syntax, $"{get}({key})")],
                (false, MemberAccessExpressionSyntax, var owner) when Among(call.TargetMethod, scans.Present) && Scans.Lookup(owner, generated.TryGets) is { } find
                    => [Edits.Replace(call.Syntax, $"{owner}.{find}({key}, out _)")],
                (false, _, var owner) when Among(call.TargetMethod, scans.Present) && Scans.Lookup(owner, generated.TryGets) is { } find
                    => [Edits.Replace(call.Syntax, $"{find}({key}, out _)")],
                _ => [],
            };
        return [
            new Rule.Call([.. scans.Required, .. scans.Present, .. scans.Optional], (operation, analysis) => {
                if (operation is IInvocationOperation call && !Quoted(call, host) && Receiver(call) is { } receiver
                    && (Stripped(receiver) is IInvocationOperation { TargetMethod: var filter } filtered && Among(filter, scans.Filters)
                        ? Parameterless(call) && Receiver(filtered) is { } input ? (Source: input, Predicate: Predicate(filtered, input)) : default
                        : (Source: receiver, Predicate: Predicate(call, receiver))) is ({ } source, { } predicate)
                    && Items(source) is { } listing
                    && Lambda(predicate.Value) is { Symbol.Parameters: [var item] } function && Compared(Sole(function.Body)) is (var left, var right, var comparison)
                    && (Keyed(left, right, item, listing.Property.ContainingType, comparison) ? right
                        : Keyed(right, left, item, listing.Property.ContainingType, comparison) ? left
                        : null) is { } key)
                    analysis.ReportDiagnostic(Descriptors.s_enumScan.With(
                        call.Syntax.GetLocation(), call.SemanticModel!, Lookup(call, listing, key), analysis.CancellationToken,
                        call.TargetMethod.Name, listing.Property.ContainingType.Name));
            }),
        ];
    }

    private static IArgumentOperation? Predicate(IInvocationOperation call, IOperation source)
        => call.Arguments switch {
            [var only] when only.Value != source => only,
            [var first, var second] when first.Value == source => second,
            [var first, var second] when second.Value == source => first,
            _ => null,
        };

    // --- [TABLES]

    private sealed class Scans(Host host, LanguageExtTypes package) {
        internal ImmutableArray<IMethodSymbol> Required { get; } = Searched(host, nameof(Enumerable.First), nameof(Enumerable.Single));

        internal ImmutableArray<IMethodSymbol> Present { get; } = [.. Searched(host, nameof(Enumerable.Any)), .. package.Methods("Exists")];

        internal ImmutableArray<IMethodSymbol> Optional { get; } = [.. Searched(host, nameof(Enumerable.FirstOrDefault), nameof(Enumerable.SingleOrDefault)),
            .. package.Methods("Find")];

        internal ImmutableArray<IMethodSymbol> Filters { get; } = Members(host.Type(typeof(Enumerable)), nameof(Enumerable.Where));

        internal ImmutableArray<IMethodSymbol> Sequences { get; } = Members(package.Prelude, "toSeq");

        internal ImmutableArray<ISymbol> StringEquals { get; } = host.Members(
            "M:System.String.Equals(System.String,System.StringComparison)", "M:System.String.Equals(System.String,System.String,System.StringComparison)");

        internal ImmutableArray<ISymbol> OrdinaryEquals { get; } = host.Members(
            "M:System.Object.Equals(System.Object)", "M:System.Object.Equals(System.Object,System.Object)", "M:System.IEquatable`1.Equals(`0)",
            "M:System.String.Equals(System.String,System.String)");

        internal ImmutableArray<ISymbol> ComparerEquals { get; } = host.Members("M:System.StringComparer.Equals(System.String,System.String)");

        internal ImmutableArray<ISymbol> Ordinal { get; } = host.Members("P:System.StringComparer.Ordinal");

        internal ImmutableArray<ISymbol> OrdinalIgnoreCase { get; } = host.Members("P:System.StringComparer.OrdinalIgnoreCase");

        internal static IMethodSymbol? Lookup(INamedTypeSymbol owner, ImmutableArray<ISymbol> contracts)
            => owner.GetMembers().OfType<IMethodSymbol>().FirstOrDefault(method => method.IsStatic && Fulfills(method, contract => Among(contract, contracts)));

        private static ImmutableArray<IMethodSymbol> Searched(Host host, params ImmutableArray<string> names)
            => [.. Members(host.Type(typeof(Enumerable)), names), .. Members(host.Type(typeof(ImmutableArrayExtensions)), names)];
    }
}

public sealed class SpanKeyLookupRule() : RuleSource(Descriptors.s_spanKeyLookup) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Generated generated = host.Table(static held => new Generated(held));
        Spans spans = host.Table(static held => new Spans(held));
        return [
            new Rule.Call([.. generated.Gets, .. generated.TryGets, .. generated.Validates], (operation, analysis) => {
                if (operation is IInvocationOperation {
                        Syntax: InvocationExpressionSyntax syntax, SemanticModel: { } model,
                        TargetMethod: { IsStatic: true, IsGenericMethod: false, ContainingType: var owner,
                            Parameters: [{ Type.SpecialType: SpecialType.System_String }, ..] } method,
                    } call
                    && Argument(call, 0) is IInvocationOperation {
                        Instance: { Syntax: ExpressionSyntax span, Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } },
                        TargetMethod: var materialize,
                    } copy
                    && Among(materialize, spans.Texts) && generated.SmartEnum(owner) && generated.Emitted(method) && spans.Shared(owner)
                    && model.GetSpeculativeSymbolInfo(syntax.SpanStart, syntax.ReplaceNode(copy.Syntax, span), SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol {
                        ContainingType: var target, Parameters: [{ Type: INamedTypeSymbol { TypeArguments: [{ SpecialType: SpecialType.System_Char }] } key }, ..],
                    } candidate
                    && Same(target, owner) && Same(key, spans.ReadOnlySpan) && generated.Emitted(candidate) && !Quoted(call, host)
                    && SymbolEqualityComparer.Default.Equals(method.ReturnType, candidate.ReturnType)
                    && method.Parameters.Length == candidate.Parameters.Length
                    && method.Parameters.Skip(1).Zip(candidate.Parameters.Skip(1), static (before, after) =>
                        before.RefKind == after.RefKind && SymbolEqualityComparer.Default.Equals(before.Type, after.Type)).All(static same => same))
                    analysis.ReportDiagnostic(Descriptors.s_spanKeyLookup.With(copy.Syntax.GetLocation(), model, [
                        Edits.Replace(syntax, $"{syntax.Expression}{syntax.ArgumentList}") with { Rebound = [candidate, .. candidate.Parameters] },
                        Edits.Replace(copy.Syntax, $"{span}"),
                    ], analysis.CancellationToken, Label(method)));
            }),
        ];
    }

    // --- [TABLES]

    private sealed class Spans(Host host) {
        private readonly Generated _generated = host.Table(static held => new Generated(held));

        internal INamedTypeSymbol? ReadOnlySpan { get; } = host.Type("T:System.ReadOnlySpan`1");

        internal ImmutableArray<ISymbol> Texts { get; } = host.Members("M:System.ReadOnlySpan`1.ToString", "M:System.Span`1.ToString");

        internal bool Shared(INamedTypeSymbol owner)
            => Marked(owner, _generated.KeyComparer) switch {
                null => true,
                { AttributeClass.TypeArguments: [INamedTypeSymbol { ContainingType: var enclosing }, _] } => Same(enclosing, _generated.Accessors),
                _ => false,
            };
    }
}
