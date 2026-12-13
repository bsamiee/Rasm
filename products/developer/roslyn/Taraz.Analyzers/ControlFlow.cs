using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ControlFlow {
    private readonly ConcurrentDictionary<SyntaxNode, ControlFlowGraph?> _graphs = [];
    private readonly ConcurrentDictionary<ControlFlowGraph, Scope> _scopes = [];

    internal static ControlFlow For(Compilation compilation) => Known<ControlFlow>.For(compilation, static _ => new());

    internal static Value At(IOperation operation) => new(operation, default);

    internal IEnumerable<(Value Value, int Before)> Positions(IOperation operation, CancellationToken token)
        => Find(operation, token) is { } scope
            ? from position in scope.Located(operation)
              from state in scope.StatesByBlock[position.Block]
              select (new Value(scope.Events[position.Block][position.Before], (scope, state)), position.Before)
            : [];

    internal ImmutableArray<Value> Evaluations(IOperation operation, CancellationToken token) => Find(operation, token) switch {
        { } scope => [.. scope.Positions[operation.Syntax.Span].SelectMany(position => scope.StatesByBlock[position.Block])
            .Distinct().Select(state => new Value(operation, (scope, state)))],
        null => [At(operation)],
    };

    internal ImmutableArray<Optional<Value>> Values(Value read, CancellationToken token)
        => (read.Context?.Scope ?? Find(read.Operation, token), Variable(read.Operation)) switch {
            ( { } scope, var symbol) => scope.Values.GetOrAdd((read.Operation, read.Context?.State), held => Reached(scope, held.Operation, held.State, current => (current, read.Operation) switch {
                (IFlowCaptureOperation capture, IFlowCaptureReferenceOperation reference) when capture.Id.Equals(reference.Id) => capture.Value,
                _ => Definition(current, symbol),
            }, token)),
            (null, _) => [default],
        };

    internal ImmutableArray<Optional<Value>> Values(Value read, ImmutableArray<IInvocationOperation> calls, CancellationToken token)
        => calls.Reverse().Aggregate(Values(read, token), (definitions, call) => (Variable(read.Operation), definitions.All(static definition => definition.HasValue)) switch {
            ( { } symbol, false) => [.. definitions.Where(static definition => definition.HasValue), .. Find(call, token) switch {
                { } scope => scope.Symbols.GetOrAdd(symbol, static _ => []).GetOrAdd(call, operation => Reached(scope, operation, default, current => Definition(current, symbol), token)),
                null => [default],
            }],
            _ => definitions,
        });

    internal bool Precedes(IOperation first, IOperation last, IOperation within, CancellationToken token)
        => Find(within, token) is { } scope && Placed(scope, first, token).ToImmutableArray() is var origins && scope.Reaches(
            from position in Placed(scope, last, token) from state in scope.StatesByBlock[position.Block] select (state, position.Before),
            (state, before) => (origins.Any(origin => origin.Block == scope.States[state].Block && origin.Before < before), state), token).Any();

    internal static IEnumerable<T> Trace<TNode, T>(
        IEnumerable<TNode> seeds, Func<TNode, (IEnumerable<TNode> Next, IEnumerable<T> Found)> step, bool depthFirst, CancellationToken token)
        => Chain(new Walk<TNode, T>([], [], (seeds, [])), walk => walk.Advance(step, depthFirst, token)).SelectMany(static walk => walk.Step.Found);

    internal ImmutableArray<Optional<Value>> Sources(Value value, CancellationToken token)
        => value.Operation switch {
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

    internal ImmutableArray<Value> Origins(Value value, CancellationToken token)
        => [.. Trace<Value, Value>([value], current => Sources(current, token) switch {
                [] or [{ HasValue: false }] => ([], [current]),
                [{ Value: var origin }] => ([origin], []),
                var sources => (sources.Where(static source => source.HasValue).Select(static source => source.Value),
                    sources.Any(static source => !source.HasValue) ? [current] : []),
            },
            depthFirst: false, token)];

    internal ImmutableArray<ISymbol> Targets(Value value, CancellationToken token)
        => [.. Trace<Value, ISymbol?>([value], current => Sources(current, token) is var sources && sources.All(static source => source.HasValue)
            ? (sources.Select(static source => source.Value), [])
            : (sources.Where(static source => source.HasValue).Select(static source => source.Value), [
                current.Operation switch {
                    IAnonymousFunctionOperation function => function.Symbol,
                    IFlowAnonymousFunctionOperation function => function.Symbol,
                    IMethodReferenceOperation method => method.Method,
                    IParameterReferenceOperation parameter => parameter.Parameter.OriginalDefinition,
                    _ => null,
                },
            ]), depthFirst: false, token).OfType<ISymbol>().Distinct(SymbolEqualityComparer.Default)];

    internal bool Guarded(IOperation operation, Func<Value, bool, bool> guards, CancellationToken token)
        => operation.Parent is { } parent && ((Find(parent, token) is { } scope
            && (operation switch { IAnonymousFunctionOperation => scope.Located(operation), _ => scope.Positions[operation.Syntax.Span] })
                .Select(static point => point.Block).ToImmutableArray() is { IsEmpty: false } blocks && !blocks.Any(scope.Open(guards, token).Contains))
            || (Ancestor<IAnonymousFunctionOperation>(operation, static _ => true) is { } outer && Guarded(outer, guards, token)));

    internal Scope? Find(IOperation operation, CancellationToken token)
        => Graph(Chain(operation, static held => held.Parent).First(Owns), token) switch { { } graph => _scopes.GetOrAdd(graph, held => new Scope(held, token)), null => null };

    private IEnumerable<(int Block, int Before)> Placed(Scope held, IOperation operation, CancellationToken token)
        => held == Find(operation switch { IAnonymousFunctionOperation { Parent: { } parent } => parent, _ => operation }, token) ? held.Located(operation)
            : Ancestor<IAnonymousFunctionOperation>(operation, static _ => true) switch { { } outer => Placed(held, outer, token), null => [] };

    private ControlFlowGraph? Graph(IOperation owner, CancellationToken token)
        => _graphs.GetOrAdd(owner.Syntax, syntax => (owner, Ancestor<IOperation>(owner, Owns) is { } outer ? Graph(outer, token) : null) switch {
            (ILocalFunctionOperation function, { } enclosing) => enclosing.GetLocalFunctionControlFlowGraph(function.Symbol, token),
            (IAnonymousFunctionOperation function, { } enclosing) => enclosing.GetAnonymousFunctionControlFlowGraph(
                enclosing.Blocks.SelectMany(static block => block.Operations.Append(block.BranchValue).OfType<IOperation>())
                    .SelectMany(static body => body.DescendantsAndSelf()).OfType<IFlowAnonymousFunctionOperation>()
                    .Single(candidate => SymbolEqualityComparer.Default.Equals(candidate.Symbol, function.Symbol)), token),
            (ILocalFunctionOperation or IAnonymousFunctionOperation, null) => null,
            ( { SemanticModel: { } model }, _) => ControlFlowGraph.Create(syntax, model, token),
            _ => null,
        });

    private static bool Owns(IOperation held) => held is { Parent: null } or IAnonymousFunctionOperation or ILocalFunctionOperation;

    private static ImmutableArray<Optional<Value>> Reached(Scope scope, IOperation at, int? context, Func<IOperation, IOperation?> definition, CancellationToken token)
        => [.. scope.Reaches<Value?>(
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
            .FirstOrDefault(argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out
                && Same(Variable(Stripped(argument.Value) is IDeclarationExpressionOperation declared ? declared.Expression : argument.Value), symbol)),
        _ => null,
    };

    private sealed record Walk<TNode, T>(ImmutableList<TNode> Frontier, ImmutableHashSet<TNode> Seen, (IEnumerable<TNode> Next, IEnumerable<T> Found) Step) {
        internal Walk<TNode, T>? Advance(Func<TNode, (IEnumerable<TNode> Next, IEnumerable<T> Found)> step, bool depthFirst, CancellationToken token)
            => (depthFirst ? Frontier.InsertRange(0, Step.Next.Reverse()) : Frontier.AddRange(Step.Next), token.IsCancellationRequested) switch {
                (_, true) => throw new OperationCanceledException(token),
                ([], _) => null,
                ([var current, ..] frontier, _) when Seen.Contains(current) => new(frontier.RemoveAt(0), Seen, ([], [])),
                ([var current, ..] frontier, _) => new(frontier.RemoveAt(0), Seen.Add(current), step(current)),
            };
    }

    internal sealed record Value(IOperation Operation, (Scope Scope, int State)? Context) {
        internal Value With(IOperation child) => new(child, Context);

        internal bool Originates(Value source, CancellationToken token)
            => Operation.Syntax.SyntaxTree == source.Operation.Syntax.SyntaxTree && Operation.Syntax.Span == source.Operation.Syntax.Span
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
            IEnumerable<Point> Unwind(BasicBlock source)
                => Chain(source.EnclosingRegion, static region => region.EnclosingRegion)
                    .Where(static region => region.Kind is ControlFlowRegionKind.Try).Select(static region => region.EnclosingRegion)
                    .OfType<ControlFlowRegion>().ToImmutableArray() switch {
                        var regions when regions.Any(static region => region.Kind is ControlFlowRegionKind.TryAndCatch) => [],
                        var regions => [regions.Where(static region => region.Kind is ControlFlowRegionKind.TryAndFinally)
                            .SelectMany(static region => region.NestedRegions.Where(static nested => nested.Kind is ControlFlowRegionKind.Finally))
                            .Reverse().Aggregate(new Point(graph.Blocks.Length - 1, Continuation: null, Exceptional: true),
                                static (exit, region) => new Point(region.FirstBlockOrdinal, exit))],
                    };
            IEnumerable<(Point Next, ControlFlowBranch Branch)> Next(Point state)
                => from branch in new[] { graph.Blocks[state.Block].FallThroughSuccessor, graph.Blocks[state.Block].ConditionalSuccessor }.OfType<ControlFlowBranch>()
                   from entered in (branch, state.Continuation) switch {
                       ( { Semantics: ControlFlowBranchSemantics.StructuredExceptionHandling }, { } resumed) => [resumed],
                       ( { Destination: { IsReachable: true } destination, FinallyRegions: var regions }, _) =>
                           [regions.Reverse().Aggregate(new Point(destination.Ordinal, state.Continuation), static (exit, region) => new Point(region.FirstBlockOrdinal, exit))],
                       ( { Semantics: ControlFlowBranchSemantics.Throw or ControlFlowBranchSemantics.Rethrow, Source: var source }, _) => Unwind(source),
                       _ => [],
                   }
                   select (entered, branch);
            ImmutableArray<Point> stepped = [.. graph.Blocks.Where(static block => block.IsReachable).Aggregate(
                (Points: ImmutableArray<Point>.Empty, Blocks: ImmutableHashSet<int>.Empty),
                (held, seed) => !held.Blocks.Contains(seed.Ordinal)
                    && Trace<Point, Point>([new Point(seed.Ordinal, Continuation: null)], state => (Next(state).Select(static edge => edge.Next), [state]), depthFirst: false, token).ToImmutableArray() is var found
                        ? (held.Points.AddRange(found), held.Blocks.Union(found.Select(static point => point.Block)))
                        : held).Points.Distinct()];
            ImmutableArray<Point> points = [.. stepped.SelectMany(static point => Chain(point, static held => held.Continuation)).Distinct()];
            ImmutableDictionary<Point, int> indexes = points.Select(static (point, index) => (point, index)).ToImmutableDictionary(static held => held.point, static held => held.index);
            ImmutableArray<(int Start, int End, ControlFlowBranch Branch)> edges = [
                .. from state in stepped from edge in Next(state) select (indexes[state], indexes[edge.Next], edge.Branch),
            ];
            Predecessors = edges.ToLookup(static edge => edge.End, static edge => edge.Start);
            Successors = edges.ToLookup(static edge => edge.Start, static edge => (edge.End, edge.Branch));
            States = [.. points.Select(point => (point.Block, point.Continuation is { } continuation ? indexes[continuation] : (int?)null, point.Exceptional))];
            StatesByBlock = stepped.ToLookup(static point => point.Block, point => indexes[point]);
        }

        private sealed record Point(int Block, Point? Continuation, bool Exceptional = false);

        internal ImmutableArray<ImmutableArray<IOperation>> Events { get; }

        internal ILookup<TextSpan, (int Block, int Before)> Positions { get; }

        internal ImmutableArray<(int Block, int? Continuation, bool Exceptional)> States { get; }

        internal ILookup<int, int> StatesByBlock { get; }

        internal ILookup<int, int> Predecessors { get; }

        private ILookup<int, (int End, ControlFlowBranch Branch)> Successors { get; }

        internal IEnumerable<(int State, int Before)> Exits
            => StatesByBlock[_graph.Blocks.Length - 1].Where(state => !States[state].Exceptional).Select(state => (state, Events[_graph.Blocks.Length - 1].Length));

        internal ConcurrentDictionary<(IOperation Operation, int? State), ImmutableArray<Optional<Value>>> Values { get; } = [];

        internal ConcurrentDictionary<ISymbol, ConcurrentDictionary<IOperation, ImmutableArray<Optional<Value>>>> Symbols { get; } = new(SymbolEqualityComparer.Default);

        internal IEnumerable<(int Block, int Before)> Located(IOperation operation)
            => Positions[operation.Syntax.Span].Where(point => (Events[point.Block][point.Before], operation) switch {
                (IFlowAnonymousFunctionOperation created, IAnonymousFunctionOperation function) => SymbolEqualityComparer.Default.Equals(created.Symbol, function.Symbol),
                (var held, _) => held.Kind == operation.Kind,
            });

        internal ImmutableHashSet<int> Open(Func<Value, bool, bool> guards, CancellationToken token)
            => [.. Trace<BasicBlock, int>([_graph.Blocks[0]], block => (new[] { block.FallThroughSuccessor, block.ConditionalSuccessor }.OfType<ControlFlowBranch>()
                    .Where(branch => !(block is { ConditionKind: not ControlFlowConditionKind.None, BranchValue: { } condition }
                        && StatesByBlock[block.Ordinal].All(state => guards(new Value(condition, (this, state)), branch.IsConditionalSuccessor == (block.ConditionKind is ControlFlowConditionKind.WhenTrue)))))
                    .Select(static branch => branch.Destination).OfType<BasicBlock>()
                    .Concat(from region in Trace<ControlFlowRegion, ControlFlowRegion>([block.EnclosingRegion], static region => (region.EnclosingRegion switch { { } outer => [outer], null => [] }, [region]), depthFirst: false, token)
                            from handler in region switch { { Kind: ControlFlowRegionKind.Try, EnclosingRegion: { } guarded } => guarded.NestedRegions, _ => [] }
                            select _graph.Blocks[handler.FirstBlockOrdinal]),
                [block.Ordinal]), depthFirst: false, token)];

        internal IEnumerable<T> Reaches<T>(IEnumerable<(int State, int Before)> seeds, Func<int, int, (bool Found, T Value)> found, CancellationToken token)
            => Trace<(int State, int Before), T>(seeds, position => found(position.State, position.Before) switch {
                (true, var value) => ([], [value]),
                _ => (Predecessors[position.State].Select(predecessor => (predecessor, Events[States[predecessor].Block].Length)), []),
            }, depthFirst: false, token);

        internal bool Escapes(int state, int after, Func<Value, bool> closes, Func<Value, bool, bool> permits, CancellationToken token)
            => Trace<(int State, int After), bool>([(state, after)], point => {
                BasicBlock block = _graph.Blocks[States[point.State].Block];
                IEnumerable<(int End, ControlFlowBranch Branch)> edges = Successors[point.State];
                return (Events[block.Ordinal].Skip(point.After).Any(operation => closes(new Value(operation, (this, point.State)))), edges.Any()) switch {
                    (true, _) => ([], []),
                    (false, false) => ([], block.Kind is BasicBlockKind.Exit ? [true] : []),
                    _ => (
                        edges.Where(edge => block is not { ConditionKind: not ControlFlowConditionKind.None, BranchValue: { } condition }
                                || permits(new Value(condition, (this, point.State)), edge.Branch.IsConditionalSuccessor == (block.ConditionKind is ControlFlowConditionKind.WhenTrue)))
                            .Select(static edge => (edge.End, 0)),
                        []),
                };
            }, depthFirst: false, token).Any();
    }
}

internal sealed class CallGraph(ControlFlow flow, Func<ISymbol, ImmutableArray<IOperation>> bodies, CancellationToken token) {
    private readonly ConcurrentDictionary<IMethodSymbol, ImmutableArray<IOperation>> _operations = new(SymbolEqualityComparer.Default);

    internal static IEnumerable<(INamedTypeSymbol Type, IMethodSymbol Method)> Implementations(
        INamespaceSymbol space, IMethodSymbol entry, ImmutableArray<IMethodSymbol> implementations, CancellationToken token)
        => implementations.IsEmpty
            ? []
            : from type in ControlFlow.Trace<INamespaceOrTypeSymbol, INamedTypeSymbol>([space],
                  owner => (owner switch {
                      INamespaceSymbol directory => directory.GetMembers(),
                      INamedTypeSymbol container => container.GetTypeMembers().Cast<INamespaceOrTypeSymbol>(),
                      _ => [],
                  }, owner is INamedTypeSymbol { IsAbstract: false } candidate && Derives(candidate, entry.ContainingType) ? [candidate] : []),
                  depthFirst: true, token)
              from method in Bases(type).OfType<INamedTypeSymbol>()
                  .SelectMany(owner => owner.GetMembers(entry.Name).OfType<IMethodSymbol>())
                  .Where(candidate => Among(candidate, implementations)).Take(1)
              select (type, method);

    internal ImmutableArray<IOperation> Operations(IMethodSymbol method)
        => _operations.GetOrAdd(method.OriginalDefinition, held => [.. ControlFlow.Trace<IOperation, IOperation>(
            held.MethodKind is MethodKind.LocalFunction or MethodKind.AnonymousFunction
                ? from body in bodies(Enclosing(held))
                  from function in body.DescendantsAndSelf()
                  from nested in function switch {
                      ILocalFunctionOperation { Body: { } child } local when Same(local.Symbol, held) => [child],
                      IAnonymousFunctionOperation lambda when Same(lambda.Symbol, held) => [lambda.Body],
                      _ => Enumerable.Empty<IOperation>(),
                  }
                  select nested
                : bodies(held),
            static operation => operation is ILocalFunctionOperation or IAnonymousFunctionOperation ? ([], []) : (operation.ChildOperations, [operation]),
            depthFirst: true, token)]);

    internal IEnumerable<IMethodSymbol> Invoked(IInvocationOperation call)
        => call is { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } instance }
            ? Delegates(instance)
            : Sourced(call.TargetMethod) && (!call.IsVirtual || call.TargetMethod.IsSealed || call.TargetMethod.ContainingType.IsSealed)
                ? [call.TargetMethod.OriginalDefinition]
                : [];

    internal IEnumerable<IMethodSymbol> Delegates(IOperation value)
        => flow.Targets(ControlFlow.At(value), token).OfType<IMethodSymbol>();
}
