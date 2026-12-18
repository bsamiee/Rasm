using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Globalization;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp.Thinktecture;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ThrowingFactoryRule() : CompilationStartAnalyzer(Descriptors.ThrowingFactory) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        Raisers raisers = host.Table(static held => new Raisers(held));
        bool lifting = host.Table(static held => new LanguageExtSymbols(held)).Fin is not null;
        (string Call, string Data, string Remedy)? Found(IOperation operation, OperationAnalysisContext analysis)
            => generated.ValidationHook(analysis.ContainingSymbol) is not null
                ? raisers.Raises(operation) is { } call
                    ? (call, $"caller data inside `{ThinktectureSymbols.Hook}`", "assign `validationError` and return")
                    : null
                : raisers.Factory(operation) is (var factory, var owner, var given)
                    && AssociatedMember(EnclosingMember(analysis.ContainingSymbol)) is not (IFieldSymbol { IsStatic: true } or IPropertySymbol { IsStatic: true }
                        or IMethodSymbol { MethodKind: MethodKind.StaticConstructor })
                    && Runtime(operation, given, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } data
                    ? (factory, $"runtime value `{data}`", lifting ? $"return `Fin<{owner.Name}>` through `Validate`" : "return the error `Validate` gives")
                    : null;
        return !generated.Present ? [] : [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) => {
                if (Found(operation, analysis) is (var call, var data, var remedy))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ThrowingFactory, operation.Syntax.GetLocation(), call, data, remedy));
            }),
        ];
    }

    // --- [VALUES]

    private static SyntaxNode? Runtime(IOperation operation, IEnumerable<IOperation> given, DataFlow flow)
        => operation is IMethodReferenceOperation
            ? Listed(operation) ? null : (Fed(operation) ?? operation).Syntax
            : TraverseBreadthFirst(given, held => flow.ReachingDefinitions(held).SelectMany(origin => origin == held ? Sources(held) : [origin]))
                .OfType<IParameterReferenceOperation>().FirstOrDefault(read => flow.ReachingDefinitions(read).Contains(read)
                    && (FirstAncestor<IAnonymousFunctionOperation>(read, held => IsSame(held.Symbol, read.Parameter.ContainingSymbol)) is not { } callback || !Listed(callback)))?.Syntax;

    private static IEnumerable<IOperation> Sources(IOperation origin)
        => origin switch { { ConstantValue.HasValue: true } or IAnonymousFunctionOperation => [],
            IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out, Parent: { } call } => call.ChildOperations.Where(part => part != origin),
            IForEachLoopOperation loop => [loop.Collection],
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => [loop.Collection],
            IConditionalAccessInstanceOperation when FirstAncestor<IConditionalAccessOperation>(origin, static _ => true) is { } access => [access.Operation],
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput }
                => Iterate(origin.Parent, static held => held.Parent).Select(static held => held is IIsPatternOperation test ? test.Value : SwitchArms(held)?.Subject)
                    .OfType<IOperation>().Take(1),
            _ => origin.ChildOperations,
        };

    private static bool Listed(IOperation callback) => Fed(callback) is { } source && source.DescendantsAndSelf().All(static held => held.ConstantValue.HasValue || held.ChildOperations.Any());

    private static IOperation? Fed(IOperation callback)
        => ExplicitParent(callback) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation call } argument
            && Receiver(call) is { } receiver && receiver != argument.Value
            ? receiver : null;

    // --- [TABLES]

    internal sealed class Raisers(CompilationStart host) {
        private readonly ThinktectureSymbols _generated = host.Table(static held => new ThinktectureSymbols(held));
        private readonly INamedTypeSymbol? _ending = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnAttribute");
        private readonly INamedTypeSymbol? _reference = host.Type(typeof(ReferenceAssemblyAttribute));
        private readonly ImmutableArray<ISymbol> _refusals = host.Members(
            "O:System.ArgumentException.ThrowIfNullOrEmpty", "O:System.ArgumentException.ThrowIfNullOrWhiteSpace", "O:System.ArgumentNullException.ThrowIfNull",
            "O:System.ArgumentOutOfRangeException.ThrowIfZero", "O:System.ArgumentOutOfRangeException.ThrowIfNegative",
            "O:System.ArgumentOutOfRangeException.ThrowIfNegativeOrZero", "O:System.ArgumentOutOfRangeException.ThrowIfEqual",
            "O:System.ArgumentOutOfRangeException.ThrowIfNotEqual", "O:System.ArgumentOutOfRangeException.ThrowIfGreaterThan",
            "O:System.ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual", "O:System.ArgumentOutOfRangeException.ThrowIfLessThan",
            "O:System.ArgumentOutOfRangeException.ThrowIfLessThanOrEqual", "O:System.ObjectDisposedException.ThrowIf",
            "O:System.Char.Parse", "O:System.DateTime.ParseExact", "O:System.DateTimeOffset.ParseExact", "O:System.DateOnly.ParseExact",
            "O:System.TimeOnly.ParseExact", "O:System.TimeSpan.ParseExact", "O:System.Guid.ParseExact");
        private readonly ImmutableArray<ISymbol> _parses = host.Members(
            "M:System.IParsable`1.Parse(System.String,System.IFormatProvider)", "M:System.ISpanParsable`1.Parse(System.ReadOnlySpan{System.Char},System.IFormatProvider)");
        private readonly ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<string>> _parsers = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentDictionary<INamedTypeSymbol, bool> _validated = new(SymbolEqualityComparer.Default);

        internal string? Raises(IOperation operation)
            => operation switch {
                IThrowOperation => "throw",
                IInvocationOperation { TargetMethod: var method } when Refuses(method) => DisplayName(method),
                IConversionOperation { OperatorMethod: { ContainingType: var owner } method } when _generated.SmartEnum(owner) && Converts(method) => $"({owner.Name})",
                _ => Factory(operation)?.Call,
            };

        internal (string Call, INamedTypeSymbol Owner, IEnumerable<IOperation> Given)? Factory(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: var method, Arguments: var given } when Creates(method)
                    => (DisplayName(method), method.ContainingType, given.Select(static argument => argument.Value)),
                IMethodReferenceOperation { Method: var method } when Creates(method) => (DisplayName(method), method.ContainingType, []),
                IConversionOperation { OperatorMethod: { ContainingType: var owner } method, Operand: var operand }
                    when _generated.ValueObject(owner) is not null && Converts(method) && Validated(owner) => ($"({owner.Name})", owner, [operand]),
                _ => null,
            };

        private bool Refuses(IMethodSymbol method)
            => FindAttribute(method, _ending) is not null
            || IsOneOf(method, _refusals)
            || OverridesOrImplements(method, contract => IsOneOf(contract, _generated.Gets) || IsOneOf(contract, _parses))
            || (method.IsStatic && Parsers(method.ContainingType).Contains(method.Name, StringComparer.Ordinal));

        private ImmutableArray<string> Parsers(INamedTypeSymbol owner)
            => _parsers.GetOrAdd(owner, type => [
                .. type.AllInterfaces.SelectMany(static face => face.GetMembers()).Where(member => IsOneOf(member, _parses))
                    .Select(type.FindImplementationForInterfaceMember).OfType<IMethodSymbol>().Select(static parse => parse.Name),
            ]);

        private bool Creates(IMethodSymbol method) => _generated.Factory(method) && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType) && Validated(method.ContainingType);

        private bool Converts(IMethodSymbol method)
            => method.MethodKind is MethodKind.Conversion && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType) && _generated.Emitted(method);

        private bool Validated(INamedTypeSymbol owner)
            => _validated.GetOrAdd(owner.OriginalDefinition, type => IsInSource(type)
                ? GetMethods(type, ThinktectureSymbols.Hook).Any(hook => _generated.ValidationHook(hook.PartialImplementationPart ?? hook) is not null)
                : FindAttribute(type.ContainingAssembly, _reference) is not null
                    || (type.GetDocumentationCommentId() is { } id && DocumentationCommentId.GetSymbolsForDeclarationId(id, host.Whole).OfType<INamedTypeSymbol>()
                        .Any(whole => whole.ContainingAssembly.Identity.Equals(type.ContainingAssembly.Identity)
                            && GetMethods(whole, ThinktectureSymbols.Hook).Any(static hook => hook is { IsStatic: true, Parameters: [{ RefKind: RefKind.Ref }, ..] }))));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OneSidedBoundRule() : CompilationStartAnalyzer(Descriptors.OneSidedBound) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        Infinities infinities = host.Table(static held => new Infinities(held));
        return !generated.Present ? [] : [
            new AnalyzerAction.OperationBlock(block => {
                if (generated.ValidationHook(block.OwningSymbol) is { Parameters: [var error, .. var inputs] } && infinities.Floating is { } floating) {
                    ImmutableArray<IOperation> operations = [.. block.OperationBlocks.SelectMany(static body => body.DescendantsAndSelf())];
                    ImmutableArray<ISymbol> switches = [.. operations.Where(static held => held.Type?.SpecialType is SpecialType.System_Boolean)
                        .GroupBy(Variable, SymbolEqualityComparer.Default)
                        .Where(static group => group.Key is not null && group.Skip(1).Any() && !group.Any(IsWrite))
                        .Select(static group => group.Key!)];
                    foreach (IParameterSymbol bounded in inputs.Where(input => input.Type.AllInterfaces.Any(face => IsSame(face, floating))
                        && !operations.Any(held => Refers(held, input) && IsWrite(held))
                        && operations.Any(held => Bounded(held, input))
                        && new[] { double.NegativeInfinity, double.PositiveInfinity }.Any(infinity => block.OperationBlocks
                            .Any(body => new Probe(error, input, infinity, infinities).Accepts(body, switches, block.CancellationToken)))))
                        block.ReportDiagnostic(Diagnostic.Create(
                            Descriptors.OneSidedBound, bounded.Locations.FirstOrDefault(), bounded.Name, bounded.Type.ToDisplayString(s_displayFormat)));
                }
            }),
        ];
    }

    // --- [VALUES]

    private static bool Refers(IOperation operation, IParameterSymbol parameter) => SkipConversions(operation) is IParameterReferenceOperation read && IsSame(read.Parameter, parameter);

    private static double? Constant(IOperation operation)
        => SkipConversions(operation).ConstantValue.Value is IConvertible value and not (string or bool or char) ? value.ToDouble(CultureInfo.InvariantCulture) : null;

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
                or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual,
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
                ( { } held, _) when held.DescendantsAndSelf().Any(item => item is IReturnOperation or IThrowOperation || (Refers(item, Error) && IsWrite(item))) => [(null, false)],
                _ => [path],
            };

        private bool? Condition(IOperation operation)
            => SkipConversions(operation) switch {
                { ConstantValue.Value: bool known } => known,
                var read when Variable(read) is { } variable && Known.TryGetValue(variable, out bool set) => set,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var test } => !Condition(test),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And, OperatorMethod: null } both
                    => Joined([.. Conjuncts(both)]),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.Or, OperatorMethod: null } either
                    => Condition(either.LeftOperand) | Condition(either.RightOperand),
                IBinaryOperation binary => Numeric.Compare(binary.OperatorKind, Number(binary.LeftOperand), Number(binary.RightOperand)),
                IIsPatternOperation { Value: var value, Pattern: var pattern } => Matched(value, pattern),
                IInvocationOperation { Arguments: [{ Value: var value }], TargetMethod: var method } when Held(value) is { } held
                    && Infinities.Tests.FirstOrDefault(row => OverridesOrImplements(method, contract => IsSame(contract, row.Test))) is { Holds: { } holds }
                    => holds(held),
                _ => null,
            };

        private IEnumerable<bool?> Assigned(IOperation operation)
            => SkipConversions(operation) switch {
                IConditionalOperation branch => Choices(Condition(branch.Condition), branch.WhenTrue, branch.WhenFalse).OfType<IOperation>().SelectMany(Assigned),
                ISwitchExpressionOperation dispatched => Dispatched(dispatched),
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => [true],
                IObjectCreationOperation => [false],
                IThrowOperation => [],
                _ => [null],
            };

        private bool? Matched(IOperation subject, IPatternOperation pattern)
            => subject.Type?.SpecialType is SpecialType.System_Boolean
                ? Numeric.Pattern(pattern, Bit(Condition(subject)), static held => Bit(held.ConstantValue.Value as bool?))
                : Numeric.Pattern(pattern, Number(subject), Constant);

        private static double? Bit(bool? held)
            => held switch {
                true => 1d,
                false => 0d,
                null => null,
            };

        private IEnumerable<bool?> Dispatched(ISwitchExpressionOperation switched)
            => switched.Arms.Aggregate((Matches: Enumerable.Empty<bool?>(), Remaining: true), (held, arm) =>
                held.Remaining && (Matched(switched.Value, arm.Pattern) & (arm.Guard is null ? true : Condition(arm.Guard))) is var match && match is not false
                    ? (held.Matches.Concat(Assigned(arm.Value)), match is null)
                    : held).Matches;

        private double? Number(IOperation operation) => Held(operation) ?? Constant(operation);

        private double? Held(IOperation operation)
            => SkipConversions(operation) is IParameterReferenceOperation { Parameter: var parameter } && Values.TryGetValue(parameter, out double value) ? value : null;

        private static IEnumerable<IOperation> Conjuncts(IOperation operation)
            => SkipConversions(operation) is IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And, OperatorMethod: null } both
                ? Conjuncts(both.LeftOperand).Concat(Conjuncts(both.RightOperand))
                : [operation];

        private bool? Joined(ImmutableArray<IOperation> conjuncts)
            => conjuncts.Select(Forced).OfType<(IParameterSymbol Parameter, double Value)>().ToImmutableArray() switch {
                [] => conjuncts.Aggregate((bool?)true, (all, conjunct) => all & Condition(conjunct)),
                var forced => (this with { Values = Values.SetItems(forced.Select(static pair => new KeyValuePair<ISymbol, double>(pair.Parameter, pair.Value))) })
                    .Joined(conjuncts),
            };

        private (IParameterSymbol Parameter, double Value)? Forced(IOperation operation)
            => SkipConversions(operation) is IBinaryOperation { OperatorMethod: null } binary
                && (SkipConversions(binary.LeftOperand), SkipConversions(binary.RightOperand)) is var (left, right)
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
