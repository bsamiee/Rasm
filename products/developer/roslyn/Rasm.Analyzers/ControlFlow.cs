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
    private readonly ConcurrentDictionary<SyntaxNode, Optional<ControlFlowGraph>> _graphs = [];
    private readonly ConcurrentDictionary<ControlFlowGraph, Scope> _scopes = [];

    internal static ControlFlow For(Compilation compilation) => s_compilations.GetValue(compilation, static _ => new());

    internal static Value At(IOperation operation) => new(operation, default);

    internal ImmutableArray<Value> Evaluations(IOperation operation, CancellationToken token) => Find(operation, token) is { } scope
        ? [.. scope.Positions[operation.Syntax.Span].SelectMany(position => scope.StatesByBlock[position.Block])
            .Distinct().Select(state => new Value(operation, (scope, state)))]
        : [At(operation)];

    internal ImmutableArray<Optional<Value>> Values(Value read, CancellationToken token) {
        Scope? scope = read.Context is { } context ? context.Scope : Find(read.Operation, token);
        int? state = read.Context?.State;
        ISymbol? symbol = Variable(read.Operation);
        return scope is null ? [default] : scope.Values.GetOrAdd((read.Operation, state), held => Reached(scope, held.Operation, held.State,
            current => current is IFlowCaptureOperation capture && read.Operation is IFlowCaptureReferenceOperation reference && capture.Id.Equals(reference.Id)
                ? new Optional<IOperation>(capture.Value) : Definition(current, symbol), token));
    }

    internal ImmutableArray<Optional<Value>> Values(Value read, ImmutableArray<IInvocationOperation> calls, CancellationToken token) {
        ISymbol? symbol = Variable(read.Operation);
        ImmutableArray<Optional<Value>> definitions = Values(read, token);
        for (int index = calls.Length - 1; index >= 0 && symbol is not null && definitions.Any(static definition => !definition.HasValue); index--)
            definitions = [.. definitions.Where(static definition => definition.HasValue), .. Find(calls[index], token) is { } scope
                ? scope.Symbols.GetOrAdd(symbol, static _ => []).GetOrAdd(calls[index], operation => Reached(scope, operation, default, current => Definition(current, symbol), token))
                : [default]];
        return definitions;
    }

    internal bool Precedes(IOperation first, IOperation last, IOperation within, CancellationToken token) {
        Scope? scope = Find(within, token);
        if (scope is null) return false;
        IEnumerable<(int Block, int Before)> Positions(IOperation operation) {
            if (scope == Find(operation, token)) return scope.Positions[operation.Syntax.Span]
                .Where(point => scope.Events[point.Block][point.Before].Kind == operation.Kind);
            HashSet<IMethodSymbol> owners = [with(SymbolEqualityComparer.Default)];
            for (IOperation? held = operation; held is not null; held = held.Parent)
                if (held is IAnonymousFunctionOperation function) owners.Add(function.Symbol);
            return owners.SelectMany(scope.Created);
        }
        ImmutableArray<(int Block, int Before)> origins = [.. Positions(first)];
        return scope.Reaches(from position in Positions(last) from state in scope.StatesByBlock[position.Block] select (state, position.Before),
            (state, before) => origins.Any(origin => origin.Block == scope.States[state].Block && origin.Before < before), token);
    }

    private static IEnumerable<IOperation> Operations(IOperation root, CancellationToken token) {
        Stack<(IOperation Value, bool Expanded)> pending = new([(root, false)]);
        while (pending.Count > 0) {
            token.ThrowIfCancellationRequested();
            (IOperation value, bool expanded) = pending.Pop();
            if (expanded) {
                yield return value;
                continue;
            }
            pending.Push((value, true));
            if (value == root || value is not (IFlowAnonymousFunctionOperation or IAnonymousFunctionOperation or ILocalFunctionOperation))
                foreach (IOperation child in value.ChildOperations.Reverse()) pending.Push((child, false));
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

    internal bool Guarded(IOperation operation, Func<Value, bool, bool> guards, CancellationToken token) {
        for (IOperation? held = operation; held is { Parent: { } parent }; held = Ancestor<IAnonymousFunctionOperation>(held, static _ => true)) {
            if (Find(parent, token) is not { } scope) continue;
            ImmutableArray<int> blocks = [.. held is IAnonymousFunctionOperation function ? scope.Created(function.Symbol).Select(static point => point.Block)
                : scope.Positions[held.Syntax.Span].Select(static point => point.Block)];
            if (!blocks.IsEmpty && !blocks.Any(scope.Open(guards, token).Contains)) return true;
        }
        return false;
    }

    private Scope? Find(IOperation operation, CancellationToken token) {
        Stack<IOperation> owners = [];
        for (IOperation? held = operation; held is not null; held = held.Parent)
            if (held.Parent is null || held is IAnonymousFunctionOperation or ILocalFunctionOperation) owners.Push(held);
        ControlFlowGraph? parent = null;
        while (owners.Count > 0) {
            token.ThrowIfCancellationRequested();
            IOperation owner = owners.Pop();
            ControlFlowGraph? enclosing = parent;
            Optional<ControlFlowGraph> graph = _graphs.GetOrAdd(owner.Syntax, syntax => {
                ControlFlowGraph? made = owner switch {
                    ILocalFunctionOperation function => enclosing!.GetLocalFunctionControlFlowGraph(function.Symbol, token),
                    IAnonymousFunctionOperation function => enclosing!.GetAnonymousFunctionControlFlowGraph(
                        enclosing.Blocks.SelectMany(static block => block.Operations.Append(block.BranchValue).OfType<IOperation>())
                            .SelectMany(static body => body.DescendantsAndSelf()).OfType<IFlowAnonymousFunctionOperation>()
                            .Single(candidate => SymbolEqualityComparer.Default.Equals(candidate.Symbol, function.Symbol)), token),
                    _ => ControlFlowGraph.Create(syntax, owner.SemanticModel!, token),
                };
                return made is null ? default : new Optional<ControlFlowGraph>(made);
            });
            if (!graph.HasValue) return null;
            parent = graph.Value;
        }
        return parent is null ? null : _scopes.GetOrAdd(parent, graph => new Scope(graph, token));
    }

    private static ImmutableArray<Optional<Value>> Reached(Scope scope, IOperation at, int? context, Func<IOperation, Optional<IOperation>> definition, CancellationToken token) {
        HashSet<Value?> result = [];
        Queue<(int State, int Before)> pending = new(scope.Positions[at.Syntax.Span]
            .Where(point => scope.Events[point.Block][point.Before].Kind == at.Kind).SelectMany(position =>
            context is { } selected
                ? position.Block == scope.States[selected].Block ? [(selected, position.Before)] : Enumerable.Empty<(int, int)>()
                : scope.StatesByBlock[position.Block].Select(state => (state, position.Before))));
        HashSet<(int State, int Before)> visited = [];
        while (pending.Count > 0) {
            token.ThrowIfCancellationRequested();
            (int state, int before) = pending.Dequeue();
            if (!visited.Add((state, before))) continue;
            ImmutableArray<IOperation> events = scope.Events[scope.States[state].Block];
            bool assigned = false;
            for (int index = before - 1; index >= 0 && !assigned; index--) {
                Optional<IOperation> value = definition(events[index]);
                if (!value.HasValue) continue;
                result.Add(new Value(value.Value, (scope, state)));
                assigned = true;
            }
            if (assigned) continue;
            if (scope.Predecessors[state].IsEmpty) result.Add(null);
            foreach (int predecessor in scope.Predecessors[state]) pending.Enqueue((predecessor, scope.Events[scope.States[predecessor].Block].Length));
        }
        return [.. result.Select(static value => value is null ? default : new Optional<Value>(value))];
    }

    private static Optional<IOperation> Definition(IOperation current, ISymbol? symbol) => current switch {
        ISimpleAssignmentOperation assignment when Same(assignment.Target, symbol) => new Optional<IOperation>(assignment.Value),
        ICompoundAssignmentOperation assignment when Same(assignment.Target, symbol) => new Optional<IOperation>(assignment),
        IIncrementOrDecrementOperation changed when Same(changed.Target, symbol) => new Optional<IOperation>(changed),
        IDeconstructionAssignmentOperation assignment when assignment.Target.DescendantsAndSelf().Any(target => Same(target, symbol)) => new Optional<IOperation>(assignment),
        IInvocationOperation call when call.Arguments.FirstOrDefault(argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out && Same(argument.Value, symbol)) is { } argument => new Optional<IOperation>(argument),
        IObjectCreationOperation creation when creation.Arguments.FirstOrDefault(argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out && Same(argument.Value, symbol)) is { } argument => new Optional<IOperation>(argument),
        _ => default,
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
                    at.Scope.Reaches([(at.State, at.Scope.Events[at.Scope.States[at.State].Block].Length)], (state, _) => state == origin.State, token),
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
                    return continuation is { } resumed ? continuations[resumed] : null;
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
            void Expand() {
                while (pending.Count > 0) {
                    token.ThrowIfCancellationRequested();
                    int current = pending.Dequeue();
                    (int ordinal, int? continuation) = states[current];
                    BasicBlock block = graph.Blocks[ordinal];
                    foreach ((int Block, int? Continuation) next in
                        from branch in new[] { block.FallThroughSuccessor, block.ConditionalSuccessor }.OfType<ControlFlowBranch>()
                        let destination = Next(branch, continuation)
                        where destination is not null
                        select destination.Value) predecessors[State(next)].Add(current);
                }
            }
            State((graph.Blocks[0].Ordinal, default));
            Expand();
            foreach (BasicBlock block in graph.Blocks.Where(static block => block.IsReachable)) {
                if (blocks.Contains(block.Ordinal)) continue;
                State((block.Ordinal, default));
                Expand();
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

        internal IEnumerable<(int Block, int Before)> Created(IMethodSymbol function) =>
            Events.SelectMany(static (events, block) => events.Select((value, before) => (Value: value, Block: block, Before: before)))
                .Where(point => point.Value is IFlowAnonymousFunctionOperation created && SymbolEqualityComparer.Default.Equals(created.Symbol, function))
                .Select(static point => (point.Block, point.Before));

        internal ImmutableHashSet<int> Open(Func<Value, bool, bool> guards, CancellationToken token) =>
            [.. Trace<int, int>([0], ordinal => {
                BasicBlock block = _graph.Blocks[ordinal];
                bool Closed(ControlFlowBranch branch) =>
                    block is { ConditionKind: not ControlFlowConditionKind.None, BranchValue: { } condition }
                    && StatesByBlock[ordinal].All(state => guards(new Value(condition, (this, state)), branch.IsConditionalSuccessor == (block.ConditionKind is ControlFlowConditionKind.WhenTrue)));
                return (new[] { block.FallThroughSuccessor, block.ConditionalSuccessor }.OfType<ControlFlowBranch>()
                        .Where(branch => !Closed(branch)).Select(static branch => branch.Destination).OfType<BasicBlock>().Select(static destination => destination.Ordinal)
                        .Concat(from region in Trace<ControlFlowRegion, ControlFlowRegion>([block.EnclosingRegion], static region => (region.EnclosingRegion is { } outer ? [outer] : [], [region]), depthFirst: false, token)
                                where region.Kind is ControlFlowRegionKind.Try
                                from handler in region.EnclosingRegion!.NestedRegions
                                select handler.FirstBlockOrdinal),
                    [ordinal]);
            }, depthFirst: false, token)];

        internal bool Reaches(IEnumerable<(int State, int Before)> seeds, Func<int, int, bool> found, CancellationToken token) {
            Queue<(int State, int Before)> pending = new(seeds);
            HashSet<(int State, int Before)> visited = [];
            while (pending.Count is > 0) {
                token.ThrowIfCancellationRequested();
                (int state, int before) = pending.Dequeue();
                if (!visited.Add((state, before))) continue;
                if (found(state, before)) return true;
                foreach (int predecessor in Predecessors[state]) pending.Enqueue((predecessor, Events[States[predecessor].Block].Length));
            }
            return false;
        }
    }
}
