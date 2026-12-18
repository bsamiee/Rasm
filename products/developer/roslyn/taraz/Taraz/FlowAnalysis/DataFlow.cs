using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DataFlow(DataFlow.Graph graph, CancellationToken token) {
    private static readonly Frame s_unwound = new(Next: null, Unwinding: null, Outer: null, Stated: false);

    private readonly Graph _graph = graph;

    // --- [QUERIES]

    internal ImmutableArray<IOperation> Definitions(IOperation read)
        => read is IFlowCaptureReferenceOperation { Id: var id } ? Holding(read)._graph.Definitions(token).Arriving(read, id).Writes
            : Variable(read) is { } variable ? Incoming(read, variable).Writes
            : [];

    internal ImmutableArray<IOperation> Reads(IOperation write)
        => [.. AssignedVariables(write).SelectMany(variable => _graph.Source.Reads[variable].Where(read => Incoming(read, variable).Writes.Contains(write))).Distinct()];

    internal ImmutableArray<(IOperation Read, Step? Along)> Carries(IOperation write, Step? along) {
        DataFlow flow = Holding(write);
        ImmutableArray<ISymbol> variables = [.. AssignedVariables(write)];
        return [
            .. from variable in variables
                let reads = flow._graph.Source.Reads[variable].ToImmutableHashSet()
                from stretch in flow.Forward(write, along, step => AssignedVariables(step).Contains(variable, SymbolEqualityComparer.Default))
                from read in stretch.Events
                where reads.Contains(read)
                select (read, (Step?)stretch.Step),
            .. from variable in variables
                from read in flow._graph.Source.Reads[variable]
                where Holding(read)._graph != flow._graph && Incoming(read, variable).Writes.Contains(write)
                select (read, (Step?)null),
        ];
    }

    internal ImmutableArray<IOperation> ReachingDefinitions(IOperation value, Func<IOperation, IOperation?>? step = null)
        => [.. TraverseBreadthFirst([(Value: value, Ends: false)], row => row.Ends ? [] : Behind(row.Value, step)).Where(static row => row.Ends).Select(static row => row.Value)];

    internal (ImmutableArray<IOperation> Nearest, bool FromEntry) Before(IOperation use, Func<IOperation, bool> matches)
        => new Reaching(Holding(use)._graph, held => matches(held) ? [matches] : [], token).Arriving(use, matches);

    internal bool Reaches(IOperation start, IOperation use, Func<IOperation, bool> stops, Func<IOperation, bool, bool>? rejected = null) {
        DataFlow scope = Holding(start);
        ImmutableArray<Place> sites = [.. scope._graph.Located(use)];
        return scope.Forward(start, along: null, stops, (_, edge) => edge.Condition is not { } condition
                || !(scope.Contradicted(start, condition, edge.Outcome) || (rejected is not null && scope.Proved(condition, edge.Outcome, rejected))))
            .Any(run => sites.Any(site => site.Block == run.Step.Block && site.Index >= run.Index && site.Index <= run.Index + run.Length));
    }

    internal bool Guarded(IOperation use, Func<IOperation, bool, bool> proves, Func<IOperation, bool>? ensures = null) {
        bool OpenAt(IOperation site) => Holding(site).Open(site, proves) && (ensures is null || Before(site, ensures) is not ( { IsEmpty: false }, false));

        return !TraverseBreadthFirst(
                [(Site: use, Open: OpenAt(use))],
                row => row.Open ? Holding(row.Site)._graph.Runs.Select(site => (Site: site, Open: OpenAt(site))) : [])
            .Any(row => row.Open && Holding(row.Site)._graph.Runs.IsEmpty);
    }

    internal bool Escapes(IOperation open, Func<IOperation, bool> closes, Func<IOperation, bool>? nests = null, Func<IOperation, bool, bool>? rejected = null)
        => Left(open, closes, nests, rejected).Any();

    internal bool Sets(ISimpleAssignmentOperation assignment, IOperation made)
        => assignment.Target is IPropertyReferenceOperation { Instance: var instance }
        && (instance is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ImplicitReceiver }
            ? FirstAncestor<IObjectCreationOperation>(assignment, static _ => true)?.Syntax == made.Syntax
            : instance is not null && ReachingDefinitions(instance).Any(origin => origin.Syntax == made.Syntax));

    internal bool Exits(IOperation open, Func<IOperation, bool> closes, Func<IOperation, bool>? nests = null, Func<IOperation, bool, bool>? rejected = null)
        => Left(open, closes, nests, rejected).Any(static step => step.Within != s_unwound);

    internal DataFlow Holding(IOperation operation)
        => _graph.Laid.Places.Contains(operation) ? this
            : new(
                Iterate(operation.Parent, static held => held.Parent).Where(static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation).Reverse()
                    .Aggregate(_graph.Root, (flow, function) => flow.Nested(function, token)),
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

    private (ImmutableArray<IOperation> Writes, bool FromEntry) Incoming(IOperation read, ISymbol variable) {
        bool Captured(Graph scope) => scope.Outer is not null && !SymbolEqualityComparer.Default.Equals(scope.Function, variable.ContainingSymbol);
        (Graph Scope, ImmutableArray<IOperation> Writes, bool FromEntry) At(IOperation site) {
            Graph scope = Holding(site)._graph;
            (ImmutableArray<IOperation> writes, bool open) = scope.Definitions(token).Arriving(site, variable);
            return (scope, writes, open);
        }

        (Graph home, ImmutableArray<IOperation> writes, bool fromEntry) = At(read);
        if (home.Outer is null && !_graph.Source.Nested) return (writes, fromEntry && variable is IParameterSymbol);

        ImmutableArray<(IOperation Site, Graph Scope, ImmutableArray<IOperation> Writes, bool FromEntry)> sites = [
            .. TraverseBreadthFirst([read], site => At(site) is (var scope, _, true) && Captured(scope) ? scope.Runs : [])
                .Select(site => {
                    (Graph scope, ImmutableArray<IOperation> writes, bool open) = At(site);
                    return (site, scope, writes, open);
                }),
        ];
        ImmutableHashSet<Graph> settled = [.. sites.SelectMany(static row => Iterate(row.Scope, static scope => scope.Outer))];
        return ([
            .. sites.SelectMany(static row => row.Writes)
                .Concat(sites.Skip(1).Where(static row => row.Site is not IInvocationOperation)
                    .SelectMany(row => Holding(row.Site).Forward(row.Site, along: null, static _ => false)).SelectMany(static held => held.Events)
                    .Where(held => AssignedVariables(held).Contains(variable, SymbolEqualityComparer.Default)))
                .Concat(_graph.Source.Writes[variable].Where(write => !settled.Contains(Holding(write)._graph)))
                .Distinct(),
        ], variable is IParameterSymbol && sites.Any(row => row.FromEntry && (!Captured(row.Scope) || row.Scope.Runs.IsEmpty)));
    }

    private IEnumerable<(IOperation Value, bool Ends)> Behind(IOperation held, Func<IOperation, IOperation?>? step) {
        IEnumerable<(IOperation Value, bool Ends)> Through(params ImmutableArray<IOperation> values)
            => values.Where(static value => SkipConversions(value) is not IThrowOperation).Select(static value => (value, false));
        IEnumerable<(IOperation Value, bool Ends)> Ended() => [step?.Invoke(held) is { } moved ? (moved, false) : (held, true)];
        return held switch {
            IConversionOperation { OperatorMethod: null, Operand: var operand } => Through(operand),
            IDelegateCreationOperation { Target: var target } => Through(target),
            IFlowCaptureOperation capture => Through(_graph.Source.Original(capture.Value)),
            IParenthesizedOperation parentheses => Through(parentheses.Operand),
            ITranslatedQueryOperation { Operation: var query } => Through(query),
            ISimpleAssignmentOperation { Value: var value } => Through(value),
            IVariableDeclaratorOperation { Initializer.Value: var value } => Through(value),
            ICoalesceAssignmentOperation { Target: var target, Value: var value } => Through(target, value),
            ICoalesceOperation { Value: var value, WhenNull: var otherwise } => Through(value, otherwise),
            IConditionalAccessOperation { WhenNotNull: var member } => Through(member),
            IPropertyReferenceOperation {
                Instance: { } wrapped,
                Property: { ContainingType.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, Name: nameof(Nullable<>.Value) },
            }
                => Through(wrapped),
            IInvocationOperation {
                Instance: { } wrapped, TargetMethod: { ContainingType.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, Name: nameof(Nullable<>.GetValueOrDefault) },
                Arguments: var given,
            } => Through([wrapped, .. given.Select(static argument => argument.Value)]),
            IConditionalOperation { Condition.ConstantValue: { HasValue: true, Value: bool said }, WhenTrue: var chosen, WhenFalse: { } otherwise }
                => Through(said ? chosen : otherwise),
            IConditionalOperation { WhenTrue: var chosen, WhenFalse: { } otherwise } => Through(chosen, otherwise),
            ISwitchExpressionOperation { Arms: var arms }
                => Through([.. arms.Where(static arm => arm.Guard?.ConstantValue is not { HasValue: true, Value: false }).Select(static arm => arm.Value)]),
            IPatternOperation pattern when MatchedValue(pattern) is { } tested => Through(tested),
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput } when SkipConversions(held) is var tested && tested != held => Through(tested),
            IConditionalAccessInstanceOperation
                when FirstAncestor<IConditionalAccessOperation>(held, access => access.WhenNotNull.DescendantsAndSelf().Contains(held)) is { Operation: var receiver }
                => Through(receiver),
            IFlowCaptureReferenceOperation => Through([.. Definitions(held).OfType<IFlowCaptureOperation>().Select(capture => _graph.Source.Original(capture.Value))]),
            IArgumentOperation { Parameter.RefKind: RefKind.Ref, Value: var passed } => Through(passed).Concat(Ended()),
            _ when Variable(held) is { } variable && Incoming(held, variable) is ( { IsEmpty: false } writes, var open)
                => Through([.. writes.Select(write => Given(write, variable))]).Concat(open ? Ended() : []),
            _ => Ended(),
        };
    }

    private static IOperation Given(IOperation write, ISymbol variable)
        => write is IDeconstructionAssignmentOperation { Target: var target, Value: var value } ? Paired(target, value, variable) ?? write : write;

    private static IOperation? Paired(IOperation target, IOperation value, ISymbol variable)
        => (target, SkipConversions(value)) switch {
            (IDeclarationExpressionOperation { Expression: var declared }, _) => Paired(declared, value, variable),
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, (left, right) => Paired(left, right, variable)).FirstOrDefault(static found => found is not null),
            _ => IsSame(Variable(target), variable) ? value : null,
        };

    // --- [PATHS]

    private IEnumerable<Step> Left(IOperation open, Func<IOperation, bool> closes, Func<IOperation, bool>? nests, Func<IOperation, bool, bool>? rejected = null) {
        bool Failed(IOperation condition, bool outcome)
            => rejected is not null ? Proved(condition, outcome, rejected)
                : open.Type?.SpecialType is SpecialType.System_Boolean && Proved(condition, outcome, (tested, success) => !success && tested == open);

        return Holding(open).Forward(open, along: null, closes, (_, edge) => edge.Condition is not { } condition
                || !(Contradicted(open, condition, edge.Outcome) || Failed(condition, edge.Outcome)), nests)
            .Select(static held => held.Step).Where(static step => step.Leaves);
    }

    private IEnumerable<Stretch> Forward(IOperation site, Step? along, Func<IOperation, bool> stops, Func<Step, Edge, bool>? passes = null, Func<IOperation, bool>? nests = null) {
        int limit = nests is null ? 0 : _graph.Laid.Events.Sum(static block => block.Length);

        Stretch Stretched(Step step, int index, int depth = 0) {
            token.ThrowIfCancellationRequested();
            ImmutableArray<IOperation> run = [.. step.Events.Skip(index).TakeWhile(held => !stops(held) && nests?.Invoke(held) is not true)];
            IOperation? stop = step.Events.ElementAtOrDefault(index + run.Length);
            bool nested = stop is not null && nests?.Invoke(stop) is true;
            return new(step, index, run.Length, depth, nested,
                (nested && Raises(stop!)) || run.Any(held => Raises(held) && stop?.Syntax.Span.Contains(held.Syntax.Span) is not true));
        }

        return TraverseBreadthFirst(
            from place in _graph.Located(site)
            from step in place.Steps
            where along is null || (step.Graph == along.Graph && step.Within == along.Within)
            select Stretched(step, place.Next),
            held => held.Step.Leading.Where(edge => edge.Raised ? held.Raising : held.Finished && passes?.Invoke(held.Step, edge) is not false)
                .Select(edge => Stretched(edge.To, 0, held.Depth))
                .Concat(!held.Finished && (held.Nested || held.Depth > 0)
                    ? [Stretched(held.Step, held.Index + held.Length + 1, held.Nested ? Math.Min(limit, held.Depth + 1) : held.Depth - 1)]
                    : []));
    }

    private bool Open(IOperation use, Func<IOperation, bool, bool> proves) {
        ImmutableHashSet<int> blocks = [.. _graph.Located(use).Select(static place => place.Block)];
        return blocks.IsEmpty || TraverseBreadthFirst(
                [_graph.Entry],
                step => step.Leading.Where(edge => edge.Condition is not { } condition || !Proved(condition, edge.Outcome, proves)).Select(static edge => edge.To))
            .Any(step => blocks.Contains(step.Block));
    }

    private bool Proved(IOperation condition, bool outcome, Func<IOperation, bool, bool> proves)
        => proves(condition, outcome) || SkipConversions(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => Proved(operand, !outcome, proves),
            IBinaryOperation {
                OperatorKind: (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr) and var joined,
                OperatorMethod: null, LeftOperand: var left, RightOperand: var right,
            } => outcome == (joined is BinaryOperatorKind.ConditionalAnd)
                ? Proved(left, outcome, proves) || Proved(right, outcome, proves)
                : Proved(left, outcome, proves) && Proved(right, outcome, proves),
            IBinaryOperation {
                OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var compared, OperatorMethod: null,
                LeftOperand: { Type.SpecialType: SpecialType.System_Boolean } left, RightOperand: { Type.SpecialType: SpecialType.System_Boolean } right,
            } when (left.ConstantValue.HasValue ? (left, right) : (right, left)) is ( { ConstantValue: { HasValue: true, Value: bool said } }, var tested)
                => Proved(tested, outcome == said == (compared is BinaryOperatorKind.Equals), proves),
            IIsPatternOperation { Pattern: var pattern } => Held(pattern, outcome, proves),
            { } held when Variable(held) is not null
                => ReachingDefinitions(held).RemoveAll(origin => origin.ConstantValue is { HasValue: true, Value: bool known } && known != outcome) is { IsEmpty: false } origins
                    && origins.All(origin => origin.Syntax.Span.End <= held.Syntax.SpanStart && Proved(origin, outcome, proves)),
            _ => false,
        };

    private bool Held(IPatternOperation pattern, bool outcome, Func<IOperation, bool, bool> proves)
        => proves(pattern, outcome) || pattern switch {
            INegatedPatternOperation { Pattern: var negated } => Held(negated, !outcome, proves),
            IBinaryPatternOperation { OperatorKind: var joined, LeftPattern: var left, RightPattern: var right } => outcome == (joined is BinaryOperatorKind.And)
                ? Held(left, outcome, proves) || Held(right, outcome, proves)
                : Held(left, outcome, proves) && Held(right, outcome, proves),
            IRecursivePatternOperation { DeconstructionSubpatterns: var positions, PropertySubpatterns: var parts }
                => outcome && positions.Concat(parts.Select(static part => part.Pattern)).Any(part => Held(part, outcome, proves)),
            IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool said } }
                => MatchedValue(pattern) is { Type.SpecialType: SpecialType.System_Boolean } tested && Proved(tested, outcome == said, proves),
            _ => false,
        };

    private bool Contradicted(IOperation open, IOperation condition, bool outcome)
        => IsSideEffectFree(condition)
        && condition.DescendantsAndSelf().Select(Variable).OfType<ISymbol>().All(variable => !_graph.Source.Writes[variable].Skip(variable is ILocalSymbol ? 1 : 0).Any())
        && Guarded(open, (held, said) => said != outcome && OperationShape.Equivalent(held, condition));

    // --- [IDENTITY]

    internal IEnumerable<IOperation> Copies(IOperation source)
        => TraverseBreadthFirst([source], value => ExplicitParent(value) switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declaration } => Reads(declaration),
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation } assignment
                when assignment.Value == value || SkipConversions(assignment.Value) == value
                => Reads(assignment),
            IConversionOperation { OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } } converted => [converted],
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
                IMemberReferenceOperation { Instance: { } owner, Member: var member } => Identity(owner) is { IsEmpty: false } held ? held.Add(member) : [],
                _ => Variable(origin) is { } variable ? [variable] : [origin.Syntax],
            }
            : [];

    internal static bool SameIdentity(ImmutableArray<object> left, ImmutableArray<object> right)
        => !left.IsEmpty && left.Length == right.Length && left.Zip(right, static (one, other) => (one, other) switch {
            (ISymbol symbol, ISymbol held) => SymbolEqualityComparer.Default.Equals(symbol, held),
            _ => Equals(one, other),
        }).All(static same => same);

    // --- [CONDITIONS]

    internal static (IOperation Left, IOperation Right, bool Equal)? Compared(IOperation operation, ImmutableArray<ISymbol> equalities)
        => SkipConversions(operation) switch {
            IBinaryOperation { OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var kind, LeftOperand: var left, RightOperand: var right }
                => (left, right, kind is BinaryOperatorKind.Equals),
            IInvocationOperation call when OverridesOrImplements(call.TargetMethod, held => IsOneOf(held, equalities))
                && (call.Instance ?? Argument(call, 0)) is { } left && Argument(call, call.Instance is null ? 1 : 0) is { } right
                => (left, right, true),
            _ => null,
        };

    internal static (IOperation Value, bool Active)? UndoState(IOperation condition, bool outcome)
        => SkipConversions(condition) switch {
            IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                => (left.ConstantValue.Value, kind, right.ConstantValue.Value) switch {
                    (_, BinaryOperatorKind.Equals or BinaryOperatorKind.LessThanOrEqual, 0u or 0)
                        or (_, BinaryOperatorKind.LessThan, 1u or 1) => (left, !outcome),
                    (_, BinaryOperatorKind.NotEquals or BinaryOperatorKind.GreaterThan, 0u or 0)
                        or (_, BinaryOperatorKind.GreaterThanOrEqual, 1u or 1) => (left, outcome),
                    (0u or 0, BinaryOperatorKind.Equals or BinaryOperatorKind.GreaterThanOrEqual, _)
                        or (1u or 1, BinaryOperatorKind.GreaterThan, _) => (right, !outcome),
                    (0u or 0, BinaryOperatorKind.NotEquals or BinaryOperatorKind.LessThan, _)
                        or (1u or 1, BinaryOperatorKind.LessThanOrEqual, _) => (right, outcome),
                    _ => null,
                },
            IIsPatternOperation { Value: var tested, Pattern: var pattern }
                when (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern)
                    is IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0u or 0 } }
                => (tested, outcome == (pattern is INegatedPatternOperation)),
            _ => null,
        };

    // --- [MODELS]

    internal sealed class Graph(ControlFlowGraph graph) {
        private readonly ConcurrentDictionary<IMethodSymbol, Graph> _nested = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<Step, ImmutableArray<Edge>> _leading = new();

        private readonly IOperation? _function;

        private Reaching? _definitions;

        private INamedTypeSymbol? ExceptionType => Outer?.ExceptionType ?? (field ??= graph.OriginalOperation.SemanticModel?.Compilation.GetTypeByMetadataName(typeof(Exception).FullName));

        private Graph(ControlFlowGraph graph, Graph outer, IOperation function) : this(graph) => (Outer, _function) = (outer, function);

        internal Graph? Outer { get; }

        internal Graph Root => Outer?.Root ?? this;

        internal Code Source => Outer?.Source ?? (field ??= new(graph.OriginalOperation));

        internal Layout Laid => field ??= Arranged();

        internal Step Entry => new(this, 0, Within: null);

        internal ILookup<int, Step> Walked => field ??= TraverseBreadthFirst([Entry], static step => step.Leading.Select(static edge => edge.To)).ToLookup(static step => step.Block);

        internal Reaching Definitions(CancellationToken token) => _definitions ??= new Reaching(this, Stored, token);

        internal IMethodSymbol? Function
            => _function switch {
                IAnonymousFunctionOperation lambda => lambda.Symbol,
                ILocalFunctionOperation local => local.Symbol,
                _ => null,
            };

        private ImmutableArray<IOperation> Sites
            => _function switch {
                ILocalFunctionOperation { Symbol: var symbol } => [.. Source.Calls[symbol]],
                { } lambda => [lambda],
                _ => [],
            };

        internal ImmutableArray<IOperation> Runs
            => !field.IsDefault ? field : field = _function is IAnonymousFunctionOperation lambda && ExplicitParent(lambda) is IDelegateCreationOperation made
                && ExplicitParent(made) switch {
                    IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: var kept } } => kept,
                    ISimpleAssignmentOperation { Target: ILocalReferenceOperation { Local: var kept } } => kept,
                    _ => null,
                } is { } local && Source.Writes[local].Take(2).ToImmutableArray() is [_]
                ? [.. Source.Reads[local].Select(static read
                    => ExplicitParent(read) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } invoke ? invoke : read)]
                : Sites;

        internal ImmutableArray<Edge> Leading(Step step) => _leading.GetOrAdd(step, Led);

        internal Graph Nested(IOperation function, CancellationToken token)
            => function switch {
                IAnonymousFunctionOperation { Symbol: var symbol } when Laid.Lambdas[symbol].FirstOrDefault() is { } lambda
                    => _nested.GetOrAdd(symbol, _ => new(graph.GetAnonymousFunctionControlFlowGraph(lambda, token), this, function)),
                ILocalFunctionOperation { Symbol: var symbol } when graph.LocalFunctions.Contains(symbol, SymbolEqualityComparer.Default)
                    => _nested.GetOrAdd(symbol, held => new(graph.GetLocalFunctionControlFlowGraph(held, token), this, function)),
                _ => this,
            };

        internal IEnumerable<Place> Located(IOperation operation)
            => Laid.Places.Contains(operation) ? Laid.Places[operation]
                : Laid.Results.Contains(operation.Syntax) ? Laid.Results[operation.Syntax]
                : operation.Parent is null ? [new(this, Laid.Events.Length - 1, Index: 0, Next: 0)]
                : operation.ChildOperations.Reverse().Select(Located).FirstOrDefault(static found => found.Any())?.Select(static place => place with { Index = place.Next }) ?? [];

        private static IEnumerable<object> Stored(IOperation held) => held is IFlowCaptureOperation { Id: var id } ? [id] : AssignedVariables(held);

        private ImmutableArray<Edge> Led(Step step) {
            BasicBlock block = graph.Blocks[step.Block];
            IOperation? condition = block is { ConditionKind: not ControlFlowConditionKind.None, BranchValue: { } value } ? Source.Original(value) : null;
            bool taken = block.ConditionKind is ControlFlowConditionKind.WhenTrue;
            return [
                .. Taken(block.ConditionalSuccessor, step).Select(next => new Edge(next, Raised: false, condition, taken))
                    .Concat(Taken(block.FallThroughSuccessor, step).Select(next => new Edge(next, Raised: false, condition, !taken)))
                    .Where(static edge => edge.Condition?.ConstantValue is not { HasValue: true, Value: bool known } || known == edge.Outcome),
                .. (step.Events.Any(Raises) ? Unwound(block.EnclosingRegion, step.Within, stated: false) : [])
                    .Select(static next => new Edge(next, Raised: true, Condition: null, Outcome: false)),
            ];
        }

        private IEnumerable<Step> Taken(ControlFlowBranch? branch, Step step)
            => branch switch {
                null or { Semantics: ControlFlowBranchSemantics.ProgramTermination or ControlFlowBranchSemantics.Error } => [],
                { Destination: { } target } => [
                    branch.FinallyRegions.Reverse().Aggregate(step with { Block = target.Ordinal }, (next, region)
                        => step with { Block = region.FirstBlockOrdinal, Within = new(next, Unwinding: null, step.Within, Stated: false) }),
                ],
                { Semantics: ControlFlowBranchSemantics.Throw or ControlFlowBranchSemantics.Rethrow } => Unwound(branch.Source.EnclosingRegion, step.Within, stated: true),
                _ => Completed(branch.Source.EnclosingRegion, step.Within),
            };

        private IEnumerable<Step> Completed(ControlFlowRegion region, Frame? within)
            => Iterate(region, static held => held.Kind is ControlFlowRegionKind.Root ? null : held.EnclosingRegion)
                .FirstOrDefault(static held => held.Kind is ControlFlowRegionKind.Finally or ControlFlowRegionKind.Filter) switch {
                { Kind: ControlFlowRegionKind.Filter, EnclosingRegion.EnclosingRegion: var attempt } => Unwound(attempt?.EnclosingRegion, within, stated: false),
                    _ => within switch {
                        { Next: { } next } => [next],
                        { Unwinding: { } attempt } => Unwound(attempt.EnclosingRegion, within.Outer, within.Stated),
                        _ => [],
                    },
                };

        private IEnumerable<Step> Unwound(ControlFlowRegion? region, Frame? within, bool stated)
            => region switch {
                null or { Kind: ControlFlowRegionKind.Root } => [Entry with { Block = graph.Blocks.Length - 1, Within = stated ? null : s_unwound }],
                { Kind: ControlFlowRegionKind.Finally, EnclosingRegion: var attempt } => Unwound(attempt, within?.Outer, stated),
                { Kind: ControlFlowRegionKind.Try, EnclosingRegion: { Kind: ControlFlowRegionKind.TryAndFinally, NestedRegions: [.., var cleanup] } attempt }
                    => [new(this, cleanup.FirstBlockOrdinal, new(Next: null, attempt, within, stated))],
                { Kind: ControlFlowRegionKind.Try, EnclosingRegion: { Kind: ControlFlowRegionKind.TryAndCatch, NestedRegions: var regions } attempt } => [
                    .. regions.Skip(1).Select(handler => new Step(this, handler.FirstBlockOrdinal, within)),
                    .. regions.Any(Absorbs) ? [] : Unwound(attempt.EnclosingRegion, within, stated),
                ],
                { EnclosingRegion: var enclosing } => Unwound(enclosing, within, stated),
            };

        private bool Absorbs(ControlFlowRegion region)
            => region.Kind is ControlFlowRegionKind.Catch
                && (region.ExceptionType is null or { SpecialType: SpecialType.System_Object } || IsSame(region.ExceptionType, ExceptionType));

        private Layout Arranged() {
            ImmutableArray<ImmutableArray<IOperation>> lowered = [
                .. graph.Blocks.Select(static block => block.Operations.Concat(block.BranchValue is { } value ? [value] : []).SelectMany(Evaluated).ToImmutableArray()),
            ];
            ImmutableArray<ImmutableArray<IOperation>> events = [.. lowered.Select(block => block.Select(held => Source.Original(held)).ToImmutableArray())];
            ImmutableArray<(IOperation Event, Place Place)> placed = [
                .. events.SelectMany((block, ordinal) => block.Select((held, index) => (held, new Place(this, ordinal, index, index + 1)))),
            ];
            return new(
                events,
                placed.ToLookup(static row => row.Event, static row => row.Place),
                placed.Where(static row => row.Event is IFlowCaptureReferenceOperation).ToLookup(static row => row.Event.Syntax, static row => row.Place),
                lowered.SelectMany(static block => block).OfType<IFlowAnonymousFunctionOperation>().ToLookup(static ISymbol (held) => held.Symbol, SymbolEqualityComparer.Default));
        }

        private static IEnumerable<IOperation> Evaluated(IOperation root) {
            Stack<IOperation> pending = new([root]);
            Stack<IOperation> evaluated = new();
            while (pending.Count > 0) {
                IOperation held = pending.Pop();
                evaluated.Push(held);
                foreach (IOperation child in held.ChildOperations) pending.Push(child);
            }

            return evaluated;
        }
    }

    internal sealed class Code(IOperation root) {
        private readonly ImmutableArray<IOperation> _held = [.. root.DescendantsAndSelf()];

        private bool? _nested;

        internal bool Nested => _nested ??= _held.Any(static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation);

        internal ILookup<ISymbol, IOperation> Writes
            => field ??= _held.SelectMany(static held => AssignedVariables(held).Select(variable => (Variable: variable, Write: held)))
                .ToLookup(static row => row.Variable, static row => row.Write, SymbolEqualityComparer.Default);

        internal ILookup<ISymbol, IOperation> Reads
            => field ??= _held.Where(static held => Variable(held) is not null && !IsWriteOnly(held) && !IsInside<INameOfOperation>(held))
                .ToLookup(static held => Variable(held)!, SymbolEqualityComparer.Default);

        internal ILookup<ISymbol, IOperation> Calls
            => field ??= _held.Where(static held => TargetSymbol(held) is IMethodSymbol { MethodKind: MethodKind.LocalFunction } && !IsInside<INameOfOperation>(held))
                .ToLookup(static held => OriginalDeclaration(TargetSymbol(held)!), SymbolEqualityComparer.Default);

        private ILookup<(SyntaxNode Syntax, OperationKind Kind), IOperation> Written => field ??= _held.ToLookup(static held => (held.Syntax, Lowered(held.Kind)));

        internal IOperation Original(IOperation lowered)
            => Written[(lowered.Syntax, Lowered(lowered.Kind))].FirstOrDefault(held => held.Kind != lowered.Kind
                || (SymbolEqualityComparer.Default.Equals(Denoted(held), Denoted(lowered)) && SymbolEqualityComparer.Default.Equals(held.Type, lowered.Type))) ?? lowered;

        private static OperationKind Lowered(OperationKind kind)
            => kind switch {
                OperationKind.AnonymousFunction => OperationKind.FlowAnonymousFunction,
                OperationKind.VariableDeclarator or OperationKind.CoalesceAssignment => OperationKind.SimpleAssignment,
                _ => kind,
            };

        private static ISymbol? Denoted(IOperation operation) => TargetSymbol(operation) ?? Variable(operation) ?? (operation as IArgumentOperation)?.Parameter;
    }

    internal sealed record Layout(
        ImmutableArray<ImmutableArray<IOperation>> Events, ILookup<IOperation, Place> Places, ILookup<SyntaxNode, Place> Results,
        ILookup<ISymbol, IFlowAnonymousFunctionOperation> Lambdas);

    internal sealed class Reaching {
        private readonly Graph _graph;

        private readonly ILookup<object, (IOperation? Write, BigInteger Bit)> _rows;

        private readonly ImmutableArray<ImmutableArray<Move>> _prefixes;

        private readonly ConcurrentDictionary<(IOperation Site, object Key), (ImmutableArray<IOperation> Writes, bool FromEntry)> _arrivals = new();

        private readonly Dictionary<Step, BigInteger> _settled = [];

        internal Reaching(Graph graph, Func<IOperation, IEnumerable<object>> keys, CancellationToken token) {
            token.ThrowIfCancellationRequested();
            ImmutableArray<(object Key, IOperation? Write, int Block, int Index)> writes = [
                .. graph.Laid.Events.SelectMany((block, ordinal) => block.SelectMany((held, index) => keys(held).Select(key => (key, held, ordinal, index)))),
            ];
            ImmutableArray<(object Key, IOperation? Write, int Block, int Index, BigInteger Bit)> rows = [
                .. writes.Select(static row => row.Key).Distinct().Select(static key => (Key: key, Write: (IOperation?)null, Block: -1, Index: -1)).Concat(writes)
                    .Select(static (row, ordinal) => (row.Key, row.Write, row.Block, row.Index, BigInteger.One << (ordinal + 1))),
            ];
            _graph = graph;
            _rows = rows.ToLookup(static row => row.Key, static row => (row.Write, row.Bit));
            ImmutableDictionary<object, BigInteger> masks = _rows.ToImmutableDictionary(static group => group.Key,
                static group => group.Aggregate(BigInteger.Zero, static (mask, held) => mask | held.Bit));
            ILookup<(int Block, int Index), Move> moves = rows.Where(static row => row.Write is not null)
                .ToLookup(static row => (row.Block, row.Index), row => new Move(masks[row.Key], row.Bit));
            ImmutableArray<Move> Prefix(ImmutableArray<IOperation> block, int ordinal) {
                ImmutableArray<Move>.Builder prefix = ImmutableArray.CreateBuilder<Move>(block.Length + 1);
                prefix.Add(default);
                for (int index = 0; index < block.Length; index++)
                    prefix.Add(moves[(ordinal, index)].Aggregate(prefix[index], static (before, next) => before.Then(next)));
                return prefix.MoveToImmutable();
            }

            _prefixes = [.. graph.Laid.Events.Select(Prefix)];
            ImmutableArray<Move> exceptions = [
                .. graph.Laid.Events.Select((block, ordinal) => block.Select(static (held, index) => (Held: held, Index: index))
                    .Where(static row => Raises(row.Held) || row.Held is IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out })
                    .Aggregate(new Move(BigInteger.MinusOne, BigInteger.Zero), (raised, row) => raised.Or(_prefixes[ordinal][row.Index]))),
            ];
            _settled[graph.Entry] = rows.Where(static row => row.Write is null).Aggregate(BigInteger.One, static (open, row) => open | row.Bit);
            Queue<Step> pending = new([graph.Entry]);
            while (pending.Count > 0) {
                Step step = pending.Dequeue();
                token.ThrowIfCancellationRequested();
                Move whole = _prefixes[step.Block][^1];
                Move raised = exceptions[step.Block];
                foreach (Edge edge in step.Leading) {
                    BigInteger before = _settled.TryGetValue(edge.To, out BigInteger held) ? held : BigInteger.Zero;
                    BigInteger after = before | (edge.Raised ? raised : whole).Applied(_settled[step]);
                    if (after == before) continue;
                    _settled[edge.To] = after;
                    pending.Enqueue(edge.To);
                }
            }
        }

        internal (ImmutableArray<IOperation> Writes, bool FromEntry) Arriving(IOperation read, object key)
            => _arrivals.TryGetValue((read, key), out (ImmutableArray<IOperation> Writes, bool FromEntry) answer) ? answer : _arrivals.GetOrAdd((read, key), Incoming);

        private (ImmutableArray<IOperation> Writes, bool FromEntry) Incoming((IOperation Site, object Key) query) {
            BigInteger held = (
                from place in _graph.Located(query.Site)
                from step in place.Steps
                where _settled.ContainsKey(step)
                select _prefixes[place.Block][place.Index].Applied(_settled[step]))
                .Aggregate(BigInteger.Zero, static (union, bits) => union | bits);
            ImmutableArray<(IOperation? Write, BigInteger Bit)> arriving = [.. _rows[query.Key].DefaultIfEmpty((null, BigInteger.One)).Where(row => !(row.Bit & held).IsZero)];
            return ([.. arriving.Select(static row => row.Write).OfType<IOperation>().Distinct()], arriving.Any(static row => row.Write is null));
        }
    }

    private readonly record struct Move(BigInteger Kill, BigInteger Gen) {
        internal Move Then(Move next) => new(Kill | next.Kill, (Gen & ~next.Kill) | next.Gen);

        internal Move Or(Move other) => new(Kill & other.Kill, Gen | other.Gen);

        internal BigInteger Applied(BigInteger held) => (held & ~Kill) | Gen;
    }

    internal sealed record Step(Graph Graph, int Block, Frame? Within) {
        internal ImmutableArray<IOperation> Events => Graph.Laid.Events[Block];

        internal bool Leaves => Block == Graph.Laid.Events.Length - 1;

        internal ImmutableArray<Edge> Leading => Graph.Leading(this);
    }

    internal sealed record Frame(Step? Next, ControlFlowRegion? Unwinding, Frame? Outer, bool Stated);

    internal sealed record Edge(Step To, bool Raised, IOperation? Condition, bool Outcome);

    internal readonly record struct Place(Graph Graph, int Block, int Index, int Next) {
        internal IEnumerable<Step> Steps => Graph.Walked[Block].Where(static step => step.Within != s_unwound);
    }

    private sealed record Stretch(Step Step, int Index, int Length, int Depth, bool Nested, bool Raising) {
        internal IEnumerable<IOperation> Events => Step.Events.Skip(Index).Take(Length);

        internal bool Finished => Index + Length == Step.Events.Length;
    }
}
