using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CallGraph(CompilationStart host, IEnumerable<CallGraph.Edge> edges) {
    internal sealed record Edge(ISymbol Caller, ISymbol Member, ImmutableArray<ISymbol> Bodies, ISymbol? Taker, Location Site, ISymbol? Consumer = null,
        bool CallsBase = false, IParameterSymbol? CallbackParameter = null);

    private sealed class ReachabilityComparer<TState>(IEqualityComparer<TState> comparer) : IEqualityComparer<(Edge Edge, TState State)> {
        public bool Equals((Edge Edge, TState State) left, (Edge Edge, TState State) right)
            => left.Edge == right.Edge && comparer.Equals(left.State, right.State);

        public int GetHashCode((Edge Edge, TState State) node)
            => (node.Edge, node.State is not null ? comparer.GetHashCode(node.State) : 0).GetHashCode();
    }

    internal static readonly ImmutableArray<OperationKind> s_kinds = [
        OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.PropertyReference, OperationKind.ImplicitIndexerReference, OperationKind.EventReference, OperationKind.EventAssignment,
        OperationKind.Binary, OperationKind.Unary, OperationKind.Conversion, OperationKind.CompoundAssignment, OperationKind.Increment, OperationKind.Decrement,
    ];

    private readonly ILookup<ISymbol, Edge> _edges = edges.ToLookup(static edge => edge.Caller, SymbolEqualityComparer.Default);

    private ILookup<ISymbol, (ISymbol Caller, Edge Edge)> Incoming
        => field ??= (from outgoing in _edges
                      from edge in outgoing
                      where edge.Taker is not IEventSymbol
                      from body in edge.Bodies
                      from caller in edge.Caller is INamedTypeSymbol owner ? owner.InstanceConstructors.Select(Node) : [edge.Caller]
                      select (Body: body, Caller: caller, Edge: edge))
            .ToLookup(static entry => entry.Body, static entry => (entry.Caller, entry.Edge), SymbolEqualityComparer.Default);

    // --- [QUERIES]

    internal IEnumerable<(ISymbol Root, ImmutableArray<ISymbol> Bodies, Location Site)> Reached(
        IEnumerable<ISymbol> roots, Func<ISymbol, bool> isTarget, Func<ISymbol, bool> stops, Func<Edge, bool>? skips = null)
        => from root in roots.Distinct(SymbolEqualityComparer.Default)
           from site in Reached([(root, true)], (_, edge) => skips?.Invoke(edge) is true ? [] : [true], stops)
               .Select(static crossing => crossing.Edge).Where(edge => isTarget(edge.Member)).ToLookup(static edge => edge.Site)
           select (root, site.SelectMany(static edge => edge.Bodies).Distinct(SymbolEqualityComparer.Default).ToImmutableArray(), site.Key);

    internal IEnumerable<(Edge Edge, TState State)> Reached<TState>(
        IEnumerable<(ISymbol Body, TState State)> roots, Func<TState, Edge, IEnumerable<TState>> transition,
        Func<ISymbol, bool> stops, IEqualityComparer<TState>? comparer = null) {
        IEnumerable<(Edge Edge, TState State)> Cross(ISymbol body, TState state)
            => from edge in EdgesFrom(body, stops) from next in transition(state, edge) select (edge, next);
        return TraverseBreadthFirst(roots.SelectMany(root => Cross(Node(root.Body), root.State)),
            crossing => crossing.Edge.Bodies.SelectMany(body => Cross(body, crossing.State)), new ReachabilityComparer<TState>(comparer ?? EqualityComparer<TState>.Default));
    }

    internal IEnumerable<(ISymbol Caller, Edge Edge)> CallersOf(ISymbol body, Func<ISymbol, bool> stops)
        => Incoming[Node(body)].Where(entry => !stops(entry.Caller) && CanFollow(entry.Edge, stops));

    internal IEnumerable<Edge> EdgesFrom(ISymbol body, Func<ISymbol, bool> stops, Func<Edge, bool>? skips = null)
        => stops(body)
            ? []
            : _edges[body].Concat(body is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var type } ? _edges[Node(type)] : [])
                .Where(edge => CanFollow(edge, stops) && skips?.Invoke(edge) is not true);

    private static bool CanFollow(Edge edge, Func<ISymbol, bool> stops)
        => edge.Taker is not IEventSymbol && !stops(edge.Member) && (edge.Taker is null || !stops(edge.Taker));

    internal IEnumerable<ISymbol> HandlersOf(Func<ISymbol, bool> isTaker)
        => _edges.SelectMany(static rows => rows).Where(edge => edge.Taker is { } taker && isTaker(taker)).SelectMany(static edge => edge.Bodies).Distinct(SymbolEqualityComparer.Default);

    internal IEnumerable<(INamedTypeSymbol Type, IMethodSymbol Method)> Implementations(ImmutableArray<ISymbol> members)
        => host.Table(static start => new MemberDispatch(start.Compilation)).Implementations(members);

    // --- [NODES]

    internal static IEnumerable<INamedTypeSymbol> Types(INamespaceOrTypeSymbol container)
        => TraverseBreadthFirst([container], static scope => scope is INamespaceSymbol space
            ? space.GetTypeMembers().CastArray<INamespaceOrTypeSymbol>().Concat(space.GetNamespaceMembers()) : scope.GetTypeMembers()).Skip(1).OfType<INamedTypeSymbol>();

    internal static ISymbol Node(ISymbol symbol)
        => OriginalDeclaration(symbol) switch {
            IMethodSymbol { PartialImplementationPart: { } implementation } => implementation,
            var declaration => declaration,
        };

    internal static ISymbol Caller(IOperation operation, OperationAnalysisContext analysis)
        => Node(EnclosingFunction(operation) switch {
            IAnonymousFunctionOperation function => function.Symbol,
            ILocalFunctionOperation function => function.Symbol,
            _ when analysis.ContainingSymbol is { IsStatic: false, ContainingType: { } type } and (IFieldSymbol or IPropertySymbol or IEventSymbol) => type,
            _ => analysis.ContainingSymbol,
        });

    internal static IOperation? EnclosingFunction(IOperation operation) => FirstAncestor<IOperation>(operation, static ancestor => ancestor is IAnonymousFunctionOperation or ILocalFunctionOperation);

    private static ImmutableArray<ISymbol> Bodies(IMethodSymbol method) => !method.IsAbstract && IsInSource(method) ? [Node(method)] : [];

    // --- [EDGES]

    internal static IEnumerable<Edge> Edges(CompilationStart host, IOperation operation, OperationAnalysisContext analysis) {
        if (!s_kinds.Contains(operation.Kind) || (operation is not IEventAssignmentOperation { Adds: true } && TargetSymbol(operation) is null) || IsInside<INameOfOperation>(operation))
            return [];

        IEnumerable<(ISymbol Member, ImmutableArray<ISymbol> Bodies, bool CallsBase)> calls
            = operation is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } invoked }
                ? DelegateTargets(host, invoked, analysis).Select(static target => ((ISymbol)target.Method, target.Bodies, target.CallsBase))
                : Calls(operation).Select(call => (call.Member, call.Bodies, Instance(operation)?.Syntax is BaseExpressionSyntax));
        ImmutableArray<(IOperation Value, ISymbol Taker)> callbacks = [.. Callbacks(operation).Where(static callback => callback.Value.Type?.TypeKind is TypeKind.Delegate)];
        ISymbol caller = Caller(operation, analysis);
        Location site = operation.Syntax.GetLocation();
        ISymbol? consumer = !callbacks.IsEmpty && (ExplicitParent(operation) switch {
            IArgumentOperation argument => argument.Parent,
            IConditionalAccessOperation { Operation: var receiver, WhenNotNull: var access } when SkipConversions(receiver) == operation => access,
            var parent => parent,
        }) is { } use ? TargetSymbol(use) : null;
        return [
            .. from call in calls
               select new Edge(caller, OriginalDeclaration(call.Member), call.Bodies, Taker: null, site, CallsBase: call.CallsBase),
            .. from callback in callbacks
               from target in DelegateTargets(host, callback.Value, analysis)
               select new Edge(caller, OriginalDeclaration(target.Method), target.Bodies, OriginalDeclaration(callback.Taker), callback.Value.Syntax.GetLocation(),
                   consumer, target.CallsBase, target.CallsBase && ExplicitParent(callback.Value) is IArgumentOperation argument ? argument.Parameter : null),
        ];
    }

    internal static IEnumerable<IMethodSymbol> Targets(CompilationStart host, IOperation value, OperationAnalysisContext analysis)
        => DelegateTargets(host, value, analysis).Select(static target => target.Method).Distinct<IMethodSymbol>(SymbolEqualityComparer.Default);

    private static IEnumerable<(IMethodSymbol Method, ImmutableArray<ISymbol> Bodies, bool CallsBase)> DelegateTargets(
        CompilationStart host, IOperation value, OperationAnalysisContext analysis) {
        IOperation direct = SkipConversions(value);
        return from origin in DelegateMethod(direct) is not null ? [direct] : host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value)
               let target = origin is IDelegateCreationOperation creation ? creation.Target : origin
               let method = DelegateMethod(target)
               where method is not null
               select (method, target is IMethodReferenceOperation { IsVirtual: true } reference ? ReceiverBodies(method, reference.Instance) : Bodies(method),
                   target is IMethodReferenceOperation { Instance.Syntax: BaseExpressionSyntax });
    }

    internal static ImmutableArray<IArgumentOperation> Arguments(IOperation? operation)
        => operation switch {
            IInvocationOperation call => call.Arguments,
            IObjectCreationOperation creation => creation.Arguments,
            IPropertyReferenceOperation property => property.Arguments,
            IFunctionPointerInvocationOperation pointer => pointer.Arguments,
            _ => [],
        };

    internal static ImmutableArray<IOperation> Inputs(IOperation operation)
        => [
            .. Arguments(operation).OrderBy(static argument => argument.Parameter?.Ordinal).Select(static argument => argument.Value)
                .Prepend(Instance(operation)).Append(operation switch {
                    IObjectCreationOperation creation => creation.Initializer,
                    IImplicitIndexerReferenceOperation indexer => indexer.Argument,
                    _ => null,
                }).OfType<IOperation>(),
        ];

    internal static IOperation? Instance(IOperation operation)
        => operation switch {
            IInvocationOperation call => call.Instance,
            IMemberReferenceOperation reference => reference.Instance,
            IImplicitIndexerReferenceOperation indexer => indexer.Instance,
            _ => null,
        };

    internal static IMethodSymbol? DelegateMethod(IOperation value)
        => value switch {
            IMethodReferenceOperation reference => reference.Method,
            IAnonymousFunctionOperation function => function.Symbol,
            IFlowAnonymousFunctionOperation function => function.Symbol,
            IDelegateCreationOperation creation => DelegateMethod(creation.Target),
            _ => null,
        };

    private static IEnumerable<(ISymbol Member, ImmutableArray<ISymbol> Bodies)> Calls(IOperation operation)
        => operation switch {
            IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } => [],
            IInvocationOperation { ConstrainedToType: INamedTypeSymbol receiver, TargetMethod: var method }
                => [(method, MemberDispatch.Implementation(receiver, method) is { } implementation ? Bodies(implementation) : [])],
            IInvocationOperation { ConstrainedToType: not null, TargetMethod: var method } => [(method, [])],
            IInvocationOperation { IsVirtual: false, TargetMethod: var method } => [(method, Bodies(method))],
            IInvocationOperation { TargetMethod: var method, Instance: var receiver } => [(method, ReceiverBodies(method, receiver))],
            IPropertyReferenceOperation { Property: var property, Instance: var receiver } reference
                => [(property, [.. Accessors(reference, property).SelectMany(accessor => ReceiverBodies(accessor, receiver))])],
            IImplicitIndexerReferenceOperation { IndexerSymbol: IPropertySymbol property, Instance: var receiver } reference
                => [(property, [.. Accessors(reference, property).SelectMany(accessor => ReceiverBodies(accessor, receiver))])],
            IEventReferenceOperation { Event: var raised, Instance: var receiver, Parent: IEventAssignmentOperation { Adds: var adds } }
                => [(raised, (adds ? raised.AddMethod : raised.RemoveMethod) is { } accessor ? ReceiverBodies(accessor, receiver) : [])],
            IEventReferenceOperation { Event: var raised } => [(raised, [])],
            _ when TargetSymbol(operation) is IMethodSymbol method => [(method, IsNonVirtual(method) ? Bodies(method) : [])],
            _ => [],
        };

    private static ImmutableArray<ISymbol> ReceiverBodies(IMethodSymbol method, IOperation? receiver)
        => receiver is null || receiver.Syntax is BaseExpressionSyntax || IsNonVirtual(method) ? Bodies(method)
            : (SkipConversions(receiver) is IConditionalAccessInstanceOperation access && ConditionalReceiver(access) is { } source
                ? SkipConversions(source) : SkipConversions(receiver)) is { Type: INamedTypeSymbol type } operand
                && (type.IsSealed || operand is IObjectCreationOperation)
                && MemberDispatch.Implementation(type, method) is { } implementation ? Bodies(implementation) : [];

    private static ImmutableArray<IMethodSymbol> Accessors(IOperation reference, IPropertySymbol property)
        => [.. IsWriteOnly(reference) || property.GetMethod is not { } read ? [] : new[] { read },
            .. IsWrite(reference) && property.SetMethod is { } write ? new[] { write } : []];

    private static IEnumerable<(IOperation Value, ISymbol Taker)> Callbacks(IOperation operation)
        => operation switch {
            IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised }, HandlerValue: var handler } => [(handler, raised)],
            IInvocationOperation or IObjectCreationOperation or IPropertyReferenceOperation when TargetSymbol(operation) is { } taker
                => Arguments(operation).SelectMany(static IEnumerable<IOperation> (argument) => SkipConversions(argument.Value) switch {
                    IArrayCreationOperation { Initializer.ElementValues: var values } => values,
                    ICollectionExpressionOperation { Elements: var elements } => elements,
                    var value => [value],
                }).Select(value => (value, taker)),
            _ => [],
        };
}
