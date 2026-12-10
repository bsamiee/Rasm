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

    internal ImmutableArray<Optional<Value>> Values(Value read, ImmutableArray<IInvocationOperation> calls, CancellationToken token) {
        ISymbol? symbol = Variable(read.Operation);
        ImmutableArray<Optional<Value>> definitions = Values(read, token);
        for (int index = calls.Length - 1; index >= 0 && symbol is not null && definitions.Any(static definition => !definition.HasValue); index--)
            definitions = [.. definitions.Where(static definition => definition.HasValue), .. Find(calls[index], token) switch {
                { } scope => scope.Symbols.GetOrAdd(symbol, static _ => []).GetOrAdd(calls[index], operation => Reached(scope, operation, default, current => Definition(current, symbol), token)),
                null => [default],
            }];
        return definitions;
    }

    internal bool Precedes(IOperation first, IOperation last, IOperation within, CancellationToken token) {
        if (Find(within, token) is not { } scope) return false;
        IEnumerable<(int Block, int Before)> Positions(IOperation operation) {
            if (scope == Find(operation, token)) return scope.Located(operation);
            List<IOperation> owners = [];
            for (IOperation? held = operation; held is not null; held = held.Parent)
                if (held is IAnonymousFunctionOperation) owners.Add(held);
            return owners.SelectMany(scope.Located);
        }
        ImmutableArray<(int Block, int Before)> origins = [.. Positions(first)];
        return scope.Reaches(from position in Positions(last) from state in scope.StatesByBlock[position.Block] select (state, position.Before),
            (state, before) => (origins.Any(origin => origin.Block == scope.States[state].Block && origin.Before < before), state), token).Any();
    }

    private static IEnumerable<IOperation> Operations(IOperation root, CancellationToken token) {
        Stack<(IOperation Value, bool Expanded)> pending = new([(root, false)]);
        while (pending.Count > 0) {
            token.ThrowIfCancellationRequested();
            (IOperation value, bool expanded) = pending.Pop();
            if (expanded) yield return value;
            else {
                pending.Push((value, true));
                foreach (IOperation child in value.ChildOperations.Reverse()) pending.Push((child, child is IFlowAnonymousFunctionOperation or IAnonymousFunctionOperation or ILocalFunctionOperation));
            }
        }
    }

    internal static IEnumerable<T> Trace<TNode, T>(
        IEnumerable<TNode> seeds, Func<TNode, (IEnumerable<TNode> Next, IEnumerable<T> Found)> step, bool depthFirst, CancellationToken token) {
        HashSet<TNode> visited = [];
        LinkedList<TNode> pending = new(depthFirst ? seeds.Reverse() : seeds);
        while (pending.First is { Value: var current }) {
            token.ThrowIfCancellationRequested();
            pending.RemoveFirst();
            if (!visited.Add(current)) continue;
            (IEnumerable<TNode> next, IEnumerable<T> found) = step(current);
            foreach (T item in found) yield return item;
            foreach (TNode child in next)
                if (depthFirst) pending.AddFirst(child);
                else pending.AddLast(child);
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
        Stack<IOperation> owners = [];
        for (IOperation? held = operation; held is not null; held = held.Parent)
            if (held.Parent is null || held is IAnonymousFunctionOperation or ILocalFunctionOperation) owners.Push(held);
        ControlFlowGraph? graph = null;
        foreach (IOperation owner in owners) {
            token.ThrowIfCancellationRequested();
            ControlFlowGraph? enclosing = graph;
            graph = _graphs.GetOrAdd(owner.Syntax, syntax => owner switch {
                ILocalFunctionOperation function => enclosing?.GetLocalFunctionControlFlowGraph(function.Symbol, token),
                IAnonymousFunctionOperation function => enclosing?.GetAnonymousFunctionControlFlowGraph(
                    enclosing.Blocks.SelectMany(static block => block.Operations.Append(block.BranchValue).OfType<IOperation>())
                        .SelectMany(static body => body.DescendantsAndSelf()).OfType<IFlowAnonymousFunctionOperation>()
                        .Single(candidate => SymbolEqualityComparer.Default.Equals(candidate.Symbol, function.Symbol)), token),
                _ => ControlFlowGraph.Create(syntax, owner.SemanticModel!, token),
            });
        }
        return graph switch { { } made => _scopes.GetOrAdd(made, held => new Scope(held, token)), null => null };
    }

    private static ImmutableArray<Optional<Value>> Reached(Scope scope, IOperation at, int? context, Func<IOperation, IOperation?> definition, CancellationToken token) =>
        [.. scope.Reaches<Value?>(scope.Located(at).SelectMany(position => context switch {
            null => scope.StatesByBlock[position.Block].Select(state => (state, position.Before)),
            { } selected when position.Block == scope.States[selected].Block => [(selected, position.Before)],
            _ => [],
        }), (state, before) => {
            ImmutableArray<IOperation> events = scope.Events[scope.States[state].Block];
            IOperation? value = null;
            for (int index = before - 1; index >= 0 && value is null; index--) value = definition(events[index]);
            return (value, scope.Predecessors[state]) switch {
                ({ } assigned, _) => (true, new Value(assigned, (scope, state))),
                (null, { IsEmpty: true }) => (true, null),
                _ => (false, null),
            };
        }, token).Distinct().Select(static value => value switch { { } held => new Optional<Value>(held), null => default })];

    private static IOperation? Definition(IOperation current, ISymbol? symbol) => current switch {
        ISimpleAssignmentOperation assignment when Same(assignment.Target, symbol) => assignment.Value,
        ICompoundAssignmentOperation assignment when Same(assignment.Target, symbol) => assignment,
        IIncrementOrDecrementOperation changed when Same(changed.Target, symbol) => changed,
        IDeconstructionAssignmentOperation assignment when assignment.Target.DescendantsAndSelf().Any(target => Same(target, symbol)) => assignment,
        IInvocationOperation call => call.Arguments.FirstOrDefault(argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out && Same(argument.Value, symbol)),
        IObjectCreationOperation creation => creation.Arguments.FirstOrDefault(argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out && Same(argument.Value, symbol)),
        _ => null,
    };

    private static bool Same(IOperation operation, ISymbol? symbol) => symbol is not null && SymbolEqualityComparer.Default.Equals(Variable(operation), symbol);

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
            Events = [.. graph.Blocks.Select(block => ImmutableArray.CreateRange(block.Operations.Append(block.BranchValue).OfType<IOperation>().SelectMany(value => Operations(value, token))))];
            Positions = Events.SelectMany(static (events, block) => events.Select((value, before) => (value.Syntax.Span, Block: block, Before: before)))
                .ToLookup(static point => point.Span, static point => (point.Block, point.Before));
            List<(int Block, int? Continuation)> states = [];
            Dictionary<(int Block, int? Continuation), int> indexes = [];
            List<List<int>> predecessors = [];
            List<(int Block, int? Continuation)> continuations = [];
            Dictionary<(int Block, int? Continuation), int> returns = [];
            HashSet<int> blocks = [];
            Queue<int> pending = [];
            int State((int Block, int? Continuation) value) {
                if (indexes.TryGetValue(value, out int held)) return held;
                int index = states.Count;
                indexes.Add(value, index);
                states.Add(value);
                predecessors.Add([]);
                blocks.Add(value.Block);
                pending.Enqueue(index);
                return index;
            }
            (int Block, int? Continuation)? Next(ControlFlowBranch branch, int? continuation) {
                if (branch.Semantics is ControlFlowBranchSemantics.StructuredExceptionHandling)
                    return continuation switch { { } resumed => continuations[resumed], null => null };
                if (branch.Destination is not { IsReachable: true } destination) return null;
                (int Block, int? Continuation) next = (destination.Ordinal, continuation);
                for (int index = branch.FinallyRegions.Length - 1; index >= 0; index--) {
                    if (!returns.TryGetValue(next, out int exit)) {
                        exit = continuations.Count;
                        returns.Add(next, exit);
                        continuations.Add(next);
                    }
                    next = (branch.FinallyRegions[index].FirstBlockOrdinal, exit);
                }
                return next;
            }
            foreach (BasicBlock seed in graph.Blocks.Where(block => block.IsReachable && !blocks.Contains(block.Ordinal))) {
                State((seed.Ordinal, default));
                while (pending.Count > 0) {
                    token.ThrowIfCancellationRequested();
                    int current = pending.Dequeue();
                    (int ordinal, int? continuation) = states[current];
                    BasicBlock block = graph.Blocks[ordinal];
                    foreach ((int Block, int? Continuation) next in
                        from branch in new[] { block.FallThroughSuccessor, block.ConditionalSuccessor }.OfType<ControlFlowBranch>()
                        select Next(branch, continuation) into destination
                        where destination is not null
                        select destination.Value) predecessors[State(next)].Add(current);
                }
            }
            States = [.. states];
            StatesByBlock = states.Select(static (value, index) => (value.Block, Index: index)).ToLookup(static state => state.Block, static state => state.Index);
            Predecessors = [.. predecessors.Select(static values => ImmutableArray.CreateRange(values))];
        }

        internal ImmutableArray<ImmutableArray<IOperation>> Events { get; }

        internal ILookup<TextSpan, (int Block, int Before)> Positions { get; }

        internal ImmutableArray<(int Block, int? Continuation)> States { get; }

        internal ILookup<int, int> StatesByBlock { get; }

        internal ImmutableArray<ImmutableArray<int>> Predecessors { get; }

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

        internal IEnumerable<T> Reaches<T>(IEnumerable<(int State, int Before)> seeds, Func<int, int, (bool Found, T Value)> found, CancellationToken token) {
            Queue<(int State, int Before)> pending = new(seeds);
            HashSet<(int State, int Before)> visited = [];
            while (pending.Count is > 0) {
                token.ThrowIfCancellationRequested();
                (int state, int before) = pending.Dequeue();
                if (!visited.Add((state, before))) continue;
                if (found(state, before) is (true, var value)) yield return value;
                else foreach (int predecessor in Predecessors[state]) pending.Enqueue((predecessor, Events[States[predecessor].Block].Length));
            }
        }
    }
}
