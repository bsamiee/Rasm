using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Numerics;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Numerics;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Thinktecture;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ThrowingFactoryRule() : CompilationStartAnalyzer(Descriptors.ThrowingFactory) {
    internal sealed class Raisers(CompilationStart host) {
        private readonly ThinktectureSymbols _generated = host.Table(static start => new ThinktectureSymbols(start));
        private readonly INamedTypeSymbol? _doesNotReturn = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnAttribute");
        private readonly INamedTypeSymbol? _referenceAssembly = host.Type(typeof(ReferenceAssemblyAttribute));
        private readonly ImmutableArray<ISymbol> _throwHelpers = host.Members(
            "O:System.ArgumentException.ThrowIfNullOrEmpty", "O:System.ArgumentException.ThrowIfNullOrWhiteSpace", "O:System.ArgumentNullException.ThrowIfNull",
            "O:System.ArgumentOutOfRangeException.ThrowIfZero", "O:System.ArgumentOutOfRangeException.ThrowIfNegative",
            "O:System.ArgumentOutOfRangeException.ThrowIfNegativeOrZero", "O:System.ArgumentOutOfRangeException.ThrowIfEqual",
            "O:System.ArgumentOutOfRangeException.ThrowIfNotEqual", "O:System.ArgumentOutOfRangeException.ThrowIfGreaterThan",
            "O:System.ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual", "O:System.ArgumentOutOfRangeException.ThrowIfLessThan",
            "O:System.ArgumentOutOfRangeException.ThrowIfLessThanOrEqual", "O:System.ObjectDisposedException.ThrowIf",
            "O:System.Char.Parse", "O:System.Enum.Parse", "O:System.DateTime.ParseExact", "O:System.DateTimeOffset.ParseExact", "O:System.DateOnly.ParseExact",
            "O:System.TimeOnly.ParseExact", "O:System.TimeSpan.ParseExact", "O:System.Guid.ParseExact");
        private readonly ImmutableArray<ISymbol> _parseContracts = host.Members(
            "M:System.IParsable`1.Parse(System.String,System.IFormatProvider)", "M:System.ISpanParsable`1.Parse(System.ReadOnlySpan{System.Char},System.IFormatProvider)",
            "M:System.IUtf8SpanParsable`1.Parse(System.ReadOnlySpan{System.Byte},System.IFormatProvider)");
        private readonly ConcurrentDictionary<INamedTypeSymbol, bool> _validations = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentDictionary<INamedTypeSymbol, BigInteger?> _minimums = new(SymbolEqualityComparer.Default);
        private readonly NonnegativeValues _bounds = host.Table(static start => new NonnegativeValues(start));

        internal bool Accepts(IOperation operation, INamedTypeSymbol owner, DataFlow flow, CancellationToken token)
            => operation is IInvocationOperation { Arguments: [{ Value: var value }] } && IsInSource(owner)
            && _minimums.GetOrAdd(owner.OriginalDefinition, type => GetMethods(type, ThinktectureSymbols.ValidationHookName)
                .Select(static method => method.PartialImplementationPart).OfType<IMethodSymbol>()
                .Where(method => _generated.ValidationHook(method) is not null).ToImmutableArray() is [{ Parameters: [var error, var input] } hook]
                && DeclaredOperations.Block(host.Declaration(hook, token))?.Operations is [
                    IExpressionStatementOperation { Operation: ISimpleAssignmentOperation { Target: var target, Value: var assigned } },
                ] && IsSame(Variable(target), error) && SkipConversions(assigned) is IConditionalOperation { Condition: var condition, WhenTrue: var accepted }
                && IsNullConstant(accepted) ? _bounds.Minimum(condition, input) : null) is { } minimum
            && _bounds.IsAtLeast(flow, value, minimum);

        internal string? Raises(IOperation operation, CancellationToken token)
            => operation switch {
                IThrowOperation => "throw",
                IInvocationOperation { TargetMethod: var method } when Raises(method) => DisplayName(method),
                IConversionOperation { OperatorMethod: { ContainingType: var owner } method } when _generated.IsSmartEnum(owner) && IsKeyConversion(method) => $"({owner.Name})",
                _ => Factory(operation, token)?.Call,
            };

        private bool Raises(IMethodSymbol method)
            => FindAttribute(method, _doesNotReturn) is not null || IsOneOf(method, _throwHelpers)
            || OverridesOrImplements(method, contract => IsOneOf(contract, _generated.Gets) || IsOneOf(contract, _parseContracts))
            || (method is { Name: "Parse", IsStatic: true, Parameters: [var input, ..] }
                && _parseContracts.OfType<IMethodSymbol>().Any(contract => InAssemblyOf(method, contract.ContainingType)
                    && SymbolEqualityComparer.Default.Equals(input.Type, contract.Parameters[0].Type)
                    && method.ContainingType.AllInterfaces.Any(face => IsSame(face, contract.ContainingType))));

        internal (string Call, INamedTypeSymbol Owner, IEnumerable<IOperation> Arguments)? Factory(IOperation operation, CancellationToken token)
            => operation switch {
                IInvocationOperation { TargetMethod: var method, Arguments: var arguments } when IsThrowingFactory(method, token)
                    => (DisplayName(method), method.ContainingType, arguments.Select(static argument => argument.Value)),
                IMethodReferenceOperation { Method: var method } when IsThrowingFactory(method, token) => (DisplayName(method), method.ContainingType, []),
                IConversionOperation { OperatorMethod: { ContainingType: var owner } method, Operand: var operand }
                    when _generated.ValueObject(owner) is not null && IsKeyConversion(method) && IsValidated(owner, token) => ($"({owner.Name})", owner, [operand]),
                _ => null,
            };

        private bool IsThrowingFactory(IMethodSymbol method, CancellationToken token)
            => _generated.IsFactoryMethod(method) && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType) && IsValidated(method.ContainingType, token);

        private bool IsKeyConversion(IMethodSymbol method)
            => method.MethodKind is MethodKind.Conversion && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType) && _generated.IsGenerated(method);

        private bool IsValidated(INamedTypeSymbol owner, CancellationToken token)
            => _validations.GetOrAdd(owner.OriginalDefinition, type => IsInSource(type)
                ? GetMethods(type, ThinktectureSymbols.ValidationHookName).Any(hook => hook.PartialImplementationPart is { Parameters: [var error, ..] } implementation
                    && _generated.ValidationHook(implementation) is not null && host.Declaration(implementation, token) is { } body
                    && body.Descendants(static operation => operation is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).Any(operation => operation switch {
                        IThrowOperation => true,
                        IInvocationOperation { TargetMethod: var called } => Raises(called),
                        ISimpleAssignmentOperation { Target: var target, Value: var value } when IsSame(Variable(target), error) => !IsNullConstant(value),
                        IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out, Value: var value } => IsSame(Variable(value), error),
                        _ => false,
                    }))
                : FindAttribute(type.ContainingAssembly, _referenceAssembly) is not null
                    || (type.GetDocumentationCommentId() is { } id && DocumentationCommentId.GetSymbolsForDeclarationId(id, host.AllMetadata).OfType<INamedTypeSymbol>()
                        .Any(imported => imported.ContainingAssembly.Identity.Equals(type.ContainingAssembly.Identity)
                            && GetMethods(imported, ThinktectureSymbols.ValidationHookName).Any(static hook => hook is { IsStatic: true, Parameters: [{ RefKind: RefKind.Ref }, ..] }))));
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static start => new ThinktectureSymbols(start));
        if (generated.ValueObjectAttribute is null) return [];

        Raisers raisers = host.Table(static start => new Raisers(start));
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        ImmutableArray<ISymbol> sequenceConstructors = host.Members(
            "O:LanguageExt.Prelude.Seq", "O:LanguageExt.Prelude.List",
            "O:System.Collections.Immutable.ImmutableArray.Create", "O:System.Collections.Immutable.ImmutableList.Create",
            "O:System.Linq.Enumerable.Range", "O:System.Linq.Enumerable.Repeat", "O:System.Linq.Enumerable.Empty",
            "O:System.Array.Empty");
        string Remedy(INamedTypeSymbol owner) => package.Fin is null ? "return the error `Validate` gives" : $"return `Fin<{owner.Name}>` through `Validate`";
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Throw, OperationKind.Conversion], (operation, analysis)
                => generated.ValidationHook(analysis.ContainingSymbol) is not null
                    ? raisers.Raises(operation, analysis.CancellationToken) is { } raised ? [
                        Diagnostic.Create(Descriptors.ThrowingFactory, operation.Syntax.GetLocation(),
                            raised, $"caller data inside `{ThinktectureSymbols.ValidationHookName}`", "assign `validationError` and return"),
                    ] : []
                    : raisers.Factory(operation, analysis.CancellationToken) is (var call, var owner, var arguments)
                        && AssociatedMember(EnclosingMember(analysis.ContainingSymbol))
                            is not (IFieldSymbol { IsStatic: true } or IPropertySymbol { IsStatic: true } or IMethodSymbol { MethodKind: MethodKind.StaticConstructor })
                        && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                        && RuntimeValue(operation, arguments, flow, sequenceConstructors) is { } value && !raisers.Accepts(operation, owner, flow, analysis.CancellationToken) ? [
                        Diagnostic.Create(Descriptors.ThrowingFactory, operation.Syntax.GetLocation(), call, $"runtime value `{value}`", Remedy(owner)),
                    ] : []),
        ];
    }

    private static SyntaxNode? RuntimeValue(IOperation operation, IEnumerable<IOperation> arguments, DataFlow flow, ImmutableArray<ISymbol> sequenceConstructors)
        => operation switch {
            IMethodReferenceOperation when HasConstantInputs(operation, flow, sequenceConstructors) => null,
            IMethodReferenceOperation when DeclaredOperations.DelegateArgument(operation) is { Parent: IInvocationOperation call } argument
                && Receiver(call) is { } receiver && receiver != argument.Value => receiver.Syntax,
            IMethodReferenceOperation => operation.Syntax,
            _ => TraverseBreadthFirst(arguments, value => flow.ReachingDefinitions(value).SelectMany(origin => origin == value ? Sources(value) : [origin]))
                .OfType<IParameterReferenceOperation>().FirstOrDefault(read => flow.ReachingDefinitions(read).Contains(read)
                    && (FirstAncestor<IAnonymousFunctionOperation>(read, function => IsSame(function.Symbol, read.Parameter.ContainingSymbol)) is not { } callback
                        || !HasConstantInputs(callback, flow, sequenceConstructors)))?.Syntax,
        };

    private static IEnumerable<IOperation> Sources(IOperation origin)
        => origin switch {
            IAnonymousFunctionOperation or { ConstantValue.HasValue: true } => [],
            IConditionalOperation { WhenTrue: var whenTrue, WhenFalse: var whenFalse } => new[] { whenTrue, whenFalse }.OfType<IOperation>(),
            ISwitchExpressionOperation switched => switched.Arms.Select(static arm => arm.Value),
            IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out, Parent: { } call } => call.ChildOperations.Where(operand => operand != origin),
            IForEachLoopOperation loop => [loop.Collection],
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => [loop.Collection],
            IConditionalAccessInstanceOperation when FirstAncestor<IConditionalAccessOperation>(origin, static _ => true) is { } access => [access.Operation],
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput }
                => Iterate(origin.Parent, static ancestor => ancestor.Parent).Select(static ancestor => ancestor is IIsPatternOperation test ? test.Value : SwitchArms(ancestor)?.Subject)
                    .OfType<IOperation>().Take(1),
            _ => origin.ChildOperations,
        };

    private static bool HasConstantInputs(IOperation callback, DataFlow flow, ImmutableArray<ISymbol> sequenceConstructors)
        => DeclaredOperations.DelegateArgument(callback) is { Parent: IInvocationOperation call } argument
        && call.Arguments.Where(other => other != argument).Select(static other => other.Value).Prepend(call.Instance).OfType<IOperation>().ToImmutableArray()
            is { IsEmpty: false } inputs
        && inputs.All(input => flow.ReachingDefinitions(input) is { IsEmpty: false } origins && origins.All(origin => IsConstantSequence(origin, sequenceConstructors)));

    private static bool IsConstantSequence(IOperation operation, ImmutableArray<ISymbol> sequenceConstructors)
        => SkipConversions(operation) switch {
            { ConstantValue.HasValue: true } => true,
            ICollectionExpressionOperation collection => collection.Elements.All(element => IsConstantSequence(element, sequenceConstructors)),
            IArrayCreationOperation { Initializer: { } initializer } => initializer.ElementValues.All(element => IsConstantSequence(element, sequenceConstructors)),
            IArrayCreationOperation { Initializer: null, DimensionSizes: [{ ConstantValue.Value: 0 }] } => true,
            IArrayInitializerOperation initializer => initializer.ElementValues.All(element => IsConstantSequence(element, sequenceConstructors)),
            ISpreadOperation spread => IsConstantSequence(spread.Operand, sequenceConstructors),
            ITupleOperation tuple => tuple.Elements.All(element => IsConstantSequence(element, sequenceConstructors)),
            IInvocationOperation call when IsOneOf(call.TargetMethod, sequenceConstructors)
                => call.Arguments.All(argument => IsConstantSequence(argument.Value, sequenceConstructors)),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OneSidedBoundRule() : CompilationStartAnalyzer(Descriptors.OneSidedBound) {
    private sealed class FloatingPoint(CompilationStart host) {
        internal INamedTypeSymbol? Contract { get; } = host.Type("T:System.Numerics.IFloatingPointIeee754`1");

        internal ImmutableArray<ISymbol> AbsMethods { get; } = host.Members("M:System.Numerics.INumberBase`1.Abs(`0)", "O:System.Math.Abs", "O:System.MathF.Abs");

        internal ImmutableArray<(ISymbol Method, Func<double, bool> Test)> Tests { get; } = [
            .. from row in new (string Id, Func<double, bool> Test)[] {
                   ("M:System.Numerics.INumberBase`1.IsFinite(`0)", static value => !double.IsInfinity(value) && !double.IsNaN(value)),
                   ("M:System.Numerics.INumberBase`1.IsNormal(`0)", static value => !double.IsInfinity(value) && !double.IsNaN(value) && value is not 0d),
                   ("M:System.Numerics.INumberBase`1.IsSubnormal(`0)", static value => ((BitConverter.DoubleToInt64Bits(value) >> 52) & 0x7FFL) is 0L && value is not 0d),
                   ("M:System.Numerics.INumberBase`1.IsNaN(`0)", double.IsNaN),
                   ("M:System.Numerics.INumberBase`1.IsInfinity(`0)", double.IsInfinity),
                   ("M:System.Numerics.INumberBase`1.IsPositiveInfinity(`0)", double.IsPositiveInfinity),
                   ("M:System.Numerics.INumberBase`1.IsNegativeInfinity(`0)", double.IsNegativeInfinity),
               }
               from method in host.Members(row.Id)
               select (method, row.Test),
        ];
    }

    private sealed record Evaluation(IParameterSymbol Error, IParameterSymbol Input, double Infinity, FloatingPoint Floating, ImmutableHashSet<ISymbol> Mutated) {
        private ImmutableDictionary<ISymbol, bool> Flags { get; init; } = ImmutableDictionary.Create<ISymbol, bool>(SymbolEqualityComparer.Default);
        private ImmutableDictionary<ISymbol, double> Numbers { get; init; } = ImmutableDictionary.Create<ISymbol, double>(SymbolEqualityComparer.Default).Add(Input, Infinity);

        internal bool Accepts(IOperation body, ImmutableArray<ISymbol> flags, CancellationToken token) {
            token.ThrowIfCancellationRequested();
            return Paths(body, (Accepted: true, Returned: false)).Any(static path => path.Accepted)
                && (flags is not [var flag, .. var rest] || (this with { Flags = Flags.Add(flag, value: true) }).Accepts(body, rest, token)
                    || (this with { Flags = Flags.Add(flag, value: false) }).Accepts(body, rest, token));
        }

        // --- [PATHS]

        private IEnumerable<(bool Accepted, bool Returned)> Paths(IOperation? operation, (bool Accepted, bool Returned) path)
            => (operation, path.Returned) switch {
                (null or IAnonymousFunctionOperation or ILocalFunctionOperation, _) or (_, true) => [path],
                (IMethodBodyBaseOperation { BlockBody: { } body }, _) => Paths(body, path),
                (IMethodBodyBaseOperation { ExpressionBody: { } body }, _) => Paths(body, path),
                (IBlockOperation body, _) => body.Operations.Aggregate(
                    (State: this, States: ImmutableArray.Create(path)),
                    static (current, step) => step is IVariableDeclarationGroupOperation declarations && !declarations.DescendantsAndSelf().Any(current.State.AffectsControl)
                        ? (current.State with {
                            Flags = current.State.Flags.SetItems(
                                from declaration in declarations.Declarations
                                from declarator in declaration.Declarators
                                where declarator.Symbol.Type.SpecialType is SpecialType.System_Boolean && !current.State.Mutated.Contains(declarator.Symbol)
                                let evaluated = declarator.Initializer is { Value: var initial } ? current.State.Condition(initial) : null
                                where evaluated is not null
                                select new KeyValuePair<ISymbol, bool>(declarator.Symbol, evaluated.Value)),
                        }, current.States)
                        : (current.State, [.. current.States.SelectMany(prior => current.State.Paths(step, prior)).Distinct()])).States,
                (IExpressionStatementOperation statement, _) => Paths(statement.Operation, path),
                (IConditionalOperation { Type: null } branch, _) => Branches(branch).SelectMany(step => Paths(step, path)),
                (ISimpleAssignmentOperation { Target: var target, Value: var value }, _) when IsError(target) => Acceptances(value).Select(static accepted => (accepted, false)),
                (IReturnOperation, _) => [(path.Accepted, true)],
                (IThrowOperation, _) => [],
                (not null, _) when operation.DescendantsAndSelf().Any(AffectsControl) => [(false, false)],
                _ => [path],
            };

        private IEnumerable<bool> Acceptances(IOperation error)
            => SkipConversions(error) switch {
                IConditionalOperation branch => Branches(branch).OfType<IOperation>().SelectMany(Acceptances),
                ISwitchExpressionOperation { Value: var subject, Arms: var arms } => arms.Aggregate((Results: Enumerable.Empty<bool>(), IsOpen: true), (reached, arm) =>
                    reached.IsOpen && (Matches(subject, arm.Pattern) & (arm.Guard is null ? true : Condition(arm.Guard))) is var match && match is not false
                        ? (reached.Results.Concat(Acceptances(arm.Value)), match is null)
                        : reached).Results,
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => [true],
                IThrowOperation => [],
                _ => [false],
            };

        private IEnumerable<IOperation?> Branches(IConditionalOperation branch)
            => Condition(branch.Condition) switch {
                true => [branch.WhenTrue],
                false => [branch.WhenFalse],
                null => [branch.WhenTrue, branch.WhenFalse],
            };

        private bool AffectsControl(IOperation step) => step is IReturnOperation or IThrowOperation || (IsError(step) && IsWrite(step));

        private bool IsError(IOperation operation) => IsSame(Variable(SkipConversions(operation)), Error);

        // --- [CONDITIONS]

        private bool? Condition(IOperation operation)
            => SkipConversions(operation) switch {
                { ConstantValue.Value: bool constant } => constant,
                var read when Variable(read) is { } variable && Flags.TryGetValue(variable, out bool flag) => flag,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => !Condition(operand),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And, OperatorMethod: null } conjunction
                    => Conjunction([.. Conjuncts(conjunction)]),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.Or, OperatorMethod: null } disjunction
                    => Condition(disjunction.LeftOperand) | Condition(disjunction.RightOperand),
                IBinaryOperation comparison => Numeric.Compare(comparison.OperatorKind, Number(comparison.LeftOperand), Number(comparison.RightOperand)),
                IIsPatternOperation { Value: var subject, Pattern: var pattern } => Matches(subject, pattern),
                IInvocationOperation { Arguments: [{ Value: var argument }], TargetMethod: var method } when Number(argument) is { } number
                    && Floating.Tests.FirstOrDefault(row => OverridesOrImplements(method, contract => IsSame(contract, row.Method))).Test is { } test => test(number),
                _ => null,
            };

        private bool? Matches(IOperation subject, IPatternOperation pattern)
            => SkipConversions(subject) switch {
                ITupleOperation { Elements: var elements } => TypePatterns.Matches(pattern, part
                    => part is IRecursivePatternOperation { DeconstructionSubpatterns: var parts, PropertySubpatterns.IsEmpty: true } && elements.Length == parts.Length
                        ? elements.Zip(parts, Matches).Aggregate((bool?)true, static (all, match) => all & match)
                        : null),
                { Type.SpecialType: SpecialType.System_Boolean } => TypePatterns.Matches(pattern, part
                    => part is IConstantPatternOperation { Value.ConstantValue.Value: bool expected } ? Condition(subject) ^ !expected : null),
                _ => Numeric.Pattern(pattern, Number(subject), Numeric.Constant),
            };

        private double? Number(IOperation operation)
            => SkipConversions(operation) switch {
                var read when Variable(read) is { } variable && Numbers.TryGetValue(variable, out double number) => number,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Minus, OperatorMethod: null, Operand: var operand } => -Number(operand),
                IInvocationOperation { Arguments: [{ Value: var argument }], TargetMethod: var method }
                    when OverridesOrImplements(method, contract => IsOneOf(contract, Floating.AbsMethods)) && Number(argument) is { } magnitude => Math.Abs(magnitude),
                var other => Numeric.Constant(other),
            };

        // --- [CONJUNCTIONS]

        private static IEnumerable<IOperation> Conjuncts(IOperation operation)
            => SkipConversions(operation) is IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And, OperatorMethod: null } conjunction
                ? Conjuncts(conjunction.LeftOperand).Concat(Conjuncts(conjunction.RightOperand))
                : [operation];

        private bool? Conjunction(ImmutableArray<IOperation> conjuncts)
            => conjuncts.Select(ImpliedInfinity).OfType<(IParameterSymbol Parameter, double Infinity)>().ToImmutableArray() switch {
                [] => conjuncts.Aggregate((bool?)true, (result, conjunct) => result & Condition(conjunct)),
                var implied => (this with { Numbers = Numbers.SetItems(implied.Select(static row => new KeyValuePair<ISymbol, double>(row.Parameter, row.Infinity))) })
                    .Conjunction(conjuncts),
            };

        private (IParameterSymbol Parameter, double Infinity)? ImpliedInfinity(IOperation conjunct)
            => SkipConversions(conjunct) is IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                && (Number(left), Number(right)) switch {
                    (double number, null) => (kind, number, right),
                    (null, double number) => (ReversedComparison(kind), number, left),
                    _ => default,
                } is (var comparison, var bound, { } unknown)
                && (comparison, bound) is (BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.Equals, double.PositiveInfinity)
                    or (BinaryOperatorKind.GreaterThanOrEqual or BinaryOperatorKind.Equals, double.NegativeInfinity)
                && SkipConversions(unknown) is IParameterReferenceOperation { Parameter: var parameter }
                ? (parameter, bound) : null;
    }

    private static readonly ImmutableArray<double> s_infinities = [double.NegativeInfinity, double.PositiveInfinity];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static start => new ThinktectureSymbols(start));
        if (generated.ValueObjectAttribute is null) return [];

        FloatingPoint floating = host.Table(static start => new FloatingPoint(start));
        return floating.Contract is null
            ? []
            : [
                new AnalyzerAction.OperationBlock(block => {
                    if (generated.ValidationHook(block.OwningSymbol) is not { Parameters: [var error, .. var inputs] }) return [];

                    ImmutableArray<IOperation> operations = [.. block.OperationBlocks.SelectMany(static body => body.DescendantsAndSelf())];
                    ImmutableHashSet<ISymbol> mutated = [with(SymbolEqualityComparer.Default), .. operations.Where(IsWrite).Select(Variable).OfType<ISymbol>()];
                    ImmutableArray<ISymbol> flags = [
                        .. operations.Where(static read => read.Type?.SpecialType is SpecialType.System_Boolean)
                            .GroupBy(Variable, SymbolEqualityComparer.Default)
                            .Where(reads => reads.Key is { } variable && reads.Skip(1).Any() && !mutated.Contains(variable))
                            .Select(static reads => reads.Key!),
                    ];
                    return from input in inputs
                           where (IsSame(input.Type, floating.Contract) || input.Type.AllInterfaces.Any(contract => IsSame(contract, floating.Contract)))
                               && !mutated.Contains(input)
                               && operations.Any(read => IsSame(Variable(read), input) && IsCompared(read))
                               && s_infinities.Any(infinity => block.OperationBlocks
                                   .Any(body => new Evaluation(error, input, infinity, floating, mutated).Accepts(body, flags, block.CancellationToken)))
                           select Diagnostic.Create(Descriptors.OneSidedBound, input.Locations.FirstOrDefault(), input.Name, input.Type.ToDisplayString(s_displayFormat));
                }),
            ];
    }

    private static bool IsCompared(IOperation read)
        => ExplicitParent(read) switch {
            null => false,
            ITupleOperation tuple when tuple.Elements.Select(SkipConversions).TakeWhile(element => element != read).Count() is var index && index < tuple.Elements.Length
                => ExplicitParent(tuple) switch {
                    IIsPatternOperation { Pattern: var pattern } => HasRelationalAt(pattern, index),
                    ISwitchExpressionOperation { Arms: var arms } => arms.Any(arm => HasRelationalAt(arm.Pattern, index)),
                    _ => false,
                },
            IIsPatternOperation { Pattern: var pattern } => pattern.DescendantsAndSelf().Any(Numeric.IsRelational),
            ISwitchExpressionOperation { Arms: var arms } => arms.Any(static arm => arm.Pattern.DescendantsAndSelf().Any(Numeric.IsRelational)),
            var comparison => Numeric.IsRelational(comparison),
        };

    private static bool HasRelationalAt(IPatternOperation pattern, int index)
        => TypePatterns.Components(pattern).OfType<IRecursivePatternOperation>()
            .Any(part => index < part.DeconstructionSubpatterns.Length && part.DeconstructionSubpatterns[index].DescendantsAndSelf().Any(Numeric.IsRelational));
}
