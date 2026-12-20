using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.CallReachability;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ThreadAccess(CompilationStart host, RhinoCommonSymbols rhino, GrasshopperSymbols grasshopper) {
    private readonly ImmutableArray<ISymbol> _configurations = host.Members(
        $"O:{typeof(Task).FullName}.{nameof(Task.ConfigureAwait)}", $"O:{typeof(Task<>).FullName}.{nameof(Task<>.ConfigureAwait)}",
        "O:System.Threading.Tasks.ValueTask.ConfigureAwait", "O:System.Threading.Tasks.ValueTask`1.ConfigureAwait");

    private readonly ImmutableArray<ISymbol> _capturingTypes = host.Members(
        $"T:{typeof(Task).FullName}", $"T:{typeof(Task<>).FullName}", "T:System.Threading.Tasks.ValueTask", "T:System.Threading.Tasks.ValueTask`1",
        $"T:{typeof(YieldAwaitable).FullName}");

    private readonly int? _capturingOption = host.Members("F:System.Threading.Tasks.ConfigureAwaitOptions.ContinueOnCapturedContext")
        .OfType<IFieldSymbol>().Select(static option => option.ConstantValue).OfType<int>().Cast<int?>().FirstOrDefault();

    private readonly ImmutableArray<ISymbol> _schedulingMethods = host.Members(
        $"O:{typeof(TaskFactory).FullName}.{nameof(TaskFactory.StartNew)}", $"O:{typeof(TaskFactory<>).FullName}.{nameof(TaskFactory<>.StartNew)}",
        $"O:{typeof(Task).FullName}.{nameof(Task.ContinueWith)}", $"O:{typeof(Task<>).FullName}.{nameof(Task<>.ContinueWith)}");

    private readonly ImmutableArray<ISymbol> _defaultScheduler = host.Members($"P:{typeof(TaskScheduler).FullName}.{nameof(TaskScheduler.Default)}");

    private readonly ImmutableArray<ISymbol> _contextScheduler = host.Members($"M:{typeof(TaskScheduler).FullName}.{nameof(TaskScheduler.FromCurrentSynchronizationContext)}");

    private readonly INamedTypeSymbol? _scheduler = host.Type(typeof(TaskScheduler));

    private readonly ImmutableArray<ISymbol> _timerElapsed = host.Members("E:System.Timers.Timer.Elapsed");

    private readonly ImmutableArray<ISymbol> _timerSynchronization = host.Members("P:System.Timers.Timer.SynchronizingObject");

    private readonly ImmutableArray<ISymbol> _watcherConstructor = host.Members("M:Rhino.EventWatcher.#ctor(System.Boolean)");

    private readonly CallbackDispatch _dispatch = new(host, rhino);

    internal IEnumerable<Observation.Call> Calls(IOperation operation, ImmutableArray<CallGraph.Edge> edges, bool changesThread, Func<DataFlow> flow, CancellationToken token) {
        (ExecutionThread thread, ISymbol? worker) = changesThread ? Context(operation, flow()) : default;
        string? Read(CallGraph.Edge edge)
            => !grasshopper.Processes.IsEmpty && InterfaceKind(edge.Member) is { } kind
                && (edge.Taker is not null || ExplicitParent(operation) is not { } parent || TargetSymbol(parent) is not { } owner || InterfaceKind(owner) is null) ? kind : null;
        return from edge in edges
               let context = Callback(operation, edge, flow, token) ?? (Thread: thread, Worker: worker)
               select new Observation.Call(edge, context.Thread, context.Worker, Read(edge));
    }

    // --- [CALLBACKS]

    private (ExecutionThread Thread, ISymbol? Worker)? Callback(IOperation operation, CallGraph.Edge edge, Func<DataFlow> flow, CancellationToken token)
        => edge.Taker switch {
            null => null,
            _ when _dispatch.Dispatches(operation, edge, flow, token) => (ExecutionThread.Interface, null),
            var taker when IsOneOf(taker, _schedulingMethods) => Scheduler(operation, flow()) switch {
                ExecutionThread.Worker => (ExecutionThread.Worker, taker),
                var thread => (thread, null),
            },
            var taker when rhino.Workers.Contains(taker) => (ExecutionThread.Worker, taker),
            var raised when operation is IEventAssignmentOperation { EventReference: IEventReferenceOperation { Instance: { } source } }
                && (IsOneOf(raised, _timerElapsed) ? !Synchronized(source, operation, flow()) : IsOneOf(raised, rhino.Watchers) && flow().ReachingDefinitions(source).Any(origin
                    => origin is IObjectCreationOperation { Constructor: var constructor, Arguments: [{ Value.ConstantValue: { HasValue: true, Value: true } }] }
                    && IsOneOf(constructor, _watcherConstructor))) => (ExecutionThread.Worker, raised),
            _ => null,
        };

    private ExecutionThread Scheduler(IOperation operation, DataFlow flow) {
        IOperation? Selected(IOperation call) => CallGraph.Arguments(call).FirstOrDefault(argument => IsSame(argument.Parameter?.Type, _scheduler))?.Value;
        IEnumerable<IOperation?> schedulers = Selected(operation) is { } scheduler ? [scheduler]
            : operation is IInvocationOperation { Instance: { } factory } ? flow.ReachingDefinitions(factory).Select(Selected) : [];
        return schedulers.SelectMany(value => value is null ? [ExecutionThread.Inherited] : flow.ReachingDefinitions(value).Select(origin => TargetSymbol(origin) switch {
            var member when IsOneOf(member, _defaultScheduler) => ExecutionThread.Worker,
            var member when IsOneOf(member, _contextScheduler) => ExecutionThread.Interface,
            _ => ExecutionThread.Unknown,
        })).Distinct().ToImmutableArray() switch {
            [var thread] => thread,
            _ => ExecutionThread.Unknown,
        };
    }

    private bool Synchronized(IOperation timer, IOperation site, DataFlow flow) {
        ImmutableArray<object> identity = flow.Identity(timer);
        bool Assigns(IOperation step)
            => step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Instance: { } owner, Property: var property } } assignment
            && IsOneOf(property, _timerSynchronization) && (DataFlow.SameIdentity(flow.Identity(owner), identity)
                || (flow.ReachingDefinitions(timer) is [IObjectCreationOperation creation] && flow.Sets(assignment, creation)));
        return flow.Before(site, Assigns) is ( { IsEmpty: false } writes, false) && writes.All(static write => write is ISimpleAssignmentOperation set && !IsNullConstant(set.Value));
    }

    // --- [RESUMPTION]

    private (ExecutionThread Thread, ISymbol? Worker) Context(IOperation operation, DataFlow flow) {
        bool Guarded(bool onInterface)
            => ContainingBody(operation).Syntax.Span is var extent && flow.Guarded(operation, (condition, outcome)
                => extent.Contains(condition.Syntax.Span) && _dispatch.OnInterface(condition, outcome == onInterface));

        (ImmutableArray<IOperation> nearest, bool entered) = flow.Before(operation, step => rhino.TestsThread(step) || Resumption(step, flow) is not null);
        bool tested = !entered && !nearest.IsEmpty && nearest.All(rhino.TestsThread);
        return tested && Guarded(onInterface: true) ? (ExecutionThread.Interface, null)
            : tested && Guarded(onInterface: false) ? (ExecutionThread.Worker, null)
            : Resumed(nearest.Any(rhino.TestsThread) ? flow.Before(operation, step => Resumption(step, flow) is not null) : (nearest, entered));

        (ExecutionThread, ISymbol?) Resumed((ImmutableArray<IOperation> Awaits, bool FromEntry) paths)
            => paths.Awaits.Select(step => Resumption(step, flow)).FirstOrDefault(static result => result?.Thread is ExecutionThread.Worker) switch {
                { } worker => (paths.FromEntry ? ExecutionThread.Inherited : ExecutionThread.Worker, worker.Worker),
                _ when !paths.FromEntry && !paths.Awaits.IsEmpty => (ExecutionThread.Unknown, null),
                _ => default,
            };
    }

    private (ExecutionThread Thread, ISymbol? Worker)? Resumption(IOperation operation, DataFlow flow)
        => operation is IAwaitOperation { Operation: var awaited } && !BaseTypesAndSelf(awaited.Type).Any(type => IsOneOf(type, _capturingTypes))
            ? flow.ReachingDefinitions(awaited).Select(origin => origin is IInvocationOperation call && IsOneOf(call.TargetMethod, _configurations)
                ? (Method: call.TargetMethod, Captures: Argument(call, 0)?.ConstantValue.Value switch {
                    bool captures => captures,
                    int options when _capturingOption is { } flag => (options & flag) is not 0,
                    _ => (bool?)null,
                })
                : default).ToImmutableArray() switch {
                    var paths when paths.FirstOrDefault(static path => path.Captures is false).Method is { } method => (ExecutionThread.Worker, method),
                    { IsEmpty: false } paths when paths.All(static path => path.Captures is true) => null,
                    _ => (ExecutionThread.Unknown, null),
                }
            : null;

    // --- [ACCESS]

    private string? InterfaceKind(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction } => null,
            _ when rhino.Dispatchers.Contains(member) || IsOneOf(member, rhino.Headless) => null,
            _ when InheritsFrom(member.ContainingType, rhino.Document) => "the Rhino document",
            _ when rhino.IsControlMember(member) => "an Eto control",
            _ when rhino.IsInterfaceType(member.ContainingType) => "a Rhino UI member",
            _ when IsSame(member.ContainingType, rhino.App) && MemberType(member) is var type
                && (rhino.IsInterfaceType(type) || InheritsFrom(type, rhino.Control)) => "a `RhinoApp` UI member",
            _ => null,
        };

    internal IEnumerable<Diagnostic> Find(
        CallGraph graph, ImmutableArray<Observation.Call> calls, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> commands,
        ImmutableArray<(IMethodSymbol Process, ImmutableArray<ExecutionThread> Threads)> solves, ImmutableArray<(ISymbol Solve, ImmutableArray<ISymbol> Bodies)> solutions,
        ImmutableHashSet<Location> headless, CancellationToken token) {
        ImmutableArray<ISymbol> progress = [.. graph.HandlersOf(raised => IsOneOf(raised, grasshopper.AnimationProgress))];
        ImmutableHashSet<ISymbol> solving = [with(SymbolEqualityComparer.Default), .. solutions.SelectMany(static row => row.Bodies), .. Reachability.Bodies(graph, progress, static _ => false)];
        ILookup<Location, Observation.Call> sites = calls.ToLookup(static call => call.Edge.Site);
        IEnumerable<CallGraph.Edge> WorkerEdges(ISymbol body) => graph.EdgesFrom(body, rhino.Dispatchers.Contains,
            edge => sites[edge.Site].Any(static call => call.Thread is ExecutionThread.Interface or ExecutionThread.Unknown));
        IEnumerable<CallGraph.Edge> FromWorkers(IEnumerable<ISymbol> roots)
            => TraverseBreadthFirst(roots, body => WorkerEdges(body).SelectMany(static edge => edge.Bodies), SymbolEqualityComparer.Default).SelectMany(WorkerEdges);

        ImmutableArray<Observation.Call> workers = [.. calls.Where(static call => call.Worker is not null)];
        ImmutableArray<CallGraph.Edge> detached = [.. workers.Where(call => solving.Contains(call.Edge.Caller)).Select(static call => call.Edge)];
        IEnumerable<ISymbol> solverThreads = solves.Where(static solve => solve.Threads.Contains(ExecutionThread.Worker)).Select(static solve => CallGraph.Node(solve.Process))
            .Concat(progress).Concat(detached.SelectMany(static edge => edge.Bodies));
        ILookup<Location, Observation.Call> reads = (
            from edge in FromWorkers(solverThreads).Concat(detached)
            where !headless.Contains(edge.Site)
            from call in sites[edge.Site]
            where call.Read is not null && call.Edge == edge
            select call).ToLookup(static call => call.Edge.Site);
        ILookup<Location, Observation.Call> guarded = calls.Where(call => call is { Thread: ExecutionThread.Worker, Worker: null, Edge.Taker: null }
            && !reads.Contains(call.Edge.Site) && OverriddenMembersAndSelf(call.Edge.Member).Any(rhino.ThreadBound.Contains)).ToLookup(static call => call.Edge.Site);
        return [
            .. from site in guarded
               select Diagnostic.Create(Descriptors.MainThreadDispatch, site.Key, DisplayName(site.First().Edge.Member)),
            .. from site in reads
               let read = site.First()
               select Diagnostic.Create(Descriptors.UiThreadRead, site.Key, read.Edge.Member.Name, read.Read),
            .. from worker in workers.GroupBy(static call => call.Worker, SymbolEqualityComparer.Default)
               let watcher = IsOneOf(worker.Key, rhino.Watchers)
               from edge in FromWorkers(worker.SelectMany(static call => call.Edge.Bodies)).Concat(worker.Select(static call => call.Edge))
               where !reads.Contains(edge.Site) && !guarded.Contains(edge.Site) && !headless.Contains(edge.Site)
                   && (rhino.IsThreadBound(edge.Member) || IsOneOf(edge.Member, rhino.RuntimeData) || (watcher && rhino.Edits.Objects.Contains(edge.Member)))
               group DisplayName(worker.Key) by edge.Site into sources
               select Diagnostic.Create(Descriptors.BackgroundControl, sources.Key, Reachability.Source(sources.Key, token), sources.OrderBy(static name => name, StringComparer.Ordinal).First()),
            .. from call in graph.Reached(
                   commands.Select(static command => command.Method)
                       .Concat(solves.Where(static solve => solve.Threads is [ExecutionThread.Interface]).Select(static solve => solve.Process))
                       .Concat(graph.HandlersOf(taker => (taker is IEventSymbol && rhino.IsControlMember(taker)) || rhino.Dispatchers.Contains(taker))),
                   member => IsOneOf(member, grasshopper.Waits), static _ => false,
                   edge => sites[edge.Site].Any(static call => call.Thread is ExecutionThread.Worker or ExecutionThread.Unknown))
               group DisplayName(EnclosingMember(call.Root)) by call.Site into roots
               select Diagnostic.Create(Descriptors.UiThreadSolve, roots.Key, DisplayName(grasshopper.Waits[0]), roots.OrderBy(static root => root, StringComparer.Ordinal).First()),
        ];
    }
}
