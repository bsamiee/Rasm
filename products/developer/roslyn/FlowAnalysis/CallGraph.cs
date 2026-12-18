using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CallGraph(CompilationStart host) {
    internal static readonly ImmutableArray<OperationKind> s_kinds = [
        OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.PropertyReference, OperationKind.EventReference, OperationKind.EventAssignment,
        OperationKind.Binary, OperationKind.Unary, OperationKind.Conversion, OperationKind.CompoundAssignment, OperationKind.Increment, OperationKind.Decrement,
    ];

    private readonly ConditionalWeakTable<IOperation, object> _seen = new();

    private readonly ConcurrentQueue<(ISymbol Caller, Edge Edge)> _rows = new();

    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)>> _implementations = new(SymbolEqualityComparer.Default);

    private readonly Lazy<ImmutableArray<INamedTypeSymbol>> _types = new(() => [.. Types(host.Compilation.Assembly.GlobalNamespace).Where(static type => !type.IsAbstract)]);

    internal sealed record Edge(ISymbol Member, ImmutableArray<ISymbol> Bodies, ISymbol? Taker, SyntaxReference Site, ISymbol? Consumer = null);

    private ILookup<ISymbol, Edge> Edges => field ??= _rows.ToLookup(static row => row.Caller, static row => row.Edge, SymbolEqualityComparer.Default);

    internal void See(IOperation found, OperationAnalysisContext analysis) {
        if ((found is not IEventAssignmentOperation && Target(found) is null) || _seen.TryGetValue(found, out _) || Inside<INameOfOperation>(found)) return;
        object claim = new();
        if (!ReferenceEquals(_seen.GetValue(found, _ => claim), claim)) return;

        ISymbol caller = Caller(found, analysis);
        foreach (Edge edge in Called(found, found.Syntax.GetReference(), analysis)) _rows.Enqueue((caller, edge));
    }

    // --- [QUERIES]

    internal IEnumerable<(ISymbol Root, ImmutableArray<ISymbol> Bodies, SyntaxReference Site)> Reached(
        IEnumerable<ISymbol> roots, Func<ISymbol, bool> target, Func<ISymbol, bool> stops, Func<Edge, bool>? skip = null)
        => from root in roots.Distinct(SymbolEqualityComparer.Default)
           from site in (
               from body in SymbolFacts.Reached([Node(root)], held => Leaving(held, stops, skip).SelectMany(static edge => edge.Bodies), SymbolEqualityComparer.Default)
               from edge in Leaving(body, stops, skip)
               where target(edge.Member)
               select edge).ToLookup(static edge => edge.Site)
           select (root, site.SelectMany(static edge => edge.Bodies).Distinct(SymbolEqualityComparer.Default).ToImmutableArray(), site.Key);

    internal bool Touches(ISymbol caller, Func<ISymbol, bool> target) => Edges[Node(caller)].Any(edge => target(edge.Member));

    internal IEnumerable<ISymbol> Given(Func<ISymbol, bool> taker)
        => Edges.SelectMany(static row => row).Where(edge => edge.Taker is { } held && taker(held)).SelectMany(static edge => edge.Bodies).Distinct(SymbolEqualityComparer.Default);

    internal IEnumerable<(INamedTypeSymbol Type, IMethodSymbol Method)> Implementations(ImmutableArray<ISymbol> entries)
        => entries.Distinct(SymbolEqualityComparer.Default).SelectMany(entry => _implementations.GetOrAdd(entry, Implementing));

    private ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> Implementing(ISymbol entry)
        => [
            .. from type in _types.Value
               from method in entry.ContainingType?.TypeKind is TypeKind.Interface
                   ? type.AllInterfaces.Where(face => Same(face, entry.ContainingType)).SelectMany(face => face.GetMembers(entry.Name))
                       .Where(contract => Same(contract, entry)).Select(type.FindImplementationForInterfaceMember).OfType<IMethodSymbol>()
                   : Bases(type).TakeWhile(held => !Same(held, entry.ContainingType)).SelectMany(held => held.GetMembers(entry.Name)).OfType<IMethodSymbol>()
                       .Where(held => Overridden(held).Any(overridden => Same(overridden, entry))).Take(1)
               select (type, method),
        ];

    internal IEnumerable<IMethodSymbol> Targets(IOperation value, OperationAnalysisContext analysis)
        => Stripped(value) switch {
            IConditionalAccessInstanceOperation tested
                when Ancestor<IConditionalAccessOperation>(tested, static _ => true) is { Operation: var receiver }
                => Targets(receiver, analysis),
            var held when Handled(held) is { } body => [body],
            var held => host.Flow(held, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(held).Select(Handled).OfType<IMethodSymbol>(),
        };

    private static IMethodSymbol? Handled(IOperation origin)
        => origin switch {
            IMethodReferenceOperation reference => reference.Method,
            IAnonymousFunctionOperation function => function.Symbol,
            IFlowAnonymousFunctionOperation function => function.Symbol,
            IDelegateCreationOperation creation => Handled(creation.Target),
            _ => null,
        };

    internal static IEnumerable<INamedTypeSymbol> Types(INamespaceOrTypeSymbol owner)
        => owner.GetMembers().OfType<INamespaceOrTypeSymbol>().SelectMany(static held => held is INamedTypeSymbol type ? Types(type).Prepend(type) : Types(held));

    // --- [NODES]

    internal static ISymbol Node(ISymbol symbol)
        => Declaration(symbol) switch {
            IMethodSymbol { PartialImplementationPart: { } body } => body,
            var held => held,
        };

    internal static ISymbol Caller(IOperation found, OperationAnalysisContext analysis)
        => Node(Ancestor<IOperation>(found, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
            IAnonymousFunctionOperation function => function.Symbol,
            ILocalFunctionOperation function => function.Symbol,
            _ when analysis.ContainingSymbol is { IsStatic: false, ContainingType: { } made } and (IFieldSymbol or IPropertySymbol or IEventSymbol) => made,
            _ => analysis.ContainingSymbol,
        });

    private static ImmutableArray<ISymbol> Bodies(IMethodSymbol method) => IsInSource(method) && FixedDispatch(method) ? [Node(method)] : [];

    private IEnumerable<Edge> Leaving(ISymbol body, Func<ISymbol, bool> stops, Func<Edge, bool>? skip)
        => stops(body)
            ? []
            : Edges[body].Concat(body is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var made } ? Edges[Node(made)] : [])
                .Where(edge => edge.Taker is not IEventSymbol && !stops(edge.Member) && (edge.Taker is null || !stops(edge.Taker))
                    && skip?.Invoke(edge) is not true);

    // --- [EDGES]

    private IEnumerable<Edge> Called(IOperation found, SyntaxReference site, OperationAnalysisContext analysis)
        => found switch {
            IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised }, HandlerValue: var handler }
                => Handed([handler], raised, analysis),
            IInvocationOperation { TargetMethod: { MethodKind: MethodKind.DelegateInvoke } method, Instance: { } held } call => [
                .. Targets(held, analysis).Select(body => new Edge(Declaration(body), Bodies(body), Taker: null, site)),
                .. Handed(call.Arguments.SelectMany(Passed), method, analysis),
            ],
            IInvocationOperation { TargetMethod: var method } call => [
                new(Declaration(method), !call.IsVirtual && IsInSource(method) ? [Node(method)] : Bodies(method), Taker: null, site),
                .. Handed(call.Arguments.SelectMany(Passed), method, analysis, Consumer(call) is { } outer ? Target(outer) : null),
            ],
            IObjectCreationOperation { Constructor: { } made } creation => [
                new(Declaration(made), Bodies(made), Taker: null, site),
                .. Handed(creation.Arguments.SelectMany(Passed), made, analysis),
            ],
            IPropertyReferenceOperation { Property: var property, Instance: var receiver } reference => [
                new(
                    Declaration(property),
                    [.. Accessors(reference).Where(accessor => IsInSource(accessor) && (receiver?.Syntax is BaseExpressionSyntax || FixedDispatch(accessor))).Select(Node)],
                    Taker: null,
                    site),
            ],
            IEventReferenceOperation { Event: var raised, Parent: var parent } => [
                new(Declaration(raised), parent is IEventAssignmentOperation assignment && (assignment.Adds ? raised.AddMethod : raised.RemoveMethod) is { } accessor
                    ? Bodies(accessor) : [], Taker: null, site),
            ],
            _ when Target(found) is IMethodSymbol method => [new(Declaration(method), Bodies(method), Taker: null, site)],
            _ => [],
        };

    private IEnumerable<Edge> Handed(IEnumerable<IOperation> values, ISymbol taker, OperationAnalysisContext analysis, ISymbol? consumer = null)
        => from value in values
           where value.Type?.TypeKind is TypeKind.Delegate
           let site = value.Syntax.GetReference()
           from body in Targets(value, analysis)
           select new Edge(Declaration(body), Bodies(body), Declaration(taker), site, consumer);

    private static IEnumerable<IOperation> Passed(IArgumentOperation argument)
        => Stripped(argument.Value) switch {
            IArrayCreationOperation { Initializer.ElementValues: var values } => values,
            ICollectionExpressionOperation { Elements: var elements } => elements,
            var value => [value],
        };

    private static IEnumerable<IMethodSymbol> Accessors(IPropertyReferenceOperation reference)
        => [
            .. !Overwritten(reference) && reference.Property.GetMethod is { } get ? [get] : Array.Empty<IMethodSymbol>(),
            .. Written(reference) && reference.Property.SetMethod is { } set ? [set] : Array.Empty<IMethodSymbol>(),
        ];
}
