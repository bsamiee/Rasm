using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Flow(Flow.Graph graph, CancellationToken token) {
    private static readonly Frame s_unwound = new(Next: null, Unwinding: null, Outer: null, Stated: false);

    private readonly Graph _graph = graph;

    // --- [QUERIES]

    internal ImmutableArray<IOperation> Definitions(IOperation read)
        => read is IFlowCaptureReferenceOperation { Id: var id } ? Holding(read)._graph.Defined.Arriving(read, id).Writes
            : Variable(read) is { } variable ? Incoming(read, variable).Writes
            : [];

    internal ImmutableArray<IOperation> Reads(IOperation write)
        => [.. Assigned(write).SelectMany(variable => _graph.Source.Reads[variable].Where(read => Incoming(read, variable).Writes.Contains(write))).Distinct()];

    internal ImmutableArray<(IOperation Read, Pass? Along)> Carries(IOperation write, Pass? along)
        => Holding(write) is var flow && Assigned(write).ToImmutableArray() is { IsEmpty: false } variables
            ? [
                .. flow.Forward(write, along, step => variables.Any(variable => Assigned(step).Contains(variable, SymbolEqualityComparer.Default)))
                    .SelectMany(stretch => stretch.Events.Where(read => variables.Any(variable => flow._graph.Source.Reads[variable].Contains(read))).Select(read => (Read: read, stretch.Step)))
                    .GroupBy(static row => row.Read, static row => row.Step)
                    .Select(static rows => (rows.Key, (Pass?)new Pass([.. rows]))),
                .. Reads(write).Where(read => Holding(read)._graph != flow._graph).Select(static read => (read, (Pass?)null)),
            ]
            : [];

    internal ImmutableArray<IOperation> Origins(IOperation value, Func<IOperation, IOperation?>? step = null)
        => [.. Reached([(Value: value, Ends: false)], row => row.Ends ? [] : Behind(row.Value, step)).Where(static row => row.Ends).Select(static row => row.Value)];

    internal (ImmutableArray<IOperation> Nearest, bool FromEntry) Before(IOperation use, Func<IOperation, bool> matches)
        => new Reaching(Holding(use)._graph, held => matches(held) ? [matches] : []).Arriving(use, matches);

    internal bool Guarded(IOperation use, Func<IOperation, bool, bool> proves)
        => !Reached(
                [(Site: use, Open: Holding(use).Open(use, proves))],
                row => row.Open ? Holding(row.Site)._graph.Sites.Select(site => (Site: site, Open: Holding(site).Open(site, proves))) : [])
            .Any(row => row.Open && Holding(row.Site)._graph.Sites.IsEmpty);

    internal bool Escapes(IOperation open, Func<IOperation, bool> closes) => Left(open, closes).Any();

    internal bool Sets(ISimpleAssignmentOperation assignment, IOperation made)
        => assignment.Target is IPropertyReferenceOperation { Instance: var instance }
        && (instance is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ImplicitReceiver }
            ? Ancestor<IObjectCreationOperation>(assignment, static _ => true)?.Syntax == made.Syntax
            : instance is not null && Origins(instance).Any(origin => origin.Syntax == made.Syntax));

    internal bool Exits(IOperation open, Func<IOperation, bool> closes) => Left(open, closes).Any(static step => step.Within != s_unwound);

    internal Flow Holding(IOperation operation)
        => _graph.Laid.Places.Contains(operation) ? this
            : new(
                Chain(operation.Parent, static held => held.Parent).Where(static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation).Reverse()
                    .Aggregate(_graph.Root, (flow, function) => flow.Nested(function, token)),
                token);

    internal static bool Raises(IOperation operation)
        => operation is IInvocationOperation or IObjectCreationOperation or IPropertyReferenceOperation or IArrayElementReferenceOperation or IArrayCreationOperation
            or IAwaitOperation or IThrowOperation or IConversionOperation { OperatorMethod: not null } or IConversionOperation { IsImplicit: false, IsTryCast: false }
            or IBinaryOperation { OperatorMethod: not null } or IBinaryOperation { OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder }
            or IFieldReferenceOperation { Instance: not (null or IInstanceReferenceOperation) };

    // --- [VALUES]

    private (ImmutableArray<IOperation> Writes, bool FromEntry) Incoming(IOperation read, ISymbol variable) {
        if (variable is ILocalSymbol && _graph.Source.Writes[variable].Take(2).ToImmutableArray() is [var only]) return ([only], false);

        bool Captured(Graph held) => held.Outer is not null && !SymbolEqualityComparer.Default.Equals(held.Function, variable.ContainingSymbol);
        (ImmutableArray<IOperation> Writes, bool FromEntry) Near(IOperation site) => Holding(site)._graph.Defined.Arriving(site, variable);
        bool Supplied(IOperation site) => Captured(Holding(site)._graph) && Near(site).FromEntry;
        ImmutableArray<IOperation> sites = [.. Reached([read], site => Supplied(site) ? Holding(site)._graph.Runs : [])];
        ImmutableArray<Graph> settled = Supplied(read)
            ? [.. sites.Select(site => Holding(site)._graph).Where(held => !Captured(held))]
            : [.. Chain(Holding(read)._graph, static held => held.Outer)];
        return ([
            .. sites.SelectMany(site => Near(site).Writes)
                .Concat(sites.Skip(1).SelectMany(site => Holding(site).Forward(site, along: null, static _ => false)).SelectMany(static held => held.Events)
                    .Where(held => Assigned(held).Contains(variable, SymbolEqualityComparer.Default)))
                .Concat(_graph.Source.Writes[variable].Where(write => !settled.Contains(Holding(write)._graph)))
                .Distinct(),
        ], variable is IParameterSymbol && sites.Any(site => Near(site).FromEntry && (!Captured(Holding(site)._graph) || Holding(site)._graph.Runs.IsEmpty)));
    }

    private IEnumerable<(IOperation Value, bool Ends)> Behind(IOperation held, Func<IOperation, IOperation?>? step) {
        IEnumerable<(IOperation Value, bool Ends)> Through(params ImmutableArray<IOperation> values)
            => values.Where(static value => Stripped(value) is not IThrowOperation).Select(static value => (value, false));
        IEnumerable<(IOperation Value, bool Ends)> Ended() => [step?.Invoke(held) is { } moved ? (moved, false) : (held, true)];
        return held switch {
            IConversionOperation { OperatorMethod: null, Operand: var operand } => Through(operand),
            IDelegateCreationOperation { Target: var target } => Through(target),
            ITranslatedQueryOperation { Operation: var query } => Through(query),
            ISimpleAssignmentOperation { Value: var value } => Through(value),
            IVariableDeclaratorOperation { Initializer.Value: var value } => Through(value),
            ICoalesceAssignmentOperation { Target: var target, Value: var value } => Through(target, value),
            ICoalesceOperation { Value: var value, WhenNull: var otherwise } => Through(value, otherwise),
            IConditionalAccessOperation { WhenNotNull: var member } => Through(member),
            IPropertyReferenceOperation { Instance: { Type.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } wrapped, Property.Name: nameof(Nullable<>.Value) }
                => Through(wrapped),
            IInvocationOperation {
                Instance: { Type.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } wrapped,
                TargetMethod.Name: nameof(Nullable<>.GetValueOrDefault), Arguments: var given,
            } => Through([wrapped, .. given.Select(static argument => argument.Value)]),
            IConditionalOperation { Condition.ConstantValue: { HasValue: true, Value: bool said }, WhenTrue: var chosen, WhenFalse: { } otherwise }
                => Through(said ? chosen : otherwise),
            IConditionalOperation { WhenTrue: var chosen, WhenFalse: { } otherwise } => Through(chosen, otherwise),
            ISwitchExpressionOperation { Arms: var arms } => Through([.. arms.Select(static arm => arm.Value)]),
            IPatternOperation pattern when Tested(pattern) is { } tested => Through(tested),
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
        => (target, Stripped(value)) switch {
            (IDeclarationExpressionOperation { Expression: var declared }, _) => Paired(declared, value, variable),
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, (left, right) => Paired(left, right, variable)).FirstOrDefault(static found => found is not null),
            _ => Same(Variable(target), variable) ? value : null,
        };

    private static IOperation? Tested(IPatternOperation pattern)
        => Chain<IOperation>(pattern, static held => held.Parent is IBinaryPatternOperation or INegatedPatternOperation ? held.Parent : null).Last().Parent switch {
            IIsPatternOperation test => test.Value,
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choice } => choice.Value,
            IPatternCaseClauseOperation { Parent: ISwitchCaseOperation { Parent: ISwitchOperation choice } } => choice.Value,
            IPropertySubpatternOperation part => part.Member,
            _ => null,
        };

    // --- [PATHS]

    private IEnumerable<Step> Left(IOperation open, Func<IOperation, bool> closes) {
        bool Closing(Edge edge) => Reached([edge.To], static step => step.Leading.Select(static next => next.To)).Any(step => step.Events.Any(closes));
        return Holding(open).Forward(open, along: null, closes, (step, edge) => edge.Condition is not { } condition
                || !(Contradicted(open, condition, edge.Outcome)
                    || (condition.DescendantsAndSelf().Any(held => Origins(held).Any(origin => origin.Syntax == open.Syntax)) && !Closing(edge)
                        && step.Leading.Any(other => other.Condition == condition && other.Outcome != edge.Outcome && Closing(other)))))
            .Select(static held => held.Step).Where(static step => step.Leaves);
    }

    private IEnumerable<Stretch> Forward(IOperation site, Pass? along, Func<IOperation, bool> stops, Func<Step, Edge, bool>? passes = null) {
        Stretch Stretched(Step step, int index) {
            ImmutableArray<IOperation> run = [.. step.Events.Skip(index).TakeWhile(held => !stops(held))];
            IOperation? stop = step.Events.ElementAtOrDefault(index + run.Length);
            return new(step, index, run.Length, run.Any(held => Raises(held) && stop?.Syntax.Span.Contains(held.Syntax.Span) is not true));
        }

        return Reached(
            _graph.Located(site).SelectMany(place => (along is { } pass && place.Steps.Any(pass.Holds) ? place.Steps.Where(pass.Holds) : place.Steps).Select(step => Stretched(step, place.Next))),
            held => held.Step.Leading.Where(edge => edge.Raised ? held.Raising : held.Finished && passes?.Invoke(held.Step, edge) is not false).Select(edge => Stretched(edge.To, 0)));
    }

    private bool Open(IOperation use, Func<IOperation, bool, bool> proves) {
        ImmutableHashSet<int> blocks = [.. _graph.Located(use).Select(static place => place.Block)];
        return Reached(
                [_graph.Entry],
                step => step.Leading.Where(edge => edge.Condition is not { } condition || !Proved(condition, edge.Outcome, proves)).Select(static edge => edge.To))
            .Any(step => blocks.Contains(step.Block));
    }

    private bool Proved(IOperation condition, bool outcome, Func<IOperation, bool, bool> proves)
        => proves(condition, outcome) || Stripped(condition) switch {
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
            } when (left.ConstantValue.HasValue ? (left, right) : (right, left)) is ({ ConstantValue: { HasValue: true, Value: bool said } }, var tested)
                => Proved(tested, outcome == said == (compared is BinaryOperatorKind.Equals), proves),
            IIsPatternOperation {
                Value: { Type.SpecialType: SpecialType.System_Boolean } tested,
                Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool said } },
            } => Proved(tested, outcome == said, proves),
            { } held when Variable(held) is not null
                => Origins(held).RemoveAll(origin => origin.ConstantValue is { HasValue: true, Value: bool known } && known != outcome) is { IsEmpty: false } origins
                    && origins.All(origin => origin.Syntax.Span.End <= held.Syntax.SpanStart && Proved(origin, outcome, proves)),
            _ => false,
        };

    private bool Contradicted(IOperation open, IOperation condition, bool outcome)
        => Pure(condition)
        && condition.DescendantsAndSelf().Select(Variable).OfType<ISymbol>().All(variable => !_graph.Source.Writes[variable].Skip(variable is ILocalSymbol ? 1 : 0).Any())
        && Guarded(open, (held, said) => said != outcome && SyntaxFactory.AreEquivalent(held.Syntax, condition.Syntax));

    // --- [MODELS]

    internal sealed class Pass {
        private readonly ImmutableHashSet<Step> _steps;

        internal Pass(ImmutableHashSet<Step> steps) => _steps = steps;

        internal bool Holds(Step step) => _steps.Contains(step);
    }

    internal sealed class Graph(ControlFlowGraph graph) {
        private readonly ConcurrentDictionary<IMethodSymbol, Graph> _nested = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<Step, ImmutableArray<Edge>> _leading = new();

        private readonly IOperation? _function;

        private Graph(ControlFlowGraph graph, Graph outer, IOperation function) : this(graph) => (Outer, _function) = (outer, function);

        internal Graph? Outer { get; }

        internal Graph Root => Outer?.Root ?? this;

        internal Code Source => Outer?.Source ?? (field ??= new(graph.OriginalOperation));

        internal Layout Laid => field ??= Arranged();

        internal Step Entry => new(this, 0, Within: null);

        internal ILookup<int, Step> Walked => field ??= Reached([Entry], static step => step.Leading.Select(static edge => edge.To)).ToLookup(static step => step.Block);

        internal Reaching Defined => field ??= new(this, Stored);

        internal IMethodSymbol? Function
            => _function switch {
                IAnonymousFunctionOperation lambda => lambda.Symbol,
                ILocalFunctionOperation local => local.Symbol,
                _ => null,
            };

        internal ImmutableArray<IOperation> Sites
            => _function switch {
                ILocalFunctionOperation { Symbol: var symbol } => [.. Source.Calls[symbol]],
                { } lambda => [lambda],
                _ => [],
            };

        internal ImmutableArray<IOperation> Runs
            => _function is IAnonymousFunctionOperation lambda && Consumer(lambda) is IDelegateCreationOperation made
                && Consumer(made) switch {
                    IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: var kept } } => kept,
                    ISimpleAssignmentOperation { Target: ILocalReferenceOperation { Local: var kept } } => kept,
                    _ => null,
                } is { } local && Source.Writes[local].Take(2).ToImmutableArray() is [_]
                ? [.. Source.Reads[local]]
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

        private static IEnumerable<object> Stored(IOperation held) => held is IFlowCaptureOperation { Id: var id } ? [id] : Assigned(held);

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
            => Chain(region, static held => held.Kind is ControlFlowRegionKind.Root ? null : held.EnclosingRegion)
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

        private static bool Absorbs(ControlFlowRegion region)
            => region.Kind is ControlFlowRegionKind.Catch
            && region.ExceptionType is null or { SpecialType: SpecialType.System_Object } or { Name: nameof(Exception), BaseType.SpecialType: SpecialType.System_Object };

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

        internal ILookup<ISymbol, IOperation> Writes
            => field ??= _held.SelectMany(static held => Assigned(held).Select(variable => (Variable: variable, Write: held)))
                .ToLookup(static row => row.Variable, static row => row.Write, SymbolEqualityComparer.Default);

        internal ILookup<ISymbol, IOperation> Reads
            => field ??= _held.Where(static held => Variable(held) is not null && !Overwritten(held) && !Inside<INameOfOperation>(held))
                .ToLookup(static held => Variable(held)!, SymbolEqualityComparer.Default);

        internal ILookup<ISymbol, IOperation> Calls
            => field ??= _held.Where(static held => Target(held) is IMethodSymbol { MethodKind: MethodKind.LocalFunction } && !Inside<INameOfOperation>(held))
                .ToLookup(static held => Declaration(Target(held)!), SymbolEqualityComparer.Default);

        private ILookup<(SyntaxNode Syntax, OperationKind Kind), IOperation> Written
            => field ??= _held.ToLookup(static held => (held.Syntax, Lowered(held.Kind)));

        internal IOperation Original(IOperation lowered)
            => Written[(lowered.Syntax, Lowered(lowered.Kind))].FirstOrDefault(held => held.Kind != lowered.Kind
                || (SymbolEqualityComparer.Default.Equals(Denoted(held), Denoted(lowered)) && SymbolEqualityComparer.Default.Equals(held.Type, lowered.Type))) ?? lowered;

        private static OperationKind Lowered(OperationKind kind)
            => kind switch {
                OperationKind.AnonymousFunction => OperationKind.FlowAnonymousFunction,
                OperationKind.VariableDeclarator or OperationKind.CoalesceAssignment => OperationKind.SimpleAssignment,
                _ => kind,
            };

        private static ISymbol? Denoted(IOperation operation) => Target(operation) ?? Variable(operation) ?? (operation as IArgumentOperation)?.Parameter;
    }

    internal sealed record Layout(
        ImmutableArray<ImmutableArray<IOperation>> Events, ILookup<IOperation, Place> Places, ILookup<SyntaxNode, Place> Results,
        ILookup<ISymbol, IFlowAnonymousFunctionOperation> Lambdas);

    internal sealed class Reaching {
        private readonly Graph _graph;

        private readonly ILookup<object, (IOperation? Write, BigInteger Bit)> _rows;

        private readonly ILookup<(int Block, int Index), Move> _moves;

        private readonly Dictionary<Step, BigInteger> _settled = [];

        internal Reaching(Graph graph, Func<IOperation, IEnumerable<object>> keys) {
            ImmutableArray<(object Key, IOperation? Write, int Block, int Index)> writes = [
                .. graph.Laid.Events.SelectMany((block, ordinal) => block.SelectMany((held, index) => keys(held).Select(key => (key, held, ordinal, index)))),
            ];
            ImmutableArray<(object Key, IOperation? Write, int Block, int Index, BigInteger Bit)> rows = [
                .. writes.Select(static row => row.Key).Distinct().Select(static key => (Key: key, Write: (IOperation?)null, Block: -1, Index: -1)).Concat(writes)
                    .Select(static (row, ordinal) => (row.Key, row.Write, row.Block, row.Index, BigInteger.One << (ordinal + 1))),
            ];
            _graph = graph;
            _rows = rows.ToLookup(static row => row.Key, static row => (row.Write, row.Bit));
            _moves = rows.Where(static row => row.Write is not null).ToLookup(
                static row => (row.Block, row.Index),
                row => new Move(_rows[row.Key].Aggregate(BigInteger.Zero, static (mask, held) => mask | held.Bit), row.Bit));
            ImmutableArray<(Move Whole, Move Raised)> blocks = [
                .. graph.Laid.Events.Select((block, ordinal) => block.Select(static (held, index) => (Held: held, Index: index)).Aggregate(
                    (Whole: default(Move), Raised: new Move(BigInteger.MinusOne, BigInteger.Zero)),
                    (moves, row) => (
                        _moves[(ordinal, row.Index)].Aggregate(moves.Whole, static (whole, next) => whole.Then(next)),
                        Raises(row.Held) || row.Held is IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out } ? moves.Raised.Or(moves.Whole) : moves.Raised))),
            ];
            _settled[graph.Entry] = rows.Where(static row => row.Write is null).Aggregate(BigInteger.One, static (open, row) => open | row.Bit);
            Queue<Step> pending = new([graph.Entry]);
            while (pending.Count > 0) {
                Step step = pending.Dequeue();
                (Move whole, Move raised) = blocks[step.Block];
                foreach (Edge edge in step.Leading) {
                    BigInteger before = _settled.TryGetValue(edge.To, out BigInteger held) ? held : BigInteger.Zero;
                    BigInteger after = before | (edge.Raised ? raised : whole).Applied(_settled[step]);
                    if (after == before) continue;
                    _settled[edge.To] = after;
                    pending.Enqueue(edge.To);
                }
            }
        }

        internal (ImmutableArray<IOperation> Writes, bool FromEntry) Arriving(IOperation read, object key) {
            BigInteger held = (
                from place in _graph.Located(read)
                from step in place.Steps
                select Enumerable.Range(0, place.Index).SelectMany(index => _moves[(place.Block, index)]).Aggregate(_settled[step], static (bits, move) => move.Applied(bits)))
                .Aggregate(BigInteger.Zero, static (union, bits) => union | bits);
            ImmutableArray<(IOperation? Write, BigInteger Bit)> arriving = [.. _rows[key].DefaultIfEmpty((null, BigInteger.One)).Where(row => !(row.Bit & held).IsZero)];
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

    private sealed record Stretch(Step Step, int Index, int Length, bool Raising) {
        internal IEnumerable<IOperation> Events => Step.Events.Skip(Index).Take(Length);

        internal bool Finished => Index + Length == Step.Events.Length;
    }
}
