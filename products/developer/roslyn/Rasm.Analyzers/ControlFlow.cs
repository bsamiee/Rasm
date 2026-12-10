using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ControlFlow {
    private static readonly ConditionalWeakTable<Compilation, ControlFlow> s_compilations = new();
    private readonly ConcurrentDictionary<SyntaxNode, ControlFlowGraph?> _graphs = [];
    private readonly ConcurrentDictionary<ControlFlowGraph, Scope> _scopes = [];

    internal static ControlFlow For(Compilation compilation) => s_compilations.GetValue(compilation, static _ => new());

    internal static Value At(IOperation operation) => new(operation, default);

    internal ImmutableArray<Value> Evaluations(IOperation operation, CancellationToken token) => Find(operation, token) switch {
        { } scope => [.. scope.Positions[operation.Syntax.Span].SelectMany(position => scope.StatesByBlock[position.Block])
            .Distinct().Select(state => new Value(operation, (scope, state)))],
        null => [At(operation)],
    };

    internal ImmutableArray<Optional<Value>> Values(Value read, CancellationToken token) =>
        (read.Context?.Scope ?? Find(read.Operation, token), Variable(read.Operation)) switch {
            ( { } scope, var symbol) => scope.Values.GetOrAdd((read.Operation, read.Context?.State), held => Reached(scope, held.Operation, held.State, current => (current, read.Operation) switch {
                (IFlowCaptureOperation capture, IFlowCaptureReferenceOperation reference) when capture.Id.Equals(reference.Id) => capture.Value,
                _ => Definition(current, symbol),
            }, token)),
            (null, _) => [default],
        };

    internal ImmutableArray<Optional<Value>> Values(Value read, ImmutableArray<IInvocationOperation> calls, CancellationToken token) =>
        calls.Reverse().Aggregate(Values(read, token), (definitions, call) => (Variable(read.Operation), definitions.All(static definition => definition.HasValue)) switch {
            ( { } symbol, false) => [.. definitions.Where(static definition => definition.HasValue), .. Find(call, token) switch {
                { } scope => scope.Symbols.GetOrAdd(symbol, static _ => []).GetOrAdd(call, operation => Reached(scope, operation, default, current => Definition(current, symbol), token)),
                null => [default],
            }],
            _ => definitions,
        });

    internal bool Precedes(IOperation first, IOperation last, IOperation within, CancellationToken token) {
        IEnumerable<(int Block, int Before)> Positions(Scope held, IOperation operation) =>
            held == Find(operation switch { IAnonymousFunctionOperation { Parent: { } parent } => parent, _ => operation }, token) ? held.Located(operation)
                : Ancestor<IAnonymousFunctionOperation>(operation, static _ => true) switch { { } outer => Positions(held, outer), null => [] };
        return Find(within, token) is { } scope && Positions(scope, first).ToImmutableArray() is var origins && scope.Reaches(
            from position in Positions(scope, last) from state in scope.StatesByBlock[position.Block] select (state, position.Before),
            (state, before) => (origins.Any(origin => origin.Block == scope.States[state].Block && origin.Before < before), state), token).Any();
    }

    internal static IEnumerable<T> Trace<TNode, T>(
        IEnumerable<TNode> seeds, Func<TNode, (IEnumerable<TNode> Next, IEnumerable<T> Found)> step, bool depthFirst, CancellationToken token) {
        HashSet<TNode> visited = [];
        LinkedList<TNode> pending = new(seeds);
        while ((depthFirst ? pending.Last : pending.First) is { Value: var current } node) {
            token.ThrowIfCancellationRequested();
            pending.Remove(node);
            if (!visited.Add(current)) continue;
            (IEnumerable<TNode> next, IEnumerable<T> found) = step(current);
            foreach (T item in found) yield return item;
            foreach (TNode child in next) pending.AddLast(child);
        }
    }

    internal ImmutableArray<Optional<Value>> Sources(Value value, CancellationToken token) =>
        value.Operation switch {
            IConversionOperation { OperatorMethod: null } conversion => [value.With(conversion.Operand)],
            IDelegateCreationOperation creation => [value.With(creation.Target)],
            IParenthesizedOperation parenthesized => [value.With(parenthesized.Operand)],
            ISimpleAssignmentOperation assignment => [value.With(assignment.Value)],
            IConditionalOperation { WhenFalse: { } otherwise } conditional => [value.With(conditional.WhenTrue), value.With(otherwise)],
            ICoalesceOperation coalesce => [value.With(coalesce.Value), value.With(coalesce.WhenNull)],
            ISwitchExpressionOperation expression => [.. expression.Arms.Select(arm => value.With(arm.Value))],
            ILocalReferenceOperation or IParameterReferenceOperation or IFlowCaptureReferenceOperation => Values(value, token),
            _ => [default],
        };

    internal ImmutableArray<ISymbol> Targets(Value value, CancellationToken token) =>
        [.. Trace<Value, ISymbol?>([value], current => Sources(current, token) switch {
            var sources => (sources.Where(static source => source.HasValue).Select(static source => source.Value), sources.All(static source => source.HasValue) ? [] : [
                current.Operation switch {
                    IAnonymousFunctionOperation function => function.Symbol,
                    IFlowAnonymousFunctionOperation function => function.Symbol,
                    IMethodReferenceOperation method => method.Method,
                    IParameterReferenceOperation parameter => parameter.Parameter.OriginalDefinition,
                    _ => null,
                },
            ]),
        }, depthFirst: false, token).OfType<ISymbol>().Distinct(SymbolEqualityComparer.Default)];

    internal bool Guarded(IOperation operation, Func<Value, bool, bool> guards, CancellationToken token) =>
        operation.Parent is { } parent && ((Find(parent, token) is { } scope
            && (operation switch { IAnonymousFunctionOperation => scope.Located(operation), _ => scope.Positions[operation.Syntax.Span] })
                .Select(static point => point.Block).ToImmutableArray() is { IsEmpty: false } blocks && !blocks.Any(scope.Open(guards, token).Contains))
            || (Ancestor<IAnonymousFunctionOperation>(operation, static _ => true) is { } outer && Guarded(outer, guards, token)));

    private Scope? Find(IOperation operation, CancellationToken token) {
        static bool Owns(IOperation held) => held is { Parent: null } or IAnonymousFunctionOperation or ILocalFunctionOperation;
        ControlFlowGraph? Graph(IOperation owner) => _graphs.GetOrAdd(owner.Syntax, syntax => (owner, Ancestor<IOperation>(owner, Owns) is { } outer ? Graph(outer) : null) switch {
            (ILocalFunctionOperation function, { } enclosing) => enclosing.GetLocalFunctionControlFlowGraph(function.Symbol, token),
            (IAnonymousFunctionOperation function, { } enclosing) => enclosing.GetAnonymousFunctionControlFlowGraph(
                enclosing.Blocks.SelectMany(static block => block.Operations.Append(block.BranchValue).OfType<IOperation>())
                    .SelectMany(static body => body.DescendantsAndSelf()).OfType<IFlowAnonymousFunctionOperation>()
                    .Single(candidate => SymbolEqualityComparer.Default.Equals(candidate.Symbol, function.Symbol)), token),
            (ILocalFunctionOperation or IAnonymousFunctionOperation, null) => null,
            _ => ControlFlowGraph.Create(syntax, owner.SemanticModel!, token),
        });
        return Graph(Owns(operation) ? operation : Ancestor<IOperation>(operation, Owns)!) switch { { } graph => _scopes.GetOrAdd(graph, held => new Scope(held, token)), null => null };
    }

    private static ImmutableArray<Optional<Value>> Reached(Scope scope, IOperation at, int? context, Func<IOperation, IOperation?> definition, CancellationToken token) =>
        [.. scope.Reaches<Value?>(
            from position in scope.Located(at) from state in scope.StatesByBlock[position.Block] where state == (context ?? state) select (state, position.Before),
            (state, before) => (Enumerable.Range(1, before).Select(back => definition(scope.Events[scope.States[state].Block][before - back])).FirstOrDefault(static value => value is not null), scope.Predecessors.Contains(state)) switch {
                ({ } assigned, _) => (true, new Value(assigned, (scope, state))),
                (null, false) => (true, null),
                _ => (false, null),
            }, token).Distinct().Select(static value => value switch { { } held => new Optional<Value>(held), null => default })];

    private static IOperation? Definition(IOperation current, ISymbol? symbol) => current switch {
        ISimpleAssignmentOperation assignment when Same(Variable(assignment.Target), symbol) => assignment.Value,
        ICompoundAssignmentOperation assignment when Same(Variable(assignment.Target), symbol) => assignment,
        IIncrementOrDecrementOperation changed when Same(Variable(changed.Target), symbol) => changed,
        IDeconstructionAssignmentOperation assignment when assignment.Target.DescendantsAndSelf().Any(target => Same(Variable(target), symbol)) => assignment,
        IInvocationOperation or IObjectCreationOperation => current.ChildOperations.OfType<IArgumentOperation>()
            .FirstOrDefault(argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out && Same(Variable(argument.Value), symbol)),
        _ => null,
    };

    internal sealed record Value(IOperation Operation, (Scope Scope, int State)? Context) {
        internal IOperation Operation { get; } = Operation;

        internal (Scope Scope, int State)? Context { get; } = Context;

        internal Value With(IOperation child) => new(child, Context);

        internal bool Originates(Value source, CancellationToken token) =>
            Operation.Syntax.SyntaxTree == source.Operation.Syntax.SyntaxTree && Operation.Syntax.Span == source.Operation.Syntax.Span
            && (source.Context, Context) switch {
                (null, _) => true,
                ( { } origin, { } at) when at.Scope == origin.Scope =>
                    at.Scope.Reaches([(at.State, at.Scope.Events[at.Scope.States[at.State].Block].Length)], (state, _) => (state == origin.State, state), token).Any(),
                _ => false,
            };
    }

    internal sealed class Scope {
        private readonly ControlFlowGraph _graph;

        internal Scope(ControlFlowGraph graph, CancellationToken token) {
            _graph = graph;
            Events = [.. graph.Blocks.Select(block => ImmutableArray.CreateRange(Trace<IOperation, IOperation>(
                block.Operations.Append(block.BranchValue).OfType<IOperation>(), static held => (held.ChildOperations, [held]), depthFirst: true, token).Reverse()))];
            Positions = Events.SelectMany(static (events, block) => events.Select((value, before) => (value.Syntax.Span, Block: block, Before: before)))
                .ToLookup(static point => point.Span, static point => (point.Block, point.Before));
            List<(int Block, int? Continuation)> states = [];
            ConcurrentDictionary<(int Block, int? Continuation), int> indexes = [];
            HashSet<int> reached = [];
            HashSet<int> blocks = [];
            int State(int block, int? continuation) => indexes.GetOrAdd((block, continuation), added => {
                states.Add(added);
                return states.Count - 1;
            });
            Predecessors = (
                from seed in graph.Blocks
                where seed.IsReachable && !blocks.Contains(seed.Ordinal)
                from edge in Trace<int, (int State, int Next)>([State(seed.Ordinal, default)], state => {
                    (int ordinal, int? continuation) = states[state];
                    reached.Add(state);
                    blocks.Add(ordinal);
                    ImmutableArray<int> next = [..
                        from branch in new[] { graph.Blocks[ordinal].FallThroughSuccessor, graph.Blocks[ordinal].ConditionalSuccessor }
                        from entered in (branch, continuation) switch {
                            ({ Semantics: ControlFlowBranchSemantics.StructuredExceptionHandling }, { } resumed) => new[] { resumed },
                            ({ Destination: { IsReachable: true } destination, FinallyRegions: var regions }, _) =>
                                [regions.Reverse().Aggregate(State(destination.Ordinal, continuation), (exit, region) => State(region.FirstBlockOrdinal, exit))],
                            _ => [],
                        }
                        select entered];
                    return (next, next.Select(entered => (state, entered)));
                }, depthFirst: false, token)
                select edge).ToLookup(static edge => edge.Next, static edge => edge.State);
            States = [.. states];
            StatesByBlock = reached.ToLookup(state => states[state].Block);
        }

        internal ImmutableArray<ImmutableArray<IOperation>> Events { get; }

        internal ILookup<TextSpan, (int Block, int Before)> Positions { get; }

        internal ImmutableArray<(int Block, int? Continuation)> States { get; }

        internal ILookup<int, int> StatesByBlock { get; }

        internal ILookup<int, int> Predecessors { get; }

        internal ConcurrentDictionary<(IOperation Operation, int? State), ImmutableArray<Optional<Value>>> Values { get; } = [];

        internal ConcurrentDictionary<ISymbol, ConcurrentDictionary<IOperation, ImmutableArray<Optional<Value>>>> Symbols { get; } = new(SymbolEqualityComparer.Default);

        internal IEnumerable<(int Block, int Before)> Located(IOperation operation) =>
            Positions[operation.Syntax.Span].Where(point => (Events[point.Block][point.Before], operation) switch {
                (IFlowAnonymousFunctionOperation created, IAnonymousFunctionOperation function) => SymbolEqualityComparer.Default.Equals(created.Symbol, function.Symbol),
                (var held, _) => held.Kind == operation.Kind,
            });

        internal ImmutableHashSet<int> Open(Func<Value, bool, bool> guards, CancellationToken token) =>
            [.. Trace<BasicBlock, int>([_graph.Blocks[0]], block => (new[] { block.FallThroughSuccessor, block.ConditionalSuccessor }.OfType<ControlFlowBranch>()
                    .Where(branch => !(block is { ConditionKind: not ControlFlowConditionKind.None, BranchValue: { } condition }
                        && StatesByBlock[block.Ordinal].All(state => guards(new Value(condition, (this, state)), branch.IsConditionalSuccessor == (block.ConditionKind is ControlFlowConditionKind.WhenTrue)))))
                    .Select(static branch => branch.Destination).OfType<BasicBlock>()
                    .Concat(from region in Trace<ControlFlowRegion, ControlFlowRegion>([block.EnclosingRegion], static region => (region.EnclosingRegion switch { { } outer => [outer], null => [] }, [region]), depthFirst: false, token)
                            where region.Kind is ControlFlowRegionKind.Try
                            from handler in region.EnclosingRegion!.NestedRegions
                            select _graph.Blocks[handler.FirstBlockOrdinal]),
                [block.Ordinal]), depthFirst: false, token)];

        internal IEnumerable<T> Reaches<T>(IEnumerable<(int State, int Before)> seeds, Func<int, int, (bool Found, T Value)> found, CancellationToken token) =>
            Trace<(int State, int Before), T>(seeds, position => found(position.State, position.Before) switch {
                (true, var value) => ([], [value]),
                _ => (Predecessors[position.State].Select(predecessor => (predecessor, Events[States[predecessor].Block].Length)), []),
            }, depthFirst: false, token);
    }
}
