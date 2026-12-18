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
        ThinktectureSymbols generated = host.Table(static start => new ThinktectureSymbols(start));
        Raisers raisers = host.Table(static start => new Raisers(start));
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        string Remedy(INamedTypeSymbol owner) => package.Fin is null ? "return the error `Validate` gives" : $"return `Fin<{owner.Name}>` through `Validate`";
        return generated.ValueObjectAttribute is null ? [] : [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Throw, OperationKind.Conversion], (operation, analysis)
                => (generated.ValidationHook(analysis.ContainingSymbol), raisers.Factory(operation)) switch {
                    (not null, _) when raisers.Raises(operation) is { } call => [
                        Diagnostic.Create(Descriptors.ThrowingFactory, operation.Syntax.GetLocation(),
                            call, $"caller data inside `{ThinktectureSymbols.ValidationHookName}`", "assign `validationError` and return"),
                    ],
                    (null, (var call, var owner, var arguments)) when AssociatedMember(EnclosingMember(analysis.ContainingSymbol))
                            is not (IFieldSymbol { IsStatic: true } or IPropertySymbol { IsStatic: true } or IMethodSymbol { MethodKind: MethodKind.StaticConstructor })
                        && RuntimeValue(operation, arguments, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } value => [
                        Diagnostic.Create(Descriptors.ThrowingFactory, operation.Syntax.GetLocation(), call, $"runtime value `{value}`", Remedy(owner)),
                    ],
                    _ => [],
                }),
        ];
    }

    // --- [VALUES]

    private static SyntaxNode? RuntimeValue(IOperation operation, IEnumerable<IOperation> arguments, DataFlow flow)
        => operation is IMethodReferenceOperation
            ? HasConstantReceiver(operation) ? null : (CallbackReceiver(operation) ?? operation).Syntax
            : TraverseBreadthFirst(arguments, value => flow.ReachingDefinitions(value).SelectMany(origin => origin == value ? Sources(value) : [origin]))
                .OfType<IParameterReferenceOperation>().FirstOrDefault(read => flow.ReachingDefinitions(read).Contains(read)
                    && (FirstAncestor<IAnonymousFunctionOperation>(read, function => IsSame(function.Symbol, read.Parameter.ContainingSymbol)) is not { } callback
                        || !HasConstantReceiver(callback)))?.Syntax;

    private static IEnumerable<IOperation> Sources(IOperation origin)
        => origin switch {
            IAnonymousFunctionOperation or { ConstantValue.HasValue: true } => [],
            IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out, Parent: { } call } => call.ChildOperations.Where(operand => operand != origin),
            IForEachLoopOperation loop => [loop.Collection],
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => [loop.Collection],
            IConditionalAccessInstanceOperation when FirstAncestor<IConditionalAccessOperation>(origin, static _ => true) is { } access => [access.Operation],
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput }
                => Iterate(origin.Parent, static ancestor => ancestor.Parent).Select(static ancestor => ancestor is IIsPatternOperation test ? test.Value : SwitchArms(ancestor)?.Subject)
                    .OfType<IOperation>().Take(1),
            _ => origin.ChildOperations,
        };

    private static bool HasConstantReceiver(IOperation callback)
        => CallbackReceiver(callback) is { } receiver && receiver.DescendantsAndSelf().All(static operand => operand.ConstantValue.HasValue || operand.ChildOperations.Any());

    private static IOperation? CallbackReceiver(IOperation callback)
        => ExplicitParent(callback) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation call } argument
            && Receiver(call) is { } receiver && receiver != argument.Value
            ? receiver : null;

    // --- [TABLES]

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
            "O:System.Char.Parse", "O:System.DateTime.ParseExact", "O:System.DateTimeOffset.ParseExact", "O:System.DateOnly.ParseExact",
            "O:System.TimeOnly.ParseExact", "O:System.TimeSpan.ParseExact", "O:System.Guid.ParseExact");
        private readonly ImmutableArray<ISymbol> _parseContracts = host.Members(
            "M:System.IParsable`1.Parse(System.String,System.IFormatProvider)", "M:System.ISpanParsable`1.Parse(System.ReadOnlySpan{System.Char},System.IFormatProvider)");
        private readonly ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<string>> _parseNames = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentDictionary<INamedTypeSymbol, bool> _validations = new(SymbolEqualityComparer.Default);

        internal string? Raises(IOperation operation)
            => operation switch {
                IThrowOperation => "throw",
                IInvocationOperation { TargetMethod: var method } when FindAttribute(method, _doesNotReturn) is not null || IsOneOf(method, _throwHelpers)
                    || OverridesOrImplements(method, contract => IsOneOf(contract, _generated.Gets) || IsOneOf(contract, _parseContracts))
                    || (method.IsStatic && ParseNames(method.ContainingType).Contains(method.Name, StringComparer.Ordinal)) => DisplayName(method),
                IConversionOperation { OperatorMethod: { ContainingType: var owner } method } when _generated.IsSmartEnum(owner) && IsKeyConversion(method) => $"({owner.Name})",
                _ => Factory(operation)?.Call,
            };

        internal (string Call, INamedTypeSymbol Owner, IEnumerable<IOperation> Arguments)? Factory(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: var method, Arguments: var arguments } when IsThrowingFactory(method)
                    => (DisplayName(method), method.ContainingType, arguments.Select(static argument => argument.Value)),
                IMethodReferenceOperation { Method: var method } when IsThrowingFactory(method) => (DisplayName(method), method.ContainingType, []),
                IConversionOperation { OperatorMethod: { ContainingType: var owner } method, Operand: var operand }
                    when _generated.ValueObject(owner) is not null && IsKeyConversion(method) && IsValidated(owner) => ($"({owner.Name})", owner, [operand]),
                _ => null,
            };

        private ImmutableArray<string> ParseNames(INamedTypeSymbol owner)
            => _parseNames.GetOrAdd(owner, type => [
                .. type.AllInterfaces.SelectMany(static contract => contract.GetMembers()).Where(member => IsOneOf(member, _parseContracts))
                    .Select(type.FindImplementationForInterfaceMember).OfType<IMethodSymbol>().Select(static parse => parse.Name),
            ]);

        private bool IsThrowingFactory(IMethodSymbol method)
            => _generated.IsFactoryMethod(method) && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType) && IsValidated(method.ContainingType);

        private bool IsKeyConversion(IMethodSymbol method)
            => method.MethodKind is MethodKind.Conversion && SymbolEqualityComparer.Default.Equals(method.ReturnType, method.ContainingType) && _generated.IsGenerated(method);

        private bool IsValidated(INamedTypeSymbol owner)
            => _validations.GetOrAdd(owner.OriginalDefinition, type => IsInSource(type)
                ? GetMethods(type, ThinktectureSymbols.ValidationHookName).Any(hook => _generated.ValidationHook(hook.PartialImplementationPart ?? hook) is not null)
                : FindAttribute(type.ContainingAssembly, _referenceAssembly) is not null
                    || (type.GetDocumentationCommentId() is { } id && DocumentationCommentId.GetSymbolsForDeclarationId(id, host.AllMetadata).OfType<INamedTypeSymbol>()
                        .Any(imported => imported.ContainingAssembly.Identity.Equals(type.ContainingAssembly.Identity)
                            && GetMethods(imported, ThinktectureSymbols.ValidationHookName).Any(static hook => hook is { IsStatic: true, Parameters: [{ RefKind: RefKind.Ref }, ..] }))));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OneSidedBoundRule() : CompilationStartAnalyzer(Descriptors.OneSidedBound) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static start => new ThinktectureSymbols(start));
        FloatingPoint floating = host.Table(static start => new FloatingPoint(start));
        return generated.ValueObjectAttribute is null ? [] : [
            new AnalyzerAction.OperationBlock(block => generated.ValidationHook(block.OwningSymbol) is not { Parameters: [var error, .. var inputs] } ? [] :
                from input in inputs
                where input.Type.AllInterfaces.Any(contract => IsSame(contract, floating.Contract))
                let references = block.OperationBlocks.SelectMany(body => References(body, input)).ToImmutableArray()
                where references.Any(IsCompared) && !references.Any(IsWrite)
                let flags = block.OperationBlocks.SelectMany(static body => body.DescendantsAndSelf()).Where(static read => read.Type?.SpecialType is SpecialType.System_Boolean)
                    .GroupBy(Variable, SymbolEqualityComparer.Default).Where(static reads => reads.Key is not null && reads.Skip(1).Any() && !reads.Any(IsWrite))
                    .Select(static reads => reads.Key).ToImmutableArray()
                where new[] { double.NegativeInfinity, double.PositiveInfinity }.Any(infinity => block.OperationBlocks
                    .Any(body => new Evaluation(error, input, infinity, floating).Accepts(body, flags, block.CancellationToken)))
                select Diagnostic.Create(Descriptors.OneSidedBound, input.Locations.FirstOrDefault(), input.Name, input.Type.ToDisplayString(s_displayFormat))),
        ];
    }

    private static bool IsCompared(IOperation read)
        => ExplicitParent(read) switch {
            null => false,
            IIsPatternOperation { Pattern: var pattern } => pattern.DescendantsAndSelf().Any(Numeric.IsRelational),
            ISwitchExpressionOperation { Arms: var arms } => arms.Any(static arm => arm.Pattern.DescendantsAndSelf().Any(Numeric.IsRelational)),
            var comparison => Numeric.IsRelational(comparison),
        };

    // --- [TABLES]

    private sealed class FloatingPoint(CompilationStart host) {
        internal INamedTypeSymbol? Contract { get; } = host.Type("T:System.Numerics.IFloatingPointIeee754`1");

        internal ImmutableArray<(ISymbol Method, Func<double, bool> Test)> Tests { get; } = [
            .. from row in new (string Id, Func<double, bool> Test)[] {
                   ("M:System.Numerics.INumberBase`1.IsFinite(`0)", static value => !double.IsInfinity(value) && !double.IsNaN(value)),
                   ("M:System.Numerics.INumberBase`1.IsNormal(`0)", static value => !double.IsInfinity(value) && !double.IsNaN(value) && value is not 0d),
                   ("M:System.Numerics.INumberBase`1.IsNaN(`0)", double.IsNaN),
                   ("M:System.Numerics.INumberBase`1.IsInfinity(`0)", double.IsInfinity),
                   ("M:System.Numerics.INumberBase`1.IsPositiveInfinity(`0)", double.IsPositiveInfinity),
                   ("M:System.Numerics.INumberBase`1.IsNegativeInfinity(`0)", double.IsNegativeInfinity),
               }
               from method in host.Members(row.Id)
               select (method, row.Test),
        ];
    }

    // --- [MODELS]

    private sealed record Evaluation(IParameterSymbol Error, IParameterSymbol Input, double Infinity, FloatingPoint Floating) {
        private ImmutableDictionary<ISymbol, bool> Flags { get; init; } = ImmutableDictionary.Create<ISymbol, bool>(SymbolEqualityComparer.Default);
        private ImmutableDictionary<ISymbol, double> Numbers { get; init; } = ImmutableDictionary.Create<ISymbol, double>(SymbolEqualityComparer.Default).Add(Input, Infinity);

        internal bool Accepts(IOperation body, ImmutableArray<ISymbol> flags, CancellationToken token) {
            token.ThrowIfCancellationRequested();
            return Paths(body, (Accepted: true, Returned: false)).Any(static path => path.Accepted is true)
                && (flags is not [var flag, .. var rest] || (this with { Flags = Flags.Add(flag, value: true) }).Accepts(body, rest, token)
                    || (this with { Flags = Flags.Add(flag, value: false) }).Accepts(body, rest, token));
        }

        // --- [PATHS]

        private IEnumerable<(bool? Accepted, bool Returned)> Paths(IOperation? operation, (bool? Accepted, bool Returned) path)
            => (operation, path.Returned) switch {
                (null or IAnonymousFunctionOperation or ILocalFunctionOperation, _) or (_, true) => [path],
                (IMethodBodyBaseOperation { BlockBody: { } body }, _) => Paths(body, path),
                (IMethodBodyBaseOperation { ExpressionBody: { } body }, _) => Paths(body, path),
                (IBlockOperation body, _) => body.Operations.Aggregate(ImmutableArray.Create(path), (paths, step) => [.. paths.SelectMany(prior => Paths(step, prior)).Distinct()]),
                (IExpressionStatementOperation statement, _) => Paths(statement.Operation, path),
                (IConditionalOperation { Type: null } branch, _) => Branches(branch).SelectMany(step => Paths(step, path)),
                (ISimpleAssignmentOperation { Target: var target, Value: var value }, _) when IsError(target) => Acceptances(value).Select(static accepted => (accepted, false)),
                (IReturnOperation, _) => [(path.Accepted, true)],
                (IThrowOperation, _) => [],
                (not null, _) when operation.DescendantsAndSelf().Any(step => step is IReturnOperation or IThrowOperation || (IsError(step) && IsWrite(step))) => [(null, false)],
                _ => [path],
            };

        private IEnumerable<bool?> Acceptances(IOperation error)
            => SkipConversions(error) switch {
                IConditionalOperation branch => Branches(branch).OfType<IOperation>().SelectMany(Acceptances),
                ISwitchExpressionOperation { Value: var subject, Arms: var arms } => arms.Aggregate((Results: Enumerable.Empty<bool?>(), IsOpen: true), (reached, arm) =>
                    reached.IsOpen && (Matches(subject, arm.Pattern) & (arm.Guard is null ? true : Condition(arm.Guard))) is var match && match is not false
                        ? (reached.Results.Concat(Acceptances(arm.Value)), match is null)
                        : reached).Results,
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => [true],
                IObjectCreationOperation => [false],
                IThrowOperation => [],
                _ => [null],
            };

        private IEnumerable<IOperation?> Branches(IConditionalOperation branch)
            => Condition(branch.Condition) switch {
                true => [branch.WhenTrue],
                false => [branch.WhenFalse],
                null => [branch.WhenTrue, branch.WhenFalse],
            };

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
            => subject.Type?.SpecialType is SpecialType.System_Boolean
                ? Numeric.Pattern(pattern, ToNumber(Condition(subject)), static constant => ToNumber(constant.ConstantValue.Value as bool?))
                : Numeric.Pattern(pattern, Number(subject), Numeric.Constant);

        private static double? ToNumber(bool? truth) => truth is { } value ? Convert.ToDouble(value, CultureInfo.InvariantCulture) : null;

        private double? Number(IOperation operation) => Variable(SkipConversions(operation)) is { } variable && Numbers.TryGetValue(variable, out double number) ? number : Numeric.Constant(operation);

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
}
