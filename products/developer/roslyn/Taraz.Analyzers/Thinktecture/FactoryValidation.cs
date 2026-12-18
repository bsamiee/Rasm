using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.CSharp;
using Taraz.Analyzers.LanguageExt;

namespace Taraz.Analyzers.Thinktecture;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ThrowingFactoryRule() : CompilationStartAnalyzer(Descriptors.ThrowingFactory) {
    private const string Hooked = $"caller data inside `{ThinktectureSymbols.Hook}`";

    private const string Assign = "assign `validationError` and return";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        Raisers raisers = host.Table(static held => new Raisers(held));
        bool lifting = host.Table(static held => new LanguageExtSymbols(held)).Fin is not null;
        bool Throwing(IMethodSymbol method)
            => generated.Factory(method) && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType)
            && method.ContainingType.GetMembers(ThinktectureSymbols.Hook).OfType<IMethodSymbol>().Any(hook => generated.ValidationHook(hook.PartialImplementationPart ?? hook) is not null);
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
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) => {
                if (Found(operation, analysis.ContainingSymbol) is (var call, var data, var remedy))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ThrowingFactory, operation.Syntax.GetLocation(), call, data, remedy));
            }),
        ];
    }

    private static string Passed(IMethodReferenceOperation group)
        => (Consumer(group) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation call }
            && Receiver(call) is { } receiver
            ? receiver.Syntax
            : group.Syntax).ToString();

    // --- [TABLES]

    private sealed class Raisers(CompilationStart host) {
        private readonly ImmutableArray<IMethodSymbol> _guards = [
            .. new[] { typeof(ArgumentException), typeof(ArgumentNullException), typeof(ArgumentOutOfRangeException), typeof(ObjectDisposedException) }
                .Select(host.Type).OfType<INamedTypeSymbol>().SelectMany(static owner => owner.GetMembers().OfType<IMethodSymbol>())
                .Where(static method => method is { IsStatic: true, ReturnsVoid: true } && method.Name.StartsWith("ThrowIf", StringComparison.Ordinal)),
        ];
        private readonly INamedTypeSymbol? _ending = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnAttribute");
        private readonly ImmutableArray<ISymbol> _lookups = host.Table(static held => new ThinktectureSymbols(held)).Gets;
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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OneSidedBoundRule() : CompilationStartAnalyzer(Descriptors.OneSidedBound) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        Infinities infinities = host.Table(static held => new Infinities(held));
        return [
            new AnalyzerAction.OperationBlock(block => {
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
                            Descriptors.OneSidedBound, bounded.Locations.FirstOrDefault(), bounded.Name, bounded.Type.ToDisplayString(s_shown)));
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

    private sealed record Infinities(CompilationStart Host) {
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
