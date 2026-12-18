using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CallGraph(CompilationStart host, IEnumerable<CallGraph.Edge> edges) {
    internal static readonly ImmutableArray<OperationKind> s_kinds = [
        OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.PropertyReference, OperationKind.EventReference, OperationKind.EventAssignment,
        OperationKind.Binary, OperationKind.Unary, OperationKind.Conversion, OperationKind.CompoundAssignment, OperationKind.Increment, OperationKind.Decrement,
    ];

    private readonly ILookup<ISymbol, Edge> _edges = edges.ToLookup(static edge => edge.Caller, SymbolEqualityComparer.Default);

    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)>> _implementations = new(SymbolEqualityComparer.Default);

    private readonly Lazy<ImmutableArray<INamedTypeSymbol>> _types = new(() => [.. Types(host.Compilation.Assembly.GlobalNamespace).Where(static type => !type.IsAbstract)]);

    internal sealed record Edge(ISymbol Caller, ISymbol Member, ImmutableArray<ISymbol> Bodies, ISymbol? Taker, Location Site, ISymbol? Consumer = null);

    // --- [QUERIES]

    internal IEnumerable<(ISymbol Root, ImmutableArray<ISymbol> Bodies, Location Site)> Reached(
        IEnumerable<ISymbol> roots, Func<ISymbol, bool> isTarget, Func<ISymbol, bool> stops, Func<Edge, bool>? skips = null)
        => from root in roots.Distinct(SymbolEqualityComparer.Default)
           from site in (
               from body in TraverseBreadthFirst([Node(root)], body => EdgesFrom(body, stops, skips).SelectMany(static edge => edge.Bodies), SymbolEqualityComparer.Default)
               from edge in EdgesFrom(body, stops, skips)
               where isTarget(edge.Member)
               select edge).ToLookup(static edge => edge.Site)
           select (root, site.SelectMany(static edge => edge.Bodies).Distinct(SymbolEqualityComparer.Default).ToImmutableArray(), site.Key);

    internal IEnumerable<Edge> EdgesFrom(ISymbol body, Func<ISymbol, bool> stops, Func<Edge, bool>? skips = null)
        => stops(body)
            ? []
            : _edges[body].Concat(body is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var type } ? _edges[Node(type)] : [])
                .Where(edge => edge.Taker is not IEventSymbol && !stops(edge.Member) && (edge.Taker is null || !stops(edge.Taker)) && skips?.Invoke(edge) is not true);

    internal IEnumerable<ISymbol> HandlersOf(Func<ISymbol, bool> isTaker)
        => _edges.SelectMany(static rows => rows).Where(edge => edge.Taker is { } taker && isTaker(taker)).SelectMany(static edge => edge.Bodies).Distinct(SymbolEqualityComparer.Default);

    internal IEnumerable<(INamedTypeSymbol Type, IMethodSymbol Method)> Implementations(ImmutableArray<ISymbol> members)
        => members.Distinct(SymbolEqualityComparer.Default).SelectMany(member => _implementations.GetOrAdd(member, ImplementationsOf));

    private ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> ImplementationsOf(ISymbol member)
        => member.ContainingType is not { } owner
            ? []
            : owner.TypeKind is TypeKind.Interface
                ? [
                    .. from type in _types.Value
                       from contract in type.AllInterfaces
                       where IsSame(contract, owner)
                       from declared in contract.GetMembers(member.Name)
                       where IsSame(declared, member)
                       let implemented = type.FindImplementationForInterfaceMember(declared) as IMethodSymbol
                       where implemented is not null
                       select (type, implemented),
                ]
                : [
                    .. from type in _types.Value
                       where InheritsFrom(type, owner)
                       from method in BaseTypesAndSelf(type).TakeWhile(ancestor => !IsSame(ancestor, owner)).SelectMany(ancestor => ancestor.GetMembers(member.Name)).OfType<IMethodSymbol>()
                           .Where(declared => OverriddenMembersAndSelf(declared).Any(overridden => IsSame(overridden, member))).Take(1)
                       select (type, method),
                ];

    // --- [NODES]

    internal static IEnumerable<INamedTypeSymbol> Types(INamespaceOrTypeSymbol container)
        => container.GetTypeMembers().SelectMany(static type => Types(type).Prepend(type))
            .Concat(container is INamespaceSymbol scope ? scope.GetNamespaceMembers().SelectMany(Types) : []);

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

    private static ImmutableArray<ISymbol> Bodies(IMethodSymbol method, bool isDirect = false) => IsInSource(method) && (isDirect || IsNonVirtual(method)) ? [Node(method)] : [];

    // --- [EDGES]

    internal static IEnumerable<Edge> Edges(CompilationStart host, IOperation operation, OperationAnalysisContext analysis) {
        if (!s_kinds.Contains(operation.Kind) || (operation is not IEventAssignmentOperation { Adds: true } && TargetSymbol(operation) is null) || IsInside<INameOfOperation>(operation))
            return [];

        ImmutableArray<(ISymbol Member, ImmutableArray<ISymbol> Bodies)> calls = [.. Calls(host, operation, analysis)];
        ImmutableArray<(IOperation Value, ISymbol Taker)> callbacks = [.. Callbacks(operation).Where(static callback => callback.Value.Type?.TypeKind is TypeKind.Delegate)];
        if (calls.IsEmpty && callbacks.IsEmpty) return [];

        ISymbol caller = Caller(operation, analysis);
        Location site = operation.Syntax.GetLocation();
        ISymbol? consumer = callbacks.IsEmpty ? null : ExplicitParent(operation) is { } parent ? TargetSymbol(parent) : null;
        return [
            .. from call in calls
               select new Edge(caller, OriginalDeclaration(call.Member), call.Bodies, Taker: null, site),
            .. from callback in callbacks
               from method in Targets(host, callback.Value, analysis)
               select new Edge(caller, OriginalDeclaration(method), Bodies(method), OriginalDeclaration(callback.Taker), callback.Value.Syntax.GetLocation(), consumer),
        ];
    }

    internal static IEnumerable<IMethodSymbol> Targets(CompilationStart host, IOperation value, OperationAnalysisContext analysis)
        => SkipConversions(value) switch {
            var target when DelegateMethod(target) is { } method => [method],
            var source => host.Flow(source, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(source).Select(DelegateMethod).OfType<IMethodSymbol>(),
        };

    internal static ImmutableArray<IArgumentOperation> Arguments(IOperation operation)
        => operation switch {
            IInvocationOperation call => call.Arguments,
            IObjectCreationOperation creation => creation.Arguments,
            _ => [],
        };

    internal static IOperation? Instance(IOperation operation)
        => operation switch {
            IInvocationOperation call => call.Instance,
            IMemberReferenceOperation reference => reference.Instance,
            _ => null,
        };

    private static IMethodSymbol? DelegateMethod(IOperation value)
        => value switch {
            IMethodReferenceOperation reference => reference.Method,
            IAnonymousFunctionOperation function => function.Symbol,
            IFlowAnonymousFunctionOperation function => function.Symbol,
            IDelegateCreationOperation creation => DelegateMethod(creation.Target),
            _ => null,
        };

    private static IEnumerable<(ISymbol Member, ImmutableArray<ISymbol> Bodies)> Calls(CompilationStart host, IOperation operation, OperationAnalysisContext analysis)
        => operation switch {
            IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } invoked }
                => from method in Targets(host, invoked, analysis) select ((ISymbol)method, Bodies(method)),
            IInvocationOperation { IsVirtual: var isVirtual, TargetMethod: var method } => [(method, Bodies(method, !isVirtual))],
            IPropertyReferenceOperation { Property: var property, Instance: var receiver } reference
                => [(property, [.. Accessors(reference).SelectMany(accessor => Bodies(accessor, receiver?.Syntax is BaseExpressionSyntax))])],
            IEventReferenceOperation { Event: var raised, Instance: var receiver, Parent: IEventAssignmentOperation { Adds: var adds } }
                => [(raised, (adds ? raised.AddMethod : raised.RemoveMethod) is { } accessor ? Bodies(accessor, receiver?.Syntax is BaseExpressionSyntax) : [])],
            IEventReferenceOperation { Event: var raised } => [(raised, [])],
            _ when TargetSymbol(operation) is IMethodSymbol method => [(method, Bodies(method))],
            _ => [],
        };

    private static IEnumerable<IMethodSymbol> Accessors(IPropertyReferenceOperation reference)
        => (IsWriteOnly(reference) ? null : reference.Property.GetMethod, IsWrite(reference) ? reference.Property.SetMethod : null) switch {
            ( { } get, { } set) => [get, set],
            ( { } get, null) => [get],
            (null, { } set) => [set],
            _ => [],
        };

    private static IEnumerable<(IOperation Value, ISymbol Taker)> Callbacks(IOperation operation)
        => operation switch {
            IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised }, HandlerValue: var handler } => [(handler, raised)],
            IInvocationOperation or IObjectCreationOperation when TargetSymbol(operation) is { } taker
                => Arguments(operation).SelectMany(static IEnumerable<IOperation> (argument) => SkipConversions(argument.Value) switch {
                    IArrayCreationOperation { Initializer.ElementValues: var values } => values,
                    ICollectionExpressionOperation { Elements: var elements } => elements,
                    var value => [value],
                }).Select(value => (value, taker)),
            _ => [],
        };
}
