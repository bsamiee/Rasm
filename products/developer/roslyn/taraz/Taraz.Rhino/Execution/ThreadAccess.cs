using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;

namespace Taraz.Rhino.Execution;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ThreadAccess(CompilationStart host, RhinoCommonSymbols rhino, GrasshopperSymbols grasshopper) {
    private sealed record Affinity(ExecutionThread Thread, ISymbol? Source = null, ISymbol? InterfaceRoot = null, bool InSolve = false, bool SingleIteration = false) {
        internal IEnumerable<Affinity> Transition(ISymbol caller, (ExecutionThread Thread, ISymbol? Worker) context)
            => context.Thread switch {
                ExecutionThread.Interface => [this with { Thread = context.Thread, Source = null, InterfaceRoot = InterfaceRoot ?? caller }],
                ExecutionThread.Worker => [this with { Thread = context.Thread, Source = context.Worker ?? Source, InterfaceRoot = null }],
                ExecutionThread.Uncaptured => [this, this with { Thread = context.Thread, Source = Source ?? context.Worker, InterfaceRoot = null }],
                ExecutionThread.Unknown => [this with { Thread = context.Thread, Source = null, InterfaceRoot = null }],
                _ => [this],
            };
    }

    private readonly ImmutableArray<ISymbol> _capturingTypes = host.Members(
        $"T:{typeof(Task).FullName}", $"T:{typeof(Task<>).FullName}", "T:System.Threading.Tasks.ValueTask", "T:System.Threading.Tasks.ValueTask`1",
        $"T:{typeof(YieldAwaitable).FullName}");

    private readonly (int Capture, int ForceYield)? _awaitOptions = host.Members(
        "F:System.Threading.Tasks.ConfigureAwaitOptions.ContinueOnCapturedContext", "F:System.Threading.Tasks.ConfigureAwaitOptions.ForceYielding")
        is [IFieldSymbol { ConstantValue: int capture }, IFieldSymbol { ConstantValue: int force }] ? (capture, force) : null;

    private readonly ImmutableArray<ISymbol> _continuations = host.Members(
        $"O:{typeof(Task).FullName}.{nameof(Task.ContinueWith)}", $"O:{typeof(Task<>).FullName}.{nameof(Task<>.ContinueWith)}");
    private readonly ImmutableArray<ISymbol> _defaultScheduler = host.Members($"P:{typeof(TaskScheduler).FullName}.{nameof(TaskScheduler.Default)}");
    private readonly ImmutableArray<ISymbol> _contextScheduler = host.Members($"M:{typeof(TaskScheduler).FullName}.{nameof(TaskScheduler.FromCurrentSynchronizationContext)}");
    private readonly INamedTypeSymbol? _scheduler = host.Type(typeof(TaskScheduler));

    private readonly ImmutableArray<ISymbol> _completed = host.Members(
        $"P:{typeof(Task).FullName}.{nameof(Task.CompletedTask)}", $"O:{typeof(Task).FullName}.{nameof(Task.FromResult)}",
        "P:System.Threading.Tasks.ValueTask.CompletedTask", "O:System.Threading.Tasks.ValueTask.FromResult");

    private readonly ImmutableArray<ISymbol> _timerElapsed = host.Members("E:System.Timers.Timer.Elapsed");
    private readonly ImmutableArray<ISymbol> _timerSynchronization = host.Members("P:System.Timers.Timer.SynchronizingObject");

    private readonly ImmutableArray<ISymbol> _watcherConstructor = host.Members("M:Rhino.EventWatcher.#ctor(System.Boolean)");

    private readonly CallbackDispatch _dispatch = new(host, rhino);

    // --- [OBSERVATIONS]

    internal IEnumerable<Observation.Call> Calls(IOperation operation, ImmutableArray<CallGraph.Edge> edges, bool changesThread, bool testsIterations, Func<DataFlow> flow, CancellationToken token) {
        (ExecutionThread Thread, ISymbol? Worker) context = changesThread ? Context(operation, flow()) : default;
        bool multiple = testsIterations && flow().Guarded(operation, (condition, outcome) => ExcludesSingleIteration(condition, outcome, flow()));
        bool onCoreThread = edges.Any(edge => IsOneOf(edge.Member, rhino.CoreThreadOperations)) && CallGraph.Instance(operation) is { } core
            && flow().ReachingDefinitions(core) is [IObjectCreationOperation creation]
            && flow().Before(operation, step => step == creation || step is IAwaitOperation) is ([var previous], false) && previous == creation;
        string? Read(CallGraph.Edge edge)
            => !grasshopper.Processes.IsEmpty && InterfaceKind(edge.Member) is { } kind
                && (edge.Taker is not null || ExplicitParent(operation) is not { } parent || TargetSymbol(parent) is not { } owner || InterfaceKind(owner) is null) ? kind : null;
        return edges.Select(edge => new Observation.Call(edge, Callback(operation, edge, flow, token) ?? context, Read(edge), multiple, onCoreThread));
    }

    internal Observation.ParameterInvocation? InvokedParameter(IOperation operation, ISymbol owner, Func<DataFlow> flow)
        => grasshopper.Compute is [IMethodSymbol compute]
            && operation is IInvocationOperation { TargetMethod: { MethodKind: MethodKind.DelegateInvoke } target, Instance: { } source }
            && IsSame(target.ReturnType, compute.ReturnType)
            && target.Parameters.Select(static parameter => parameter.Type).SequenceEqual(compute.Parameters.Select(static parameter => parameter.Type), SymbolEqualityComparer.Default)
            && CallGraph.EnclosingFunction(operation) is null
            && flow().ReachingDefinitions(source) is [IParameterReferenceOperation { Parameter: var parameter }] && IsSame(parameter.ContainingSymbol, owner)
            ? new(parameter, Context(operation, flow())) : null;

    private bool ExcludesSingleIteration(IOperation condition, bool outcome, DataFlow flow)
        => Bound(condition, ConstantNumber) is (var operand, var comparison, var limit)
            && CompareNumbers(comparison, 1, limit) is bool single && outcome != single
            && flow.ReachingDefinitions(operand) is [IPropertyReferenceOperation { Property: var property, Instance: { } receiver }]
            && IsOneOf(property, grasshopper.Iterations)
            && flow.ReachingDefinitions(receiver) is [IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol process }]
            && OverriddenMembersAndSelf(process).Any(member => IsOneOf(member, grasshopper.Processes));

    private string? InterfaceKind(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction } => null,
            _ when rhino.Dispatchers.Contains(member) || IsOneOf(member, rhino.Headless) || IsOneOf(member, rhino.Serials) => null,
            _ when InheritsFrom(member.ContainingType, rhino.Document) => "the Rhino document",
            _ when rhino.IsControlMember(member) => "an Eto control",
            _ when rhino.IsInterfaceType(member.ContainingType) => "a Rhino UI member",
            _ when IsSame(member.ContainingType, rhino.App) && MemberType(member) is var type
                && (rhino.IsInterfaceType(type) || InheritsFrom(type, rhino.Control)) => "a `RhinoApp` UI member",
            _ => null,
        };

    // --- [CALLBACKS]

    private (ExecutionThread Thread, ISymbol? Worker)? Callback(IOperation operation, CallGraph.Edge edge, Func<DataFlow> flow, CancellationToken token)
        => edge.Taker switch {
            null => null,
            _ when _dispatch.Dispatches(operation, edge, flow, token) => (ExecutionThread.Interface, null),
            var taker when (IsOneOf(taker, rhino.TaskLaunches) || IsOneOf(taker, _continuations)) && Scheduler(operation, flow()) is var thread
                => (thread, thread is ExecutionThread.Worker ? taker : null),
            var taker when rhino.Workers.Contains(taker) => (ExecutionThread.Worker, taker),
            var raised when operation is IEventAssignmentOperation { EventReference: IEventReferenceOperation { Instance: { } source } }
                && (IsOneOf(raised, _timerElapsed) ? !Synchronized(source, operation, flow()) : IsOneOf(raised, rhino.Watchers) && flow().ReachingDefinitions(source).Any(origin
                    => origin is IObjectCreationOperation { Constructor: var constructor, Arguments: [{ Value.ConstantValue.Value: true }] }
                    && IsOneOf(constructor, _watcherConstructor))) => (ExecutionThread.Worker, raised),
            _ => null,
        };

    private ExecutionThread Scheduler(IOperation operation, DataFlow flow) {
        IOperation? Selected(IOperation call) => CallGraph.Arguments(call).FirstOrDefault(argument => IsSame(argument.Parameter?.Type, _scheduler))?.Value;
        IEnumerable<IOperation?> schedulers = Selected(operation) is { } scheduler ? [scheduler]
            : operation is IInvocationOperation { Instance: { } factory, TargetMethod: var launch } && IsOneOf(launch, rhino.TaskLaunches)
                ? flow.ReachingDefinitions(factory).Select(origin => origin is IObjectCreationOperation ? Selected(origin) : null)
                : [null];
        return schedulers.SelectMany(value => value is null ? [ExecutionThread.Inherited] : flow.ReachingDefinitions(value).Select(origin => TargetSymbol(origin) switch {
            var member when IsOneOf(member, _defaultScheduler) => ExecutionThread.Worker,
            var member when IsOneOf(member, _contextScheduler) => Context(origin, flow).Thread,
            _ => ExecutionThread.Unknown,
        })).Distinct().ToImmutableArray() switch {
            [var thread] => thread,
            _ => ExecutionThread.Unknown,
        };
    }

    private bool Synchronized(IOperation timer, IOperation site, DataFlow flow) {
        ImmutableArray<object> identity = flow.Identity(timer);
        IObjectCreationOperation? created = flow.ReachingDefinitions(timer) is [IObjectCreationOperation creation] ? creation : null;
        bool Assigns(IOperation step)
            => step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Instance: { } owner, Property: var property } } assignment
            && IsOneOf(property, _timerSynchronization) && (DataFlow.SameIdentity(flow.Identity(owner), identity)
                || (created is not null && flow.Sets(assignment, created)));
        bool MayClear(IOperation write)
            => write is ISimpleAssignmentOperation set && flow.ReachingDefinitions(set.Value) is var values
            && (values.IsEmpty || values.Any(IsNullConstant));
        return flow.Before(site, Assigns) is ( { IsEmpty: false } writes, false) && !writes.Any(MayClear)
            && !ContainingBody(site).Descendants().Any(step => Assigns(step) && MayClear(step) && flow.Reaches(site, step, static _ => false));
    }

    // --- [RESUMPTION]

    private (ExecutionThread Thread, ISymbol? Worker) Context(IOperation operation, DataFlow flow) {
        (ImmutableArray<IOperation> awaits, bool entered) = flow.Before(operation, step => Resumption(step, flow) is not null);
        bool Guarded(ExecutionThread thread) => _dispatch.OnThread(operation, flow, thread, awaits);

        return Guarded(ExecutionThread.Interface) ? (ExecutionThread.Interface, null) : Guarded(ExecutionThread.Worker) ? (ExecutionThread.Worker, null)
            : awaits.IsEmpty ? default : Resumptions([.. awaits.Select(step => Resumption(step, flow)).OfType<(ExecutionThread Thread, ISymbol? Worker)>(),
                .. entered ? new[] { (ExecutionThread.Inherited, (ISymbol?)null) } : []]);
    }

    private (ExecutionThread Thread, ISymbol? Worker)? Resumption(IOperation operation, DataFlow flow)
        => operation is IAwaitOperation { Operation: var awaited, Syntax: AwaitExpressionSyntax syntax, SemanticModel: { } model }
            && !IsOneOf(model.GetAwaitExpressionInfo(syntax).GetAwaiterMethod?.ContainingType, _capturingTypes)
            && Resumptions([.. flow.ReachingDefinitions(awaited).Select(origin => Capture(origin, flow))]) is { Thread: not ExecutionThread.Inherited } state
            ? state : null;

    private static (ExecutionThread Thread, ISymbol? Worker) Resumptions(ImmutableArray<(ExecutionThread Thread, ISymbol? Worker)> paths)
        => paths switch {
            [var first, ..] when paths.All(path => path.Thread == first.Thread) => first,
            _ when paths.FirstOrDefault(static path => path.Worker is not null).Worker is { } worker => (ExecutionThread.Uncaptured, worker),
            _ => (ExecutionThread.Unknown, null),
        };

    private (ExecutionThread Thread, ISymbol? Worker) Capture(IOperation origin, DataFlow flow)
        => origin is IInvocationOperation call && IsOneOf(call.TargetMethod, rhino.AwaitConfigurations)
            ? Argument(call, 0)?.ConstantValue.Value switch {
                true => default,
                int options when _awaitOptions is (var capture, _) && (options & capture) is not 0 => default,
                int options when _awaitOptions is (_, var force) && (options & force) is not 0 => (ExecutionThread.Worker, call.TargetMethod),
                int when _awaitOptions is null => (ExecutionThread.Unknown, null),
                false or int => IsComplete(call, flow) ? default : (ExecutionThread.Uncaptured, call.TargetMethod),
                _ => (ExecutionThread.Unknown, null),
            } : (ExecutionThread.Unknown, null);

    private bool IsComplete(IInvocationOperation configuration, DataFlow flow)
        => configuration.Instance is { } task && flow.ReachingDefinitions(task) is { IsEmpty: false } sources
        && sources.All(source => IsOneOf(TargetSymbol(source), _completed)
            || (source is IDefaultValueOperation or IObjectCreationOperation { Arguments: [] }
                && IsOneOf(source.Type, _capturingTypes) && source.Type?.IsValueType is true));

    // --- [ACCESS]

    internal IEnumerable<Diagnostic> Find(
        CallGraph graph, ImmutableArray<Observation.Call> calls, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> commands,
        ImmutableArray<(IMethodSymbol Process, ImmutableArray<ExecutionThread> Threads)> solves,
        IEnumerable<Observation.ParameterInvocation> parameterInvocations, ImmutableHashSet<Location> headless, CancellationToken token) {
        ILookup<CallGraph.Edge, Observation.Call> sites = calls.ToLookup(static call => call.Edge);
        IEnumerable<Affinity> Cross(Affinity incoming, CallGraph.Edge edge)
            => from call in sites[edge]
               where !incoming.SingleIteration || !call.RequiresMultipleIterations
               from state in incoming.Transition(edge.Caller, call.Context)
               select state;

        ImmutableArray<(CallGraph.Edge Edge, Affinity State)> boundaries = [
            .. from call in calls
               where call.Context.Worker is not null || (call.Edge.Taker is not null && call.Context.Thread is ExecutionThread.Interface)
               from state in new Affinity(ExecutionThread.Unknown).Transition(call.Edge.Caller, call.Context)
               select (call.Edge, state),
        ];
        IEnumerable<ISymbol> interfaceRoots = commands.Select(static command => (ISymbol)command.Method)
            .Concat(graph.HandlersOf(taker => taker is IEventSymbol && rhino.IsControlMember(taker)));
        ImmutableArray<(CallGraph.Edge Edge, Affinity State)> execution = [
            .. boundaries,
            .. graph.Reached(
                (from solve in solves
                 from thread in solve.Threads
                 select ((ISymbol)solve.Process, new Affinity(thread is ExecutionThread.SingleIteration ? ExecutionThread.Worker : thread,
                     InterfaceRoot: thread is ExecutionThread.Interface ? solve.Process : null, InSolve: true, SingleIteration: thread is ExecutionThread.SingleIteration)))
                .Concat(SolvePhases(graph, sites, parameterInvocations))
                .Concat(graph.HandlersOf(raised => IsOneOf(raised, grasshopper.AnimationProgress)).Select(static body => (body, new Affinity(ExecutionThread.Worker, InSolve: true))))
                .Concat(interfaceRoots.Select(static body => (body, new Affinity(ExecutionThread.Interface, InterfaceRoot: body))))
                .Concat(from boundary in boundaries from body in boundary.Edge.Bodies select (body, boundary.State)),
                Cross, static _ => false),
        ];
        ILookup<Location, Observation.Call> reads = (
            from path in execution
            where path.State is { InSolve: true, Thread: ExecutionThread.Worker or ExecutionThread.Uncaptured } && !headless.Contains(path.Edge.Site)
            from call in sites[path.Edge]
            where call.Read is not null
            select call).ToLookup(static call => call.Edge.Site);
        ILookup<Location, string> guarded = calls.Where(call => call is { Context: (ExecutionThread.Worker, null), Edge.Taker: null, OnCoreThread: false }
            && !reads.Contains(call.Edge.Site) && OverriddenMembersAndSelf(call.Edge.Member).Any(rhino.ThreadBound.Contains))
            .ToLookup(static call => call.Edge.Site, static call => DisplayName(call.Edge.Member));
        return [
            .. from site in guarded
               select Diagnostic.Create(Descriptors.MainThreadDispatch, site.Key, site.OrderBy(static name => name, StringComparer.Ordinal).First()),
            .. from site in reads
               let read = site.OrderBy(static call => call.Edge.Member.Name, StringComparer.Ordinal).ThenBy(static call => call.Read, StringComparer.Ordinal).First()
               select Diagnostic.Create(Descriptors.UiThreadRead, site.Key, read.Edge.Member.Name, read.Read),
            .. from path in execution
               let edge = path.Edge
               let worker = path.State.Source
               where worker is not null && path.State.Thread is ExecutionThread.Worker or ExecutionThread.Uncaptured
               where !reads.Contains(edge.Site) && !guarded.Contains(edge.Site) && !headless.Contains(edge.Site)
                   && ((rhino.IsThreadBound(edge.Member) && !sites[edge].Any(static call => call.OnCoreThread)) || IsOneOf(edge.Member, rhino.RuntimeData)
                       || (IsOneOf(worker, rhino.Watchers) && rhino.Edits.Objects.Contains(edge.Member)))
               group DisplayName(worker) by edge.Site into sources
               select Diagnostic.Create(Descriptors.BackgroundControl, sources.Key, Reachability.Source(sources.Key, token), sources.OrderBy(static name => name, StringComparer.Ordinal).First()),
            .. from path in execution
               let root = path.State.InterfaceRoot
               where root is not null && IsOneOf(path.Edge.Member, grasshopper.Waits)
               group DisplayName(EnclosingMember(root)) by path.Edge.Site into roots
               select Diagnostic.Create(Descriptors.UiThreadSolve, roots.Key, DisplayName(grasshopper.Waits[0]), roots.OrderBy(static root => root, StringComparer.Ordinal).First()),
        ];
    }

    private IEnumerable<(ISymbol Method, Affinity State)> SolvePhases(
        CallGraph graph, ILookup<CallGraph.Edge, Observation.Call> sites, IEnumerable<Observation.ParameterInvocation> invocations) {
        ILookup<ISymbol, Observation.ParameterInvocation> parameters = invocations.ToLookup(static call => call.Parameter, DeclarationComparer.s_shared);
        Affinity worker = new(ExecutionThread.Worker, InSolve: true);

        IEnumerable<Affinity> Cross(Affinity incoming, CallGraph.Edge edge)
            => from call in sites[edge]
               from next in incoming.Transition(edge.Caller, call.Context)
               from state in edge.Taker is null || call.Context.Thread is ExecutionThread.Interface or ExecutionThread.Worker ? [next]
                   : edge.CallbackParameter is { } parameter ? parameters[parameter].SelectMany(invocation => next.Transition(edge.Caller, invocation.Context))
                   : []
               select state;

        IEnumerable<Affinity> Enter(IMethodSymbol method)
            => IsOneOf(method, grasshopper.Compute) ? [worker]
                : graph.Reached([(method, worker)], Cross, static _ => false)
                    .Where(path => path.Edge.CallsBase && IsOneOf(path.Edge.Member, grasshopper.Compute))
                    .Select(static path => path.State).Distinct();

        ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> implementations = [.. graph.Implementations(grasshopper.Compute)];
        return [
            .. implementations.Where(static entry => IsInSource(entry.Method)).Select(entry => ((ISymbol)entry.Method, worker)),
            .. from entry in implementations
               from state in Enter(entry.Method)
               from contract in grasshopper.Hooks.Concat(grasshopper.OutputHooks).OfType<IMethodSymbol>()
               let method = MemberDispatch.Implementation(entry.Type, contract)
               where method is not null && IsInSource(method)
               select ((ISymbol)method, state),
        ];
    }
}
