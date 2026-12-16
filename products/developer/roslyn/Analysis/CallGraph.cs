using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CallGraph(Host host) {
    internal static readonly ImmutableArray<OperationKind> s_kinds = [
        OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.PropertyReference, OperationKind.EventReference, OperationKind.EventAssignment,
    ];

    private readonly ConcurrentDictionary<Place, (ISymbol Caller, ImmutableArray<Edge> Edges)> _rows = new();

    private readonly record struct Place(SyntaxTree Tree, TextSpan Span, OperationKind Kind, bool Implicit);

    private sealed record Edge(ISymbol Member, ImmutableArray<ISymbol> Bodies, ISymbol? Taker, SyntaxReference Site);

    private ILookup<ISymbol, Edge> Edges
        => field ??= _rows.Values.SelectMany(static row => row.Edges.Select(edge => (row.Caller, Edge: edge)))
            .ToLookup(static row => row.Caller, static row => row.Edge, SymbolEqualityComparer.Default);

    internal void See(IOperation found, OperationAnalysisContext analysis) {
        Place place = new(found.Syntax.SyntaxTree, found.Syntax.Span, found.Kind, found.IsImplicit);
        if (!_rows.ContainsKey(place)) _rows.TryAdd(place, (Caller(found, analysis), [.. Called(found, found.Syntax.GetReference(), analysis)]));
    }

    // --- [QUERIES]

    internal IEnumerable<(ISymbol Root, ImmutableArray<ISymbol> Bodies, SyntaxReference Site)> Reached(IEnumerable<ISymbol> roots, Func<ISymbol, bool> target, Func<ISymbol, bool> stops)
        => from root in roots.Distinct(SymbolEqualityComparer.Default)
           from site in (
               from body in Semantics.Reached([Node(root)], held => Leaving(held, stops).SelectMany(static edge => edge.Bodies), SymbolEqualityComparer.Default)
               from edge in Leaving(body, stops)
               where target(edge.Member)
               select edge).ToLookup(static edge => edge.Site)
           select (root, site.SelectMany(static edge => edge.Bodies).Distinct(SymbolEqualityComparer.Default).ToImmutableArray(), site.Key);

    internal bool Touches(ISymbol caller, Func<ISymbol, bool> target) => Edges[Node(caller)].Any(edge => target(edge.Member));

    internal IEnumerable<ISymbol> Given(Func<ISymbol, bool> taker)
        => Edges.SelectMany(static row => row).Where(edge => edge.Taker is { } held && taker(held)).SelectMany(static edge => edge.Bodies).Distinct(SymbolEqualityComparer.Default);

    internal IEnumerable<(INamedTypeSymbol Type, IMethodSymbol Method)> Implementations(ImmutableArray<ISymbol> entries)
        => from type in entries.IsEmpty ? [] : Types(host.Compilation.Assembly.GlobalNamespace)
           where !type.IsAbstract
           from entry in entries
           from method in Bases(type).TakeWhile(held => !Same(held, entry.ContainingType)).SelectMany(held => held.GetMembers(entry.Name)).OfType<IMethodSymbol>()
               .Where(held => Overridden(held).Any(overridden => Same(overridden, entry))).Take(1)
           select (type, method);

    internal IEnumerable<IMethodSymbol> Targets(IOperation value, OperationAnalysisContext analysis)
        => Stripped(value) switch {
            IConditionalAccessInstanceOperation tested
                when Ancestor<IConditionalAccessOperation>(tested, access => access.Operation.Syntax == tested.Syntax) is { Operation: var receiver }
                => Targets(receiver, analysis),
            var held when Handled(held) is { } body => [body],
            var held => host.Flow(held, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(held).Select(Handled).OfType<IMethodSymbol>(),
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

    private static ImmutableArray<ISymbol> Bodies(IMethodSymbol method, bool direct) => Sourced(method) && (direct || FixedDispatch(method)) ? [Node(method)] : [];

    private IEnumerable<Edge> Leaving(ISymbol body, Func<ISymbol, bool> stops)
        => stops(body)
            ? []
            : Edges[body].Concat(body is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var made } ? Edges[Node(made)] : [])
                .Where(edge => edge.Taker is not IEventSymbol && !stops(edge.Member) && (edge.Taker is null || !stops(edge.Taker)));

    // --- [EDGES]

    private IEnumerable<Edge> Called(IOperation found, SyntaxReference site, OperationAnalysisContext analysis)
        => found switch {
            IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised }, HandlerValue: var handler }
                => Handed([handler], raised, analysis),
            IMemberReferenceOperation when Ancestor<IOperation>(found, static held => held is not IMemberReferenceOperation) is INameOfOperation => [],
            IInvocationOperation { TargetMethod: { MethodKind: MethodKind.DelegateInvoke } method, Instance: { } held } call => [
                .. Targets(held, analysis).Select(body => new Edge(Declaration(body), Bodies(body, direct: false), Taker: null, site)),
                .. Handed(call.Arguments.SelectMany(Passed), method, analysis),
            ],
            IInvocationOperation { TargetMethod: var method } call => [
                new(Declaration(method), Bodies(method, !call.IsVirtual), Taker: null, site),
                .. Handed(call.Arguments.SelectMany(Passed), method, analysis),
            ],
            IObjectCreationOperation { Constructor: { } made } creation => [
                new(Declaration(made), Bodies(made, direct: true), Taker: null, site),
                .. Handed(creation.Arguments.SelectMany(Passed), made, analysis),
            ],
            IPropertyReferenceOperation { Property: var property, Instance: var receiver } reference => [
                new(Declaration(property), [.. Accessors(reference).SelectMany(accessor => Bodies(accessor, receiver is { Syntax: BaseExpressionSyntax }))], Taker: null, site),
            ],
            IEventReferenceOperation { Event: var raised } => [new(Declaration(raised), Bodies: [], Taker: null, site)],
            _ => [],
        };

    private IEnumerable<Edge> Handed(IEnumerable<IOperation> values, ISymbol taker, OperationAnalysisContext analysis)
        => from value in values
           where value.Type?.TypeKind is TypeKind.Delegate
           let site = value.Syntax.GetReference()
           from body in Targets(value, analysis)
           select new Edge(Declaration(body), Bodies(body, direct: false), Declaration(taker), site);

    private static IEnumerable<IOperation> Passed(IArgumentOperation argument)
        => Stripped(argument.Value) switch {
            IArrayCreationOperation { Initializer.ElementValues: var values } => values,
            ICollectionExpressionOperation { Elements: var elements } => elements,
            var value => [value],
        };

    private static IEnumerable<IMethodSymbol> Accessors(IPropertyReferenceOperation reference)
        => new[] {
            Overwritten(reference) ? null : reference.Property.GetMethod,
            Written(reference) ? reference.Property.SetMethod : null,
        }.OfType<IMethodSymbol>();
}
