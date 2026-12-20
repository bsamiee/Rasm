using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.CallReachability;

// --- [MODELS] --------------------------------------------------------------------------

internal enum ExecutionThread {
    Inherited,
    Interface,
    Worker,
    Unknown,
}

internal closed record Observation {
    internal sealed record Call(CallGraph.Edge Edge, ExecutionThread Thread, ISymbol? Worker, string? Read) : Observation;

    internal sealed record Constructor(ISymbol Owner, IMethodSymbol Target) : Observation;

    internal sealed record Mode(ISymbol Owner, ExecutionThread Thread, ISymbol? Field = null) : Observation;

    internal sealed record Document(Location Site, ISymbol? Parameter, ImmutableArray<object> Identity, ImmutableArray<ISymbol> Origins) : Observation;

    internal sealed record Record(Location Site, ImmutableArray<object> Identity) : Observation;

    internal sealed record ParallelCall(Location Site, Location Name, IMethodSymbol Method) : Observation;

    internal sealed record Loop(ISymbol Body, Location Site) : Observation;

    internal sealed record TokenUse(ISymbol Source, ISymbol? Parameter, Location Site) : Observation;

    internal sealed record AssemblyResolver : Observation;

    internal sealed record Unconditional(Location Site) : Observation;

    internal sealed record SdkReference(ISymbol Body, ISymbol Member, Location Site) : Observation;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Reachability(CompilationStart host, RhinoCommonSymbols rhino, GrasshopperSymbols grasshopper)
    : ScopeAnalyzer<Observation, CompilationAnalysisContext> {
    private readonly ComponentThreading _components = new(host, grasshopper);

    private readonly ThreadAccess _threads = new(host, rhino, grasshopper);

    private readonly DocumentEdits _documents = new(host, rhino);

    private readonly Solution _solution = new(host, rhino, grasshopper);

    private readonly ConditionalWeakTable<IOperation, Body> _bodies = new();

    private readonly ImmutableArray<ISymbol> _resolvers = host.Members("O:RhinoInside.Resolver.Initialize");

    private readonly ImmutableArray<ISymbol> _resolverEvents = host.Members(
        "E:System.Runtime.Loader.AssemblyLoadContext.Resolving", $"E:{typeof(AppDomain).FullName}.{nameof(AppDomain.AssemblyResolve)}");

    private sealed record Body(bool ChangesThread, ImmutableArray<IOperation> Records);

    internal override ImmutableArray<OperationKind> Kinds => field.IsDefault ? field = [
        .. CallGraph.s_kinds,
        .. grasshopper.Tokens.IsEmpty ? [] : new[] { OperationKind.Loop },
        .. _resolvers.IsEmpty ? [] : new[] {
            OperationKind.FieldReference, OperationKind.MethodReference, OperationKind.TypeOf, OperationKind.DefaultValue, OperationKind.IsType,
            OperationKind.VariableDeclarator, OperationKind.TypePattern, OperationKind.DeclarationPattern, OperationKind.RecursivePattern,
        },
    ] : field;

    internal override bool ReadsBlocks => grasshopper.InterfaceThread is not null;

    protected override IEnumerable<Observation> Facts(OperationBlockAnalysisContext block) => _components.Facts(block);

    protected override IEnumerable<Observation> Facts(IOperation operation, OperationAnalysisContext analysis) {
        ImmutableArray<CallGraph.Edge> edges = [.. CallGraph.Edges(host, operation, analysis)];
        DataFlow? flow = null;
        DataFlow Flow() => flow ??= host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
        return [
            .. edges.IsEmpty ? [] : Calls(operation, edges, Flow, analysis.CancellationToken),
            .. grasshopper.Processes.IsEmpty ? [] : _solution.Facts(operation, analysis, Flow),
            .. _resolvers.IsEmpty ? [] : ResolverFacts(operation, analysis, edges, Flow),
        ];
    }

    private IEnumerable<Observation> Calls(IOperation operation, ImmutableArray<CallGraph.Edge> edges, Func<DataFlow> flow, CancellationToken token) {
        Body body = _bodies.GetValue(ContainingBody(operation), Describe);
        return [
            .. _threads.Calls(operation, edges, body.ChangesThread, flow, token),
            .. _documents.Facts(operation, edges, body.Records, flow),
        ];
    }

    private Body Describe(IOperation body) {
        ImmutableArray<IOperation> boundaries = [
            .. body.DescendantsAndSelf(static step => step is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .Where(step => step is IAwaitOperation || rhino.TestsThread(step) || _documents.IsUndoStart(TargetSymbol(step))),
        ];
        return new(boundaries.Any(step => step is IAwaitOperation || rhino.TestsThread(step)), [.. boundaries.Where(step => _documents.IsUndoStart(TargetSymbol(step)))]);
    }

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<Observation> facts, CompilationAnalysisContext end) {
        ImmutableArray<Observation.Call> calls = [.. facts.OfType<Observation.Call>()];
        CallGraph graph = new(host, calls.Select(static call => call.Edge));
        ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> commands = [.. graph.Implementations(rhino.RunCommand)];
        ImmutableArray<(IMethodSymbol Process, ImmutableArray<ExecutionThread> Threads)> solves = [.. _components.Solves(graph, facts)];
        ImmutableArray<(ISymbol Solve, ImmutableArray<ISymbol> Bodies)> solutions = [
            .. from solve in solves.Select(static solve => CallGraph.Node(solve.Process)).Distinct(SymbolEqualityComparer.Default)
               select (solve, Bodies(graph, [solve], static _ => false).ToImmutableArray()),
        ];
        ImmutableArray<Observation.Document> documents = [.. facts.OfType<Observation.Document>()];
        ImmutableHashSet<Location> headless = _documents.HeadlessSites(documents);
        return [
            .. Scripts(graph, commands),
            .. _documents.Unrecorded(graph, documents, facts.OfType<Observation.Record>(), headless, end.CancellationToken),
            .. _threads.Find(graph, calls, commands, solves, solutions, headless, end.CancellationToken),
            .. _solution.Find(graph, facts, solutions, headless, end.CancellationToken),
            .. _resolvers.IsEmpty || facts.OfType<Observation.AssemblyResolver>().Any() ? [] : ResolverOrder(graph, facts),
        ];
    }

    internal static IEnumerable<ISymbol> Bodies(CallGraph graph, IEnumerable<ISymbol> roots, Func<ISymbol, bool> stops)
        => TraverseBreadthFirst(roots.Select(CallGraph.Node), body => graph.EdgesFrom(body, stops).SelectMany(static edge => edge.Bodies), SymbolEqualityComparer.Default);

    internal static string? Source(Location site, CancellationToken token) => site.SourceTree?.GetText(token).ToString(site.SourceSpan);

    // --- [SCRIPTS]

    private IEnumerable<Diagnostic> Scripts(CallGraph graph, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> commands) {
        bool IsPosted(ISymbol member) => IsOneOf(member, rhino.AsynchronousDispatchers);
        return [
            .. from watcher in rhino.Deletions
               from call in graph.Reached(graph.HandlersOf(raised => IsSame(raised, watcher)), rhino.Edits.IsScript, IsPosted)
               group DisplayName(watcher) by call.Site into sites
               select Diagnostic.Create(Descriptors.ScriptInEventWatcher, sites.Key, sites.OrderBy(static name => name, StringComparer.Ordinal).First()),
            .. from command in commands
               let style = BaseTypesAndSelf(command.Type).Select(type => FindAttribute(type, rhino.CommandStyle)).FirstOrDefault(static attribute => attribute is not null)
               where style?.ConstructorArguments is not [{ Value: int flags }] || rhino.ScriptRunner?.ConstantValue is not int runner || (flags & runner) is 0
               where graph.Reached([command.Method], rhino.Edits.IsScript, member => IsPosted(member) || rhino.Workers.Contains(member)).Any()
               from location in command.Type.Locations.Where(static location => location.IsInSource).Take(1)
               select Diagnostic.Create(Descriptors.ScriptRunner, location, command.Type.Name),
        ];
    }

    // --- [RESOLVERS]

    private IEnumerable<Observation> ResolverFacts(IOperation operation, OperationAnalysisContext analysis, ImmutableArray<CallGraph.Edge> edges, Func<DataFlow> flow)
        => operation switch {
            IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised } } when IsOneOf(raised, _resolverEvents) => [new Observation.AssemblyResolver()],
            _ when operation.ConstantValue.HasValue || IsInside<INameOfOperation>(operation) || IsInside<IAttributeOperation>(operation) => [],
            _ when ReferencedSdkMember(operation) is { } member => [new Observation.SdkReference(CallGraph.Caller(operation, analysis), member, operation.Syntax.GetLocation())],
            _ when edges.Any(edge => edge.Taker is null && (!edge.Bodies.IsEmpty || IsOneOf(edge.Member, _resolvers))) && ContainingBody(operation) == Root(operation)
                && flow().Before(Root(operation), step => step == operation) is ( { IsEmpty: false }, false) => [new Observation.Unconditional(operation.Syntax.GetLocation())],
            _ => [],
        };

    private IEnumerable<Diagnostic> ResolverOrder(CallGraph graph, ImmutableArray<Observation> facts) {
        ImmutableHashSet<Location> unconditional = [.. facts.OfType<Observation.Unconditional>().Select(static call => call.Site)];
        bool Initializes(ISymbol member) => IsOneOf(member, _resolvers);
        return from references in facts.OfType<Observation.SdkReference>().GroupBy(static reference => reference.Body, SymbolEqualityComparer.Default)
               where graph.EdgesFrom(references.Key, static _ => false, static edge => edge.Taker is not null).Any(edge => Initializes(edge.Member)
                   || graph.Reached(edge.Bodies, Initializes, static _ => false, inner => inner.Taker is not null || !unconditional.Contains(inner.Site)).Any())
               let first = references.OrderBy(static reference => reference.Site.SourceSpan.Start).First()
               let name = first.Member is ITypeSymbol type ? type.ToDisplayString(s_displayFormat) : DisplayName(first.Member)
               select Diagnostic.Create(Descriptors.TypeBeforeResolver, first.Site, name, DisplayName(_resolvers[0]));
    }

    private ISymbol? ReferencedSdkMember(IOperation operation)
        => operation switch {
            ITypeOfOperation reference => SdkType(reference.TypeOperand),
            IIsTypeOperation test => SdkType(test.TypeOperand),
            IVariableDeclaratorOperation declaration => SdkType(declaration.Symbol.Type),
            IPatternOperation pattern => SdkType(pattern.NarrowedType),
            _ when TargetSymbol(operation) is { } target && InAssemblyOf(target, rhino.Document) => target,
            _ when TargetSymbol(operation) is IMethodSymbol method
                => method.TypeArguments.Select(SdkType).FirstOrDefault(static type => type is not null) ?? SdkType(method.ContainingType) ?? SdkType(operation.Type),
            _ => SdkType(TargetSymbol(operation)?.ContainingType) ?? SdkType(operation.Type),
        };

    private ITypeSymbol? SdkType(ITypeSymbol? type)
        => type switch {
            null => null,
            _ when InAssemblyOf(type, rhino.Document) => type,
            IArrayTypeSymbol array => SdkType(array.ElementType),
            IPointerTypeSymbol pointer => SdkType(pointer.PointedAtType),
            INamedTypeSymbol named => named.TypeArguments.Select(SdkType).FirstOrDefault(static found => found is not null) ?? SdkType(named.ContainingType),
            IFunctionPointerTypeSymbol { Signature: var signature }
                => SdkType(signature.ReturnType) ?? signature.Parameters.Select(parameter => SdkType(parameter.Type)).FirstOrDefault(static found => found is not null),
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CallReachabilityRule() : CompilationStartAnalyzer(
    Descriptors.ScriptRunner, Descriptors.ScriptInEventWatcher, Descriptors.UnrecordedEdit, Descriptors.BackgroundControl, Descriptors.MainThreadDispatch, Descriptors.UiThreadRead,
    Descriptors.UiThreadSolve, Descriptors.UnbudgetedParallel, Descriptors.SolveWrite, Descriptors.UncancelledSolve, Descriptors.TypeBeforeResolver) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new RhinoCommonSymbols(start)) is var rhino && host.Table(static start => new GrasshopperSymbols(start)) is var grasshopper
            && (rhino.Document is not null || rhino.Control is not null || grasshopper.Component is not null)
            ? [new AnalyzerAction.CompilationEnd(() => new Reachability(host, rhino, grasshopper))]
            : [];
}
