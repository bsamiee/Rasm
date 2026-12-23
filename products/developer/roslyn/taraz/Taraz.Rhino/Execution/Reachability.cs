using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Documents;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.Grasshopper.Solutions;

namespace Taraz.Rhino.Execution;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ExecutionThread {
    Inherited,
    Interface,
    Worker,
    Unknown,
    Uncaptured,
    SingleIteration,
}

internal closed record Observation {
    internal sealed record Call(CallGraph.Edge Edge, ExecutionThread Thread, ISymbol? Worker, string? Read, bool RequiresMultipleIterations, bool OnCoreThread) : Observation;

    internal sealed record ParameterInvocation(IParameterSymbol Parameter, ExecutionThread Thread, ISymbol? Worker) : Observation;

    internal sealed record Constructor(ISymbol Owner, IMethodSymbol Target) : Observation;

    internal sealed record Mode(ISymbol Owner, ExecutionThread Thread, ISymbol? Field = null) : Observation;

    internal sealed record Document(Location Site, ISymbol? Parameter, ImmutableArray<object> Identity, ImmutableArray<ISymbol> Origins) : Observation;

    internal sealed record Record(Location Site, ImmutableArray<object> Identity) : Observation;

    internal sealed record ParallelCall(Location Site, Location Name, IMethodSymbol Method) : Observation;

    internal sealed record Loop(ISymbol Body, SyntaxReference Syntax) : Observation {
        internal Location Site => Syntax.SyntaxTree.GetLocation(Syntax.Span);
    }

    internal sealed record TokenUse(ISymbol Source, ISymbol? Parameter, Location Site) : Observation;
}

internal sealed class Reachability(CompilationStart host, RhinoCommonSymbols rhino, GrasshopperSymbols grasshopper)
    : ScopeAnalyzer<Observation, CompilationAnalysisContext> {
    private sealed record Body(bool ChangesThread, bool TestsIterations, ImmutableArray<IOperation> Records);

    private readonly ComponentThreading _components = new(host, grasshopper);

    private readonly ThreadAccess _threads = new(host, rhino, grasshopper);

    private readonly DocumentEdits _documents = new(host, rhino);

    private readonly SolutionWork _solution = new(host, rhino, grasshopper);

    private readonly ConditionalWeakTable<IOperation, Body> _bodies = new();

    internal override ImmutableArray<OperationKind> Kinds => field.IsDefault ? field = [
        .. CallGraph.s_kinds,
        .. grasshopper.Tokens.IsEmpty ? [] : new[] { OperationKind.Loop },
    ] : field;

    internal override bool ReadsBlocks => grasshopper.InterfaceThread is not null;

    protected override IEnumerable<Observation> Facts(OperationBlockAnalysisContext block) => _components.Facts(block);

    protected override IEnumerable<Observation> Facts(IOperation operation, OperationAnalysisContext analysis) {
        ImmutableArray<CallGraph.Edge> edges = [.. CallGraph.Edges(host, operation, analysis)];
        DataFlow? flow = null;
        DataFlow Flow() => flow ??= host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
        return [
            .. edges.IsEmpty ? [] : Calls(operation, edges, Flow, analysis.CancellationToken),
            .. _threads.InvokedParameter(operation, analysis.ContainingSymbol, Flow) is { } invocation ? new[] { invocation } : [],
            .. grasshopper.Processes.IsEmpty ? [] : _solution.Facts(operation, analysis, Flow),
        ];
    }

    private IEnumerable<Observation> Calls(IOperation operation, ImmutableArray<CallGraph.Edge> edges, Func<DataFlow> flow, CancellationToken token) {
        Body body = _bodies.GetValue(ContainingBody(operation), Describe);
        return [
            .. _threads.Calls(operation, edges, body.ChangesThread, body.TestsIterations, flow, token),
            .. _documents.Facts(operation, edges, body.Records, flow),
        ];
    }

    private Body Describe(IOperation body) {
        ImmutableArray<IOperation> steps = [.. body.DescendantsAndSelf(static step => step is not (IAnonymousFunctionOperation or ILocalFunctionOperation))];
        return new(steps.Any(step => step is IAwaitOperation || rhino.TestsThread(step)),
            steps.Any(step => IsOneOf(TargetSymbol(step), grasshopper.Iterations)), [.. steps.Where(step => _documents.IsUndoStart(TargetSymbol(step)))]);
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
            .. _threads.Find(graph, calls, commands, solves, facts.OfType<Observation.ParameterInvocation>(), headless, end.CancellationToken),
            .. _solution.Find(graph, facts, solutions, headless, end.CancellationToken),
        ];
    }

    internal static IEnumerable<ISymbol> Bodies(CallGraph graph, IEnumerable<ISymbol> roots, Func<ISymbol, bool> stops)
        => TraverseBreadthFirst(roots.Select(CallGraph.Node), body => graph.EdgesFrom(body, stops).SelectMany(static edge => edge.Bodies), SymbolEqualityComparer.Default);

    internal static string? Source(Location site, CancellationToken token) => site.SourceTree?.GetText(token).ToString(site.SourceSpan);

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
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CallReachabilityRule() : CompilationStartAnalyzer(
    Descriptors.ScriptRunner, Descriptors.ScriptInEventWatcher, Descriptors.UnrecordedEdit, Descriptors.BackgroundControl, Descriptors.MainThreadDispatch, Descriptors.UiThreadRead,
    Descriptors.UiThreadSolve, Descriptors.UnbudgetedParallel, Descriptors.SolveWrite, Descriptors.UncancelledSolve) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new RhinoCommonSymbols(start)) is var rhino && host.Table(static start => new GrasshopperSymbols(start)) is var grasshopper
            && (rhino.Document is not null || rhino.Control is not null || grasshopper.Component is not null)
            ? [new AnalyzerAction.CompilationEnd(() => new Reachability(host, rhino, grasshopper))]
            : [];
}
