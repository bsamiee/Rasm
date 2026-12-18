using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DataFlow(DataFlow.Graph graph, CancellationToken token) {
    private static readonly Frame s_uncaught = new(Next: null, Unwinding: null, Outer: null, IsExplicit: false);

    private readonly Graph _graph = graph;

    // --- [QUERIES]

    internal ImmutableArray<IOperation> Definitions(IOperation read)
        => read is IFlowCaptureReferenceOperation { Id: var id } ? Containing(read)._graph.Definitions(token).At(read, id).Writes
            : Variable(read) is { } variable ? FindDefinitions(read, variable).Writes
            : [];

    internal ImmutableArray<IOperation> Reads(IOperation write)
        => [.. AssignedVariables(write).SelectMany(variable => _graph.Source.Reads[variable].Where(read => FindDefinitions(read, variable).Writes.Contains(write))).Distinct()];

    internal ImmutableArray<(IOperation Read, Step? Along)> Carries(IOperation write, Step? along) {
        DataFlow flow = Containing(write);
        ImmutableArray<ISymbol> variables = [.. AssignedVariables(write)];
        return [
            .. from variable in variables
               let reads = flow._graph.Source.Reads[variable].ToImmutableHashSet()
               where !reads.IsEmpty
               from run in flow.Forward(write, along, operation => AssignedVariables(operation).Contains(variable, SymbolEqualityComparer.Default))
               from read in run.Operations
               where reads.Contains(read)
               select (read, (Step?)run.Step),
            .. flow._graph.Source.HasNestedFunctions
                ? from variable in variables
                  from read in flow._graph.Source.Reads[variable]
                  where Containing(read)._graph != flow._graph && FindDefinitions(read, variable).Writes.Contains(write)
                  select (read, (Step?)null)
                : [],
        ];
    }

    internal ImmutableArray<IOperation> ReachingDefinitions(IOperation value, Func<IOperation, IOperation?>? step = null)
        => [.. TraverseBreadthFirst([(Value: value, Ends: false)], row => row.Ends ? [] : Origins(row.Value, step)).Where(static row => row.Ends).Select(static row => row.Value)];

    internal (ImmutableArray<IOperation> Nearest, bool FromEntry) Before(IOperation use, Func<IOperation, bool> matches)
        => new ReachingWrites(Containing(use)._graph, operation => matches(operation) ? [matches] : [], token).At(use, matches);

    internal bool Reaches(IOperation start, IOperation use, Func<IOperation, bool> stops, Func<IOperation, bool, bool>? rejected = null) {
        DataFlow scope = Containing(start);
        ImmutableArray<ProgramPoint> points = [.. scope._graph.PointsOf(use)];
        return scope.Forward(start, along: null, stops, (_, edge) => edge.Condition is not { } condition
                || !(scope.Contradicts(start, condition, edge.Outcome) || (rejected is not null && scope.Proves(condition, edge.Outcome, rejected))))
            .Any(run => points.Any(point => point.Block == run.Step.Block && point.Index >= run.Index && point.Index <= run.Index + run.Length));
    }

    internal bool Guarded(IOperation use, Func<IOperation, bool, bool> proves, Func<IOperation, bool>? ensures = null) {
        bool IsUnproven(IOperation site) => Containing(site).ReachesUnproven(site, proves) && (ensures is null || Before(site, ensures) is not ( { IsEmpty: false }, false));

        return Containing(use)._graph.CallSites.Count is 0
            ? !IsUnproven(use)
            : !TraverseBreadthFirst([use], site => Containing(site)._graph.CallSites is { Count: > 0 } sites && IsUnproven(site) ? sites : [])
                .Any(site => Containing(site)._graph.CallSites.Count is 0 && IsUnproven(site));
    }

    internal bool Escapes(IOperation site, Func<IOperation, bool> closes, Func<IOperation, bool>? nests = null, Func<IOperation, bool, bool>? rejected = null)
        => ExitSteps(site, closes, nests, rejected).Any();

    internal bool Sets(ISimpleAssignmentOperation assignment, IOperation creation)
        => assignment.Target is IPropertyReferenceOperation { Instance: var instance }
        && (instance is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ImplicitReceiver }
            ? FirstAncestor<IObjectCreationOperation>(assignment)?.Syntax == creation.Syntax
            : instance is not null && ReachingDefinitions(instance).Any(origin => origin.Syntax == creation.Syntax));

    internal bool Exits(IOperation site, Func<IOperation, bool> closes, Func<IOperation, bool>? nests = null, Func<IOperation, bool, bool>? rejected = null)
        => ExitSteps(site, closes, nests, rejected).Any(static step => step.Within != s_uncaught);

    internal DataFlow Containing(IOperation operation)
        => _graph.Layout.Points.Contains(operation) ? this
            : new(
                Iterate(operation.Parent, static child => child.Parent).Where(static ancestor => ancestor is IAnonymousFunctionOperation or ILocalFunctionOperation).Reverse()
                    .Aggregate(_graph.Root, (flow, function) => flow.NestedGraph(function, token)),
                token);

    internal static bool Raises(IOperation operation)
        => operation is IInvocationOperation or IObjectCreationOperation or IPropertyReferenceOperation or IArrayElementReferenceOperation or IArrayCreationOperation
            or IAwaitOperation or IThrowOperation or IEventAssignmentOperation or IDynamicInvocationOperation or IDynamicIndexerAccessOperation or IDynamicMemberReferenceOperation
            or IDynamicObjectCreationOperation or IFunctionPointerInvocationOperation
            or IConversionOperation { OperatorMethod: not null } or IConversionOperation { IsChecked: true } or IConversionOperation { IsImplicit: false, IsTryCast: false }
            or IUnaryOperation { OperatorMethod: not null } or IUnaryOperation { IsChecked: true }
            or IIncrementOrDecrementOperation { OperatorMethod: not null } or IIncrementOrDecrementOperation { IsChecked: true }
            or ICompoundAssignmentOperation { OperatorMethod: not null } or ICompoundAssignmentOperation { IsChecked: true }
            or IBinaryOperation { OperatorMethod: not null } or IBinaryOperation { IsChecked: true }
            or IFieldReferenceOperation { Instance: not (null or IInstanceReferenceOperation) }
        or ({ Type.SpecialType: not (SpecialType.System_Double or SpecialType.System_Single) }
            and (IBinaryOperation { OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder }
                or ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder }));

    // --- [VALUES]

    private (ImmutableArray<IOperation> Writes, bool FromEntry) FindDefinitions(IOperation read, ISymbol variable) {
        bool IsCapturedIn(Graph scope) => scope.Outer is not null && !SymbolEqualityComparer.Default.Equals(scope.Function, variable.ContainingSymbol);
        (IOperation Site, Graph Scope, ImmutableArray<IOperation> Writes, bool FromEntry) At(IOperation site) {
            Graph scope = Containing(site)._graph;
            (ImmutableArray<IOperation> writes, bool fromEntry) = scope.Definitions(token).At(site, variable);
            return (site, scope, writes, fromEntry);
        }

        (_, Graph home, ImmutableArray<IOperation> writes, bool fromEntry) = At(read);
        if (home.Outer is null && !_graph.Source.HasNestedFunctions) return (writes, fromEntry && variable is IParameterSymbol);

        ImmutableArray<(IOperation Site, Graph Scope, ImmutableArray<IOperation> Writes, bool FromEntry)> sites = [
            .. TraverseBreadthFirst([read], site => At(site) is (_, var scope, _, true) && IsCapturedIn(scope) ? scope.CallSites : []).Select(At),
        ];
        ImmutableHashSet<Graph> visited = [.. sites.SelectMany(static row => Iterate(row.Scope, static scope => scope.Outer))];
        return ([
            .. sites.SelectMany(static row => row.Writes)
                .Concat(sites.Skip(1).Where(static row => row.Site is not IInvocationOperation)
                    .SelectMany(row => Containing(row.Site).Forward(row.Site, along: null, static _ => false)).SelectMany(static run => run.Operations)
                    .Where(operation => AssignedVariables(operation).Contains(variable, SymbolEqualityComparer.Default)))
                .Concat(_graph.Source.Writes[variable].Where(write => !visited.Contains(Containing(write)._graph)))
                .Distinct(),
        ], variable is IParameterSymbol && sites.Any(row => row.FromEntry && (!IsCapturedIn(row.Scope) || row.Scope.CallSites.Count is 0)));
    }

    private IEnumerable<(IOperation Value, bool Ends)> Origins(IOperation value, Func<IOperation, IOperation?>? step) {
        IEnumerable<(IOperation Value, bool Ends)> Continue(params ImmutableArray<IOperation> sources)
            => sources.Where(static source => SkipConversions(source) is not IThrowOperation).Select(static source => (source, false));
        IEnumerable<(IOperation Value, bool Ends)> Stop() => [step?.Invoke(value) is { } source ? (source, false) : (value, true)];
        return value switch {
            IConversionOperation { OperatorMethod: null, Operand: var operand } => Continue(operand),
            IDelegateCreationOperation { Target: var target } => Continue(target),
            IFlowCaptureOperation capture => Continue(_graph.Source.Original(capture.Value)),
            ITranslatedQueryOperation { Operation: var query } => Continue(query),
            ISimpleAssignmentOperation { Value: var assigned } => Continue(assigned),
            IVariableDeclaratorOperation { Initializer.Value: var initial } => Continue(initial),
            ICoalesceAssignmentOperation { Target: var target, Value: var fallback } => Continue(target, fallback),
            ICoalesceOperation { Value: var preferred, WhenNull: var fallback } => Continue(preferred, fallback),
            IConditionalAccessOperation { WhenNotNull: var access } => Continue(access),
            IPropertyReferenceOperation {
                Instance: { } nullable,
                Property: { ContainingType.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, Name: nameof(Nullable<>.Value) },
            }
                => Continue(nullable),
            IInvocationOperation {
                Instance: { } nullable, TargetMethod: { ContainingType.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, Name: nameof(Nullable<>.GetValueOrDefault) },
                Arguments: var arguments,
            } => Continue([nullable, .. arguments.Select(static argument => argument.Value)]),
            IConditionalOperation { Condition.ConstantValue: { HasValue: true, Value: bool condition }, WhenTrue: var whenTrue, WhenFalse: { } whenFalse }
                => Continue(condition ? whenTrue : whenFalse),
            IConditionalOperation { WhenTrue: var whenTrue, WhenFalse: { } whenFalse } => Continue(whenTrue, whenFalse),
            ISwitchExpressionOperation { Arms: var arms }
                => Continue([.. arms.Where(static arm => arm.Guard?.ConstantValue is not { HasValue: true, Value: false }).Select(static arm => arm.Value)]),
            IPatternOperation pattern when MatchedValue(pattern) is { } matched => Continue(matched),
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput } when SkipConversions(value) is var matched && matched != value => Continue(matched),
            IConditionalAccessInstanceOperation instance when ConditionalReceiver(instance) is { } receiver => Continue(receiver),
            IFlowCaptureReferenceOperation => Continue([.. Definitions(value).OfType<IFlowCaptureOperation>().Select(capture => _graph.Source.Original(capture.Value))]),
            IArgumentOperation { Parameter.RefKind: RefKind.Ref, Value: var argument } => Continue(argument).Concat(Stop()),
            _ when Variable(value) is { } variable && FindDefinitions(value, variable) is ( { IsEmpty: false } writes, var fromEntry)
                => Continue([.. writes.Select(write => AssignedValue(write, variable))]).Concat(fromEntry ? Stop() : []),
            _ => Stop(),
        };
    }

    private static IOperation AssignedValue(IOperation write, ISymbol variable)
        => write is IDeconstructionAssignmentOperation { Target: var target, Value: var value } ? AssignedElement(target, value, variable) ?? write : write;

    private static IOperation? AssignedElement(IOperation target, IOperation value, ISymbol variable)
        => (target, SkipConversions(value)) switch {
            (IDeclarationExpressionOperation { Expression: var declaration }, _) => AssignedElement(declaration, value, variable),
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, (left, right) => AssignedElement(left, right, variable)).FirstOrDefault(static element => element is not null),
            _ => IsSame(Variable(target), variable) ? value : null,
        };

    // --- [PATHS]

    private IEnumerable<Step> ExitSteps(IOperation site, Func<IOperation, bool> closes, Func<IOperation, bool>? nests, Func<IOperation, bool, bool>? rejected) {
        bool IsRejected(IOperation condition, bool outcome)
            => rejected is not null ? Proves(condition, outcome, rejected)
                : site.Type?.SpecialType is SpecialType.System_Boolean && Proves(condition, outcome, (tested, result) => !result && tested == site);

        return Containing(site).Forward(site, along: null, closes, (_, edge) => edge.Condition is not { } condition
                || !(Contradicts(site, condition, edge.Outcome) || IsRejected(condition, edge.Outcome)), nests)
            .Select(static run => run.Step).Where(static step => step.IsExit);
    }

    private IEnumerable<OperationRun> Forward(IOperation site, Step? along, Func<IOperation, bool> stops, Func<Step, Edge, bool>? passes = null, Func<IOperation, bool>? nests = null) {
        int limit = nests is null ? 0 : _graph.Layout.Operations.Sum(static block => block.Length);

        OperationRun RunFrom(Step step, int index, int depth = 0) {
            token.ThrowIfCancellationRequested();
            ImmutableArray<IOperation> passed = [.. step.Operations.Skip(index).TakeWhile(operation => !stops(operation) && nests?.Invoke(operation) is not true)];
            IOperation? stop = index + passed.Length < step.Operations.Length ? step.Operations[index + passed.Length] : null;
            bool nested = stop is not null && nests?.Invoke(stop) is true;
            return new(step, index, passed.Length, depth, nested,
                (nested && Raises(stop!)) || passed.Any(operation => Raises(operation) && stop?.Syntax.Span.Contains(operation.Syntax.Span) is not true));
        }

        return TraverseBreadthFirst(
            from point in _graph.PointsOf(site)
            from step in point.Steps
            where along is null || (step.Graph == along.Graph && step.Within == along.Within)
            select RunFrom(step, point.Next),
            run => run.Step.Successors.Where(edge => edge.IsException ? run.CanRaise : run.EndsBlock && passes?.Invoke(run.Step, edge) is not false)
                .Select(edge => RunFrom(edge.To, 0, run.Depth))
                .Concat(!run.EndsBlock && (run.StopsAtNested || run.Depth > 0)
                    ? [RunFrom(run.Step, run.Index + run.Length + 1, run.StopsAtNested ? Math.Min(limit, run.Depth + 1) : run.Depth - 1)]
                    : []));
    }

    private bool ReachesUnproven(IOperation use, Func<IOperation, bool, bool> proves) {
        ImmutableHashSet<int> blocks = [.. _graph.PointsOf(use).Select(static point => point.Block)];
        return blocks.IsEmpty || TraverseBreadthFirst(
                [_graph.Entry],
                step => step.Successors.Where(edge => edge.Condition is not { } condition || !Proves(condition, edge.Outcome, proves)).Select(static edge => edge.To))
            .Any(step => blocks.Contains(step.Block));
    }

    private bool Proves(IOperation condition, bool outcome, Func<IOperation, bool, bool> proves)
        => proves(condition, outcome) || SkipConversions(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => Proves(operand, !outcome, proves),
            IBinaryOperation {
                OperatorKind: (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr) and var conjunction,
                OperatorMethod: null, LeftOperand: var left, RightOperand: var right,
            } => outcome == (conjunction is BinaryOperatorKind.ConditionalAnd)
                ? Proves(left, outcome, proves) || Proves(right, outcome, proves)
                : Proves(left, outcome, proves) && Proves(right, outcome, proves),
            IBinaryOperation {
                OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var equality, OperatorMethod: null,
                LeftOperand: { Type.SpecialType: SpecialType.System_Boolean } left, RightOperand: { Type.SpecialType: SpecialType.System_Boolean } right,
            } when (left.ConstantValue.HasValue ? (left, right) : (right, left)) is ( { ConstantValue: { HasValue: true, Value: bool constant } }, var tested)
                => Proves(tested, outcome == constant == (equality is BinaryOperatorKind.Equals), proves),
            IIsPatternOperation { Pattern: var pattern } => PatternProves(pattern, outcome, proves),
            { } read when Variable(read) is not null
                => ReachingDefinitions(read).RemoveAll(origin => origin.ConstantValue is { HasValue: true, Value: bool constant } && constant != outcome) is { IsEmpty: false } origins
                    && origins.All(origin => origin.Syntax.Span.End <= read.Syntax.SpanStart && Proves(origin, outcome, proves)),
            _ => false,
        };

    private bool PatternProves(IPatternOperation pattern, bool outcome, Func<IOperation, bool, bool> proves)
        => proves(pattern, outcome) || pattern switch {
            INegatedPatternOperation { Pattern: var negated } => PatternProves(negated, !outcome, proves),
            IBinaryPatternOperation { OperatorKind: var conjunction, LeftPattern: var left, RightPattern: var right } => outcome == (conjunction is BinaryOperatorKind.And)
                ? PatternProves(left, outcome, proves) || PatternProves(right, outcome, proves)
                : PatternProves(left, outcome, proves) && PatternProves(right, outcome, proves),
            IRecursivePatternOperation { DeconstructionSubpatterns: var positions, PropertySubpatterns: var properties }
                => outcome && positions.Concat(properties.Select(static property => property.Pattern)).Any(nested => PatternProves(nested, outcome, proves)),
            IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool constant } }
                => MatchedValue(pattern) is { Type.SpecialType: SpecialType.System_Boolean } tested && Proves(tested, outcome == constant, proves),
            _ => false,
        };

    private bool Contradicts(IOperation site, IOperation condition, bool outcome)
        => IsSideEffectFree(condition)
        && condition.DescendantsAndSelf().Select(Variable).OfType<ISymbol>().All(variable => !_graph.Source.Writes[variable].Skip(variable is ILocalSymbol ? 1 : 0).Any())
        && Guarded(site, (tested, result) => result != outcome && OperationShape.Equivalent(tested, condition));

    // --- [IDENTITY]

    internal IEnumerable<IOperation> Copies(IOperation source)
        => TraverseBreadthFirst([source], value => ExplicitParent(value) switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declaration } => Reads(declaration),
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation } assignment
                when assignment.Value == value || SkipConversions(assignment.Value) == value
                => Reads(assignment),
            IConversionOperation { OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } } conversion => [conversion],
            _ when value is IArgumentOperation { Parameter.RefKind: RefKind.Out } => Reads(value),
            _ => [],
        });

    internal bool SameOrigin(IOperation? first, IOperation? second, Func<IPropertySymbol, bool> stable)
        => (first, second) switch {
            (null, null) => true,
            ( { } left, { } right) when (ReachingDefinitions(left), ReachingDefinitions(right)) is ([var a], [var b]) => (a, b) switch {
                (IPropertyReferenceOperation { Arguments.IsEmpty: true } x, IPropertyReferenceOperation y) when IsSame(x.Property, y.Property) && stable(x.Property)
                    => SameOrigin(x.Instance, y.Instance, stable),
                (IFieldReferenceOperation { Field.IsReadOnly: true } x, IFieldReferenceOperation y) when IsSame(x.Field, y.Field)
                    => SameOrigin(x.Instance, y.Instance, stable),
                _ => a.Syntax == b.Syntax || IsSameValue(a, b),
            },
            _ => false,
        };

    internal ImmutableArray<object> Identity(IOperation value)
        => ReachingDefinitions(value) is [var origin]
            ? origin switch {
                IMemberReferenceOperation { Instance: null or IInstanceReferenceOperation { ReferenceKind: not InstanceReferenceKind.PatternInput }, Member: var member } => [member],
                IMemberReferenceOperation { Instance: { } owner, Member: var member } => Identity(owner) is { IsEmpty: false } identity ? identity.Add(member) : [],
                _ => Variable(origin) is { } variable ? [variable] : [origin.Syntax],
            }
            : [];

    internal static bool SameIdentity(ImmutableArray<object> left, ImmutableArray<object> right)
        => !left.IsEmpty && left.Length == right.Length && left.Zip(right, static (one, other) => (one, other) switch {
            (ISymbol symbol, ISymbol counterpart) => SymbolEqualityComparer.Default.Equals(symbol, counterpart),
            _ => Equals(one, other),
        }).All(static same => same);

    // --- [CONDITIONS]

    internal static (IOperation Left, IOperation Right, bool Equal)? Compared(IOperation operation, ImmutableArray<ISymbol> equalities)
        => SkipConversions(operation) switch {
            IBinaryOperation { OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var kind, LeftOperand: var left, RightOperand: var right }
                => (left, right, kind is BinaryOperatorKind.Equals),
            IInvocationOperation call when OverridesOrImplements(call.TargetMethod, member => IsOneOf(member, equalities))
                && (call.Instance ?? Argument(call, 0)) is { } left && Argument(call, call.Instance is null ? 1 : 0) is { } right
                => (left, right, true),
            _ => null,
        };

    internal static (IOperation Value, bool IsNonzero)? NonzeroTest(IOperation condition, bool outcome)
        => SkipConversions(condition) switch {
            IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                => (left.ConstantValue.HasValue ? (right, ReversedComparison(kind), left.ConstantValue.Value) : (left, kind, right.ConstantValue.Value)) switch {
                    ((_, BinaryOperatorKind.Equals or BinaryOperatorKind.LessThanOrEqual, 0u or 0) or (_, BinaryOperatorKind.LessThan, 1u or 1)) and var (value, _, _) => (value, !outcome),
                    ((_, BinaryOperatorKind.NotEquals or BinaryOperatorKind.GreaterThan, 0u or 0) or (_, BinaryOperatorKind.GreaterThanOrEqual, 1u or 1)) and var (value, _, _)
                        => (value, outcome),
                    _ => null,
                },
            IIsPatternOperation { Value: var tested, Pattern: var pattern } when NonzeroPattern(pattern, outcome) is { } isNonzero => (tested, isNonzero),
            IPatternOperation pattern when MatchedValue(pattern) is { } tested && NonzeroPattern(pattern, outcome) is { } isNonzero => (tested, isNonzero),
            _ => null,
        };

    private static bool? NonzeroPattern(IPatternOperation pattern, bool outcome)
        => pattern switch {
            INegatedPatternOperation { Pattern: var negated } => NonzeroPattern(negated, !outcome),
            IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0u or 0 } }
                or IRelationalPatternOperation { OperatorKind: BinaryOperatorKind.LessThanOrEqual, Value.ConstantValue: { HasValue: true, Value: 0u or 0 } }
                or IRelationalPatternOperation { OperatorKind: BinaryOperatorKind.LessThan, Value.ConstantValue: { HasValue: true, Value: 1u or 1 } }
                => !outcome,
            IRelationalPatternOperation { OperatorKind: BinaryOperatorKind.GreaterThan, Value.ConstantValue: { HasValue: true, Value: 0u or 0 } }
                or IRelationalPatternOperation { OperatorKind: BinaryOperatorKind.GreaterThanOrEqual, Value.ConstantValue: { HasValue: true, Value: 1u or 1 } }
                => outcome,
            _ => null,
        };

    // --- [MODELS]

    internal sealed class Graph(ControlFlowGraph graph) {
        private readonly ConcurrentDictionary<IMethodSymbol, Graph> _nested = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<Step, ImmutableArray<Edge>> _successors = new();

        private readonly IOperation? _function;

        private ReachingWrites? _definitions;

        private INamedTypeSymbol? ExceptionType => Outer?.ExceptionType ?? (field ??= graph.OriginalOperation.SemanticModel?.Compilation.GetTypeByMetadataName(typeof(Exception).FullName));

        private Graph(ControlFlowGraph graph, Graph outer, IOperation function) : this(graph) => (Outer, _function) = (outer, function);

        internal Graph? Outer { get; }

        internal Graph Root => Outer?.Root ?? this;

        internal SourceOperations Source => Outer?.Source ?? (field ??= new([.. graph.OriginalOperation.DescendantsAndSelf()]));

        internal Layout Layout => field ??= CreateLayout();

        internal Step Entry => new(this, 0, Within: null);

        internal ILookup<int, Step> StepsByBlock => field ??= TraverseBreadthFirst([Entry], static step => step.Successors.Select(static edge => edge.To)).ToLookup(static step => step.Block);

        internal ReachingWrites Definitions(CancellationToken token) => _definitions ??= new(this, WrittenKeys, token);

        internal IMethodSymbol? Function
            => _function switch {
                IAnonymousFunctionOperation lambda => lambda.Symbol,
                ILocalFunctionOperation local => local.Symbol,
                _ => null,
            };

        internal IReadOnlyCollection<IOperation> CallSites
            => field ??= _function switch {
                ILocalFunctionOperation { Symbol: var symbol } => [.. Source.Calls[symbol]],
                IAnonymousFunctionOperation lambda when ExplicitParent(lambda) is IDelegateCreationOperation creation && ExplicitParent(creation) is { } use
                    && AssignedVariables((use as IVariableInitializerOperation)?.Parent ?? use).ToImmutableArray() is [ILocalSymbol local] && !Source.Writes[local].Skip(1).Any()
                    => [
                        .. Source.Reads[local].Select(static read
                            => ExplicitParent(read) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } invocation ? invocation : read),
                    ],
                { } function => [function],
                null => [],
            };

        internal ImmutableArray<Edge> Successors(Step step) => _successors.TryGetValue(step, out ImmutableArray<Edge> edges) ? edges : _successors.GetOrAdd(step, FindSuccessors);

        internal Graph NestedGraph(IOperation operation, CancellationToken token)
            => operation switch {
                IAnonymousFunctionOperation { Symbol: var symbol } when _nested.TryGetValue(symbol, out Graph? nested) => nested,
                IAnonymousFunctionOperation { Symbol: var symbol } when Layout.Lambdas[symbol].FirstOrDefault() is { } lambda
                    => _nested.GetOrAdd(symbol, _ => new(graph.GetAnonymousFunctionControlFlowGraph(lambda, token), this, operation)),
                ILocalFunctionOperation { Symbol: var symbol } when _nested.TryGetValue(symbol, out Graph? nested) => nested,
                ILocalFunctionOperation { Symbol: var symbol } when graph.LocalFunctions.Contains(symbol, SymbolEqualityComparer.Default)
                    => _nested.GetOrAdd(symbol, function => new(graph.GetLocalFunctionControlFlowGraph(function, token), this, operation)),
                _ => this,
            };

        internal IEnumerable<ProgramPoint> PointsOf(IOperation operation)
            => Layout.Points.Contains(operation) ? Layout.Points[operation]
                : Layout.CaptureReads.Contains(operation.Syntax) ? Layout.CaptureReads[operation.Syntax]
                : operation.Parent is null ? [new(this, Layout.Operations.Length - 1, Index: 0, Next: 0)]
                : operation.ChildOperations.Reverse().Select(PointsOf).FirstOrDefault(static points => points.Any())?.Select(static point => point with { Index = point.Next }) ?? [];

        private static IEnumerable<object> WrittenKeys(IOperation operation) => operation is IFlowCaptureOperation { Id: var id } ? [id] : AssignedVariables(operation);

        private ImmutableArray<Edge> FindSuccessors(Step step) {
            BasicBlock block = graph.Blocks[step.Block];
            IOperation? condition = block is { ConditionKind: not ControlFlowConditionKind.None, BranchValue: { } value } ? Source.Original(value) : null;
            bool outcome = block.ConditionKind is ControlFlowConditionKind.WhenTrue;
            return [
                .. BranchSteps(block.ConditionalSuccessor, step).Select(next => new Edge(next, IsException: false, condition, outcome))
                    .Concat(BranchSteps(block.FallThroughSuccessor, step).Select(next => new Edge(next, IsException: false, condition, !outcome)))
                    .Where(static edge => edge.Condition?.ConstantValue is not { HasValue: true, Value: bool constant } || constant == edge.Outcome),
                .. (step.Operations.Any(Raises) ? ExceptionSteps(block.EnclosingRegion, step.Within, isExplicit: false) : [])
                    .Select(static next => new Edge(next, IsException: true, Condition: null, Outcome: false)),
            ];
        }

        private IEnumerable<Step> BranchSteps(ControlFlowBranch? branch, Step step)
            => branch switch {
                null or { Semantics: ControlFlowBranchSemantics.ProgramTermination or ControlFlowBranchSemantics.Error } => [],
                { Destination: { } target } => [
                    branch.FinallyRegions.Reverse().Aggregate(step with { Block = target.Ordinal }, (next, region)
                        => step with { Block = region.FirstBlockOrdinal, Within = new(next, Unwinding: null, step.Within, IsExplicit: false) }),
                ],
                { Semantics: ControlFlowBranchSemantics.Throw or ControlFlowBranchSemantics.Rethrow } => ExceptionSteps(branch.Source.EnclosingRegion, step.Within, isExplicit: true),
                _ => FinallySteps(branch.Source.EnclosingRegion, step.Within),
            };

        private IEnumerable<Step> FinallySteps(ControlFlowRegion region, Frame? within)
            => Iterate(region, static inner => inner.Kind is ControlFlowRegionKind.Root ? null : inner.EnclosingRegion)
                .FirstOrDefault(static enclosing => enclosing.Kind is ControlFlowRegionKind.Finally or ControlFlowRegionKind.Filter) switch {
                { Kind: ControlFlowRegionKind.Filter, EnclosingRegion.EnclosingRegion: var attempt } => ExceptionSteps(attempt?.EnclosingRegion, within, isExplicit: false),
                    _ when within is { Next: { } next } => [next],
                    _ when within is { Unwinding: { } attempt } => ExceptionSteps(attempt.EnclosingRegion, within.Outer, within.IsExplicit),
                    _ => [],
                };

        private IEnumerable<Step> ExceptionSteps(ControlFlowRegion? region, Frame? within, bool isExplicit)
            => region switch {
                null or { Kind: ControlFlowRegionKind.Root } => [Entry with { Block = graph.Blocks.Length - 1, Within = isExplicit ? null : s_uncaught }],
                { Kind: ControlFlowRegionKind.Finally, EnclosingRegion: var attempt } => ExceptionSteps(attempt, within?.Outer, isExplicit),
                { Kind: ControlFlowRegionKind.Try, EnclosingRegion: { Kind: ControlFlowRegionKind.TryAndFinally, NestedRegions: [.., var cleanup] } attempt }
                    => [new(this, cleanup.FirstBlockOrdinal, new(Next: null, attempt, within, isExplicit))],
                { Kind: ControlFlowRegionKind.Try, EnclosingRegion: { Kind: ControlFlowRegionKind.TryAndCatch, NestedRegions: var regions } attempt } => [
                    .. regions.Skip(1).Select(handler => new Step(this, handler.FirstBlockOrdinal, within)),
                    .. regions.Any(CatchesEverything) ? [] : ExceptionSteps(attempt.EnclosingRegion, within, isExplicit),
                ],
                { EnclosingRegion: var enclosing } => ExceptionSteps(enclosing, within, isExplicit),
            };

        private bool CatchesEverything(ControlFlowRegion region)
            => region.Kind is ControlFlowRegionKind.Catch
                && (region.ExceptionType is null or { SpecialType: SpecialType.System_Object } || IsSame(region.ExceptionType, ExceptionType));

        private Layout CreateLayout() {
            ImmutableArray<ImmutableArray<IOperation>> lowered = [
                .. graph.Blocks.Select(static block => block.Operations.Concat(block.BranchValue is { } value ? [value] : []).SelectMany(InEvaluationOrder).ToImmutableArray()),
            ];
            ImmutableArray<ImmutableArray<IOperation>> originals = [.. lowered.Select(block => block.Select(Source.Original).ToImmutableArray())];
            ImmutableArray<(IOperation Operation, ProgramPoint Point)> points = [
                .. originals.SelectMany((block, ordinal) => block.Select((operation, index) => (operation, new ProgramPoint(this, ordinal, index, index + 1)))),
            ];
            return new(
                originals,
                points.ToLookup(static row => row.Operation, static row => row.Point),
                points.Where(static row => row.Operation is IFlowCaptureReferenceOperation).ToLookup(static row => row.Operation.Syntax, static row => row.Point),
                lowered.SelectMany(static block => block).OfType<IFlowAnonymousFunctionOperation>().ToLookup(static ISymbol (lambda) => lambda.Symbol, SymbolEqualityComparer.Default));
        }

        private static IEnumerable<IOperation> InEvaluationOrder(IOperation root)
            => Iterate(new Walk([(root, false)], Evaluated: null), static walk => walk.Next()).Select(static walk => walk.Evaluated).OfType<IOperation>();

        private sealed record Walk(ImmutableStack<(IOperation Operation, bool Expanded)> Pending, IOperation? Evaluated) {
            internal Walk? Next() => Pending.IsEmpty ? null : Visit(Pending.Peek());

            private Walk Visit((IOperation Operation, bool Expanded) top)
                => top.Expanded
                    ? new(Pending.Pop(), top.Operation)
                    : new(top.Operation.ChildOperations.Reverse().Aggregate(Pending.Pop().Push((top.Operation, true)), static (stack, child) => stack.Push((child, false))), Evaluated: null);
        }
    }

    internal sealed class SourceOperations(ImmutableArray<IOperation> operations) {
        private readonly ImmutableArray<IOperation> _operations = operations;

        internal bool HasNestedFunctions { get; } = operations.Any(static operation => operation is IAnonymousFunctionOperation or ILocalFunctionOperation);

        internal ILookup<ISymbol, IOperation> Writes
            => field ??= _operations.SelectMany(static operation => AssignedVariables(operation).Select(variable => (Variable: variable, Write: operation)))
                .ToLookup(static row => row.Variable, static row => row.Write, SymbolEqualityComparer.Default);

        internal ILookup<ISymbol, IOperation> Reads
            => field ??= _operations.Where(static operation => Variable(operation) is not null && !IsWriteOnly(operation) && !IsInside<INameOfOperation>(operation))
                .ToLookup(static operation => Variable(operation)!, SymbolEqualityComparer.Default);

        internal ILookup<ISymbol, IOperation> Calls
            => field ??= _operations
                .Where(static operation => TargetSymbol(operation) is IMethodSymbol { MethodKind: MethodKind.LocalFunction } && !IsInside<INameOfOperation>(operation))
                .ToLookup(static operation => OriginalDeclaration(TargetSymbol(operation)!), SymbolEqualityComparer.Default);

        private ILookup<(SyntaxNode Syntax, OperationKind Kind), IOperation> BySyntax => field ??= _operations.ToLookup(static operation => (operation.Syntax, LoweredKind(operation.Kind)));

        internal IOperation Original(IOperation lowered)
            => BySyntax[(lowered.Syntax, LoweredKind(lowered.Kind))].FirstOrDefault(operation => operation.Kind != lowered.Kind
                || (SymbolEqualityComparer.Default.Equals(SymbolOf(operation), SymbolOf(lowered)) && SymbolEqualityComparer.Default.Equals(operation.Type, lowered.Type))) ?? lowered;

        private static OperationKind LoweredKind(OperationKind kind)
            => kind switch {
                OperationKind.AnonymousFunction => OperationKind.FlowAnonymousFunction,
                OperationKind.VariableDeclarator or OperationKind.CoalesceAssignment => OperationKind.SimpleAssignment,
                _ => kind,
            };

        private static ISymbol? SymbolOf(IOperation operation) => TargetSymbol(operation) ?? Variable(operation) ?? (operation as IArgumentOperation)?.Parameter;
    }

    internal sealed record Layout(
        ImmutableArray<ImmutableArray<IOperation>> Operations, ILookup<IOperation, ProgramPoint> Points, ILookup<SyntaxNode, ProgramPoint> CaptureReads,
        ILookup<ISymbol, IFlowAnonymousFunctionOperation> Lambdas);

    internal sealed class ReachingWrites {
        private readonly Graph _graph;

        private readonly ILookup<object, (IOperation? Write, BigInteger Bit)>? _writes;

        private readonly ImmutableArray<ImmutableArray<Transfer>> _transfers;

        private readonly ConcurrentDictionary<(IOperation Site, object Key), (ImmutableArray<IOperation> Writes, bool FromEntry)> _results = new();

        private readonly ImmutableDictionary<Step, BigInteger> _entryBits;

        internal ReachingWrites(Graph graph, Func<IOperation, IEnumerable<object>> keys, CancellationToken token) {
            token.ThrowIfCancellationRequested();
            _graph = graph;
            ImmutableArray<(object Key, IOperation? Write, int Block, int Index)> writes = [
                .. graph.Layout.Operations.SelectMany((block, ordinal) => block.SelectMany((operation, index) => keys(operation).Select(key => (key, operation, ordinal, index)))),
            ];
            if (writes.IsEmpty) {
                _transfers = [];
                _entryBits = [];
                return;
            }

            ImmutableArray<(object Key, IOperation? Write, int Block, int Index, BigInteger Bit)> rows = [
                .. writes.Select(static row => row.Key).Distinct().Select(static key => (Key: key, Write: (IOperation?)null, Block: -1, Index: -1)).Concat(writes)
                    .Select(static (row, ordinal) => (row.Key, row.Write, row.Block, row.Index, BigInteger.One << (ordinal + 1))),
            ];
            _writes = rows.ToLookup(static row => row.Key, static row => (row.Write, row.Bit));
            ImmutableDictionary<object, BigInteger> masks = _writes.ToImmutableDictionary(static group => group.Key,
                static group => group.Aggregate(BigInteger.Zero, static (mask, row) => mask | row.Bit));
            ILookup<(int Block, int Index), Transfer> transfers = rows.Where(static row => row.Write is not null)
                .ToLookup(static row => (row.Block, row.Index), row => new Transfer(masks[row.Key], row.Bit));
            ImmutableArray<Transfer> TransfersOf(ImmutableArray<IOperation> block, int ordinal)
                => [
                    .. Iterate(new Prefix(0, default), prefix => prefix.Length < block.Length
                        ? new Prefix(prefix.Length + 1, transfers[(ordinal, prefix.Length)].Aggregate(prefix.Transfer, static (first, second) => first.Then(second)))
                        : null).Select(static prefix => prefix.Transfer),
                ];

            _transfers = [.. graph.Layout.Operations.Select(TransfersOf)];
            ImmutableArray<Transfer> exceptions = [
                .. graph.Layout.Operations.Select((block, ordinal) => block.Select(static (operation, index) => (Operation: operation, Index: index))
                    .Where(static row => Raises(row.Operation) || row.Operation is IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out })
                    .Aggregate(new Transfer(BigInteger.MinusOne, BigInteger.Zero), (joined, row) => joined.Join(_transfers[ordinal][row.Index]))),
            ];
            _entryBits = Iterate(
                    new Propagation(
                        ImmutableDictionary<Step, BigInteger>.Empty.Add(graph.Entry, rows.Where(static row => row.Write is null).Aggregate(BigInteger.One, static (bits, row) => bits | row.Bit)),
                        [graph.Entry],
                        [graph.Entry]),
                    state => state.Next((step, edge) => edge.IsException ? exceptions[step.Block] : _transfers[step.Block][^1], token))
                .Last().EntryBits;
        }

        internal (ImmutableArray<IOperation> Writes, bool FromEntry) At(IOperation site, object key)
            => _results.TryGetValue((site, key), out (ImmutableArray<IOperation> Writes, bool FromEntry) result) ? result : _results.GetOrAdd((site, key), Find);

        private (ImmutableArray<IOperation> Writes, bool FromEntry) Find((IOperation Site, object Key) query) {
            if (_writes is null) return ([], _graph.PointsOf(query.Site).Any(static point => point.Steps.Any()));

            BigInteger reaching = (
                from point in _graph.PointsOf(query.Site)
                from step in point.Steps
                where _entryBits.ContainsKey(step)
                select _transfers[point.Block][point.Index].Apply(_entryBits[step]))
                .Aggregate(BigInteger.Zero, static (union, bits) => union | bits);
            ImmutableArray<(IOperation? Write, BigInteger Bit)> writes = [.. _writes[query.Key].DefaultIfEmpty((null, BigInteger.One)).Where(row => !(row.Bit & reaching).IsZero)];
            return ([.. writes.Select(static row => row.Write).OfType<IOperation>().Distinct()], writes.Any(static row => row.Write is null));
        }

        private sealed record Prefix(int Length, Transfer Transfer);

        private sealed record Propagation(ImmutableDictionary<Step, BigInteger> EntryBits, ImmutableQueue<Step> Pending, ImmutableHashSet<Step> Queued) {
            internal Propagation? Next(Func<Step, Edge, Transfer> transfer, CancellationToken token)
                => Pending.IsEmpty ? null : token.IsCancellationRequested ? throw new OperationCanceledException(token) : Visit(Pending.Peek(), transfer);

            private Propagation Visit(Step step, Func<Step, Edge, Transfer> transfer)
                => step.Successors.Aggregate(this with { Pending = Pending.Dequeue(), Queued = Queued.Remove(step) },
                    (current, edge) => current.Reach(edge.To, transfer(step, edge).Apply(current.EntryBits[step])));

            private Propagation Reach(Step target, BigInteger bits)
                => (bits & ~EntryBits.GetValueOrDefault(target)).IsZero
                    ? this
                    : new(
                        EntryBits.SetItem(target, EntryBits.GetValueOrDefault(target) | bits),
                        Queued.Contains(target) ? Pending : Pending.Enqueue(target),
                        Queued.Add(target));
        }
    }

    private readonly record struct Transfer(BigInteger Kill, BigInteger Gen) {
        internal Transfer Then(Transfer next) => new(Kill | next.Kill, (Gen & ~next.Kill) | next.Gen);

        internal Transfer Join(Transfer other) => new(Kill & other.Kill, Gen | other.Gen);

        internal BigInteger Apply(BigInteger bits) => (bits & ~Kill) | Gen;
    }

    internal sealed record Step(Graph Graph, int Block, Frame? Within) {
        internal ImmutableArray<IOperation> Operations => Graph.Layout.Operations[Block];

        internal bool IsExit => Block == Graph.Layout.Operations.Length - 1;

        internal ImmutableArray<Edge> Successors => Graph.Successors(this);
    }

    internal sealed record Frame(Step? Next, ControlFlowRegion? Unwinding, Frame? Outer, bool IsExplicit);

    internal sealed record Edge(Step To, bool IsException, IOperation? Condition, bool Outcome);

    internal readonly record struct ProgramPoint(Graph Graph, int Block, int Index, int Next) {
        internal IEnumerable<Step> Steps => Graph.StepsByBlock[Block].Where(static step => step.Within != s_uncaught);
    }

    private sealed record OperationRun(Step Step, int Index, int Length, int Depth, bool StopsAtNested, bool CanRaise) {
        internal IEnumerable<IOperation> Operations => Step.Operations.Skip(Index).Take(Length);

        internal bool EndsBlock => Index + Length == Step.Operations.Length;
    }
}
