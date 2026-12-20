using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino;

// --- [TYPES] ---------------------------------------------------------------------------

file enum ThreadContext {
    Interface,
    Worker,
    Unknown,
}

file enum ComponentThreading {
    Inherited,
    Worker,
    Interface,
    Unknown,
}

// --- [MODELS] --------------------------------------------------------------------------

file closed record Fact {
    internal sealed record Call(CallGraph.Edge Edge) : Fact;

    // --- [THREADS]

    internal sealed record Callback(ISymbol Body, string Source, bool IsTimer) : Fact;

    internal sealed record SynchronizedTimer : Fact;

    internal sealed record Thread(ISymbol Caller, Location Site, ThreadContext? Context, string? Source) : Fact;

    internal sealed record WatcherHandler(ISymbol Body, string Event) : Fact;

    // --- [COMPONENTS]

    internal sealed record ConstructorCall(ISymbol Constructor, IMethodSymbol Target) : Fact;

    internal sealed record ThreadingField(ISymbol Field, ComponentThreading Threading) : Fact;

    internal sealed record ThreadingWrite(ISymbol Method, ComponentThreading Threading, ISymbol? Field) : Fact;

    // --- [DOCUMENTS]

    internal sealed record DocumentArgument(ISymbol Source, ISymbol Parameter) : Fact;

    internal sealed record DocumentReceiver(Location Site, ISymbol Source) : Fact;

    internal sealed record ArgumentIdentity(Location Site, ISymbol Parameter, ImmutableArray<object> Document) : Fact;

    internal sealed record ObjectEdit(Location Site, ImmutableArray<object> Document) : Fact;

    internal sealed record UndoRecord(Location Site, ImmutableArray<object> Document) : Fact;

    // --- [SOLUTIONS]

    internal sealed record InterfaceRead(Location Site, string Member, string Kind) : Fact;

    internal sealed record ParallelCall(Location Site, Location Name, string Method) : Fact;

    internal sealed record Loop(ISymbol Body, Location Site) : Fact;

    internal sealed record TokenUse(ISymbol Source, ISymbol? Parameter, Location Site) : Fact;

    // --- [RESOLVERS]

    internal sealed record AssemblyResolver : Fact;

    internal sealed record SdkReference(ISymbol Body, ISymbol Member, Location Site) : Fact;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class CallSites {
    internal static IEnumerable<IOperation> Of(IOperation operation)
        => CallGraph.Arguments(operation).SelectMany(static IEnumerable<IOperation> (argument) => SkipConversions(argument.Value) switch {
            IArrayCreationOperation { Initializer.ElementValues: var values } => values,
            ICollectionExpressionOperation { Elements: var elements } => elements,
            var value => [value],
        }).Select(SkipConversions).Where(static value => value.Type?.TypeKind is TypeKind.Delegate).Prepend(operation);
}

// --- [SERVICES] ------------------------------------------------------------------------

file abstract class ReachabilityScope(CompilationStart host) : ScopeAnalyzer<Fact, CompilationAnalysisContext> {
    protected CompilationStart Host { get; } = host;

    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    protected abstract IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis);

    protected abstract IEnumerable<Diagnostic> Find(CallGraph graph, ImmutableArray<Fact> facts, CancellationToken token);

    protected sealed override IEnumerable<Fact> Facts(IOperation operation, OperationAnalysisContext analysis) {
        ImmutableArray<CallGraph.Edge> edges = [.. CallGraph.Edges(Host, operation, analysis)];
        return [.. edges.Select(static edge => new Fact.Call(edge)), .. Facts(operation, edges, analysis)];
    }

    protected sealed override IEnumerable<Diagnostic> Find(ImmutableArray<Fact> facts, CompilationAnalysisContext end)
        => Find(new CallGraph(Host, facts.OfType<Fact.Call>().Select(static call => call.Edge)), facts, end.CancellationToken);
}

// --- [THREADS]

file sealed class ThreadFacts(CompilationStart host, RhinoCommonSymbols sdk) {
    private readonly ImmutableArray<ISymbol> _configurations = host.Members(
        $"O:{typeof(Task).FullName}.{nameof(Task.ConfigureAwait)}", $"O:{typeof(Task<>).FullName}.{nameof(Task<>.ConfigureAwait)}",
        "O:System.Threading.Tasks.ValueTask.ConfigureAwait", "O:System.Threading.Tasks.ValueTask`1.ConfigureAwait");

    private readonly ImmutableArray<ISymbol> _capturingTypes = host.Members(
        $"T:{typeof(Task).FullName}", $"T:{typeof(Task<>).FullName}", "T:System.Threading.Tasks.ValueTask", "T:System.Threading.Tasks.ValueTask`1",
        $"T:{typeof(YieldAwaitable).FullName}");

    private readonly int _capturingOption = host.Members("F:System.Threading.Tasks.ConfigureAwaitOptions.ContinueOnCapturedContext")
        .OfType<IFieldSymbol>().Select(static option => option.ConstantValue).OfType<int>().FirstOrDefault();

    private readonly ImmutableArray<ISymbol> _schedulingMethods = host.Members(
        $"O:{typeof(TaskFactory).FullName}.{nameof(TaskFactory.StartNew)}", $"O:{typeof(TaskFactory<>).FullName}.{nameof(TaskFactory<>.StartNew)}",
        $"O:{typeof(Task).FullName}.{nameof(Task.ContinueWith)}", $"O:{typeof(Task<>).FullName}.{nameof(Task<>.ContinueWith)}");

    private readonly ImmutableArray<ISymbol> _defaultScheduler = host.Members($"P:{typeof(TaskScheduler).FullName}.{nameof(TaskScheduler.Default)}");

    private readonly INamedTypeSymbol? _scheduler = host.Type(typeof(TaskScheduler));

    private readonly ImmutableArray<ISymbol> _timerElapsed = host.Members("E:System.Timers.Timer.Elapsed");

    private readonly ImmutableArray<ISymbol> _timerSynchronization = host.Members("P:System.Timers.Timer.SynchronizingObject");

    private readonly ImmutableArray<ISymbol> _interfaceEffects = host.Members(MemberRole.UiDispatch);

    private readonly ImmutableArray<ISymbol> _effectLifts = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");

    private readonly ConditionalWeakTable<IOperation, StrongBox<bool>> _threadChanges = new();

    internal bool IsScheduled(ISymbol member) => IsOneOf(member, _schedulingMethods);

    internal IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis) {
        bool isDefaultScheduled = edges.Any(edge => edge.Taker is { } taker && IsOneOf(taker, _schedulingMethods))
            && UsesDefaultScheduler(operation, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken));
        return [
            .. operation is IPropertyReferenceOperation { Property: var property, Parent: ISimpleAssignmentOperation { Target: var target, Value: var assigned } }
                && target == operation && IsOneOf(property, _timerSynchronization) && !IsNullConstant(assigned)
                ? [new Fact.SynchronizedTimer()]
                : Array.Empty<Fact>(),
            .. from edge in edges
               where IsOneOf(edge.Consumer, _interfaceEffects) && IsOneOf(edge.Taker, _effectLifts)
               select new Fact.Thread(edge.Caller, edge.Site, ThreadContext.Interface, Source: null),
            .. edges.SelectMany(IEnumerable<Fact> (edge) => edge.Taker switch {
                { } taker when IsOneOf(taker, _schedulingMethods) && isDefaultScheduled => [
                    new Fact.Callback(CallGraph.Node(edge.Member), DisplayName(taker), IsTimer: false),
                    new Fact.Thread(edge.Caller, edge.Site, ThreadContext.Worker, Source: null),
                ],
                { } taker when !IsOneOf(taker, _schedulingMethods) && (IsOneOf(taker, _timerElapsed) || sdk.IsBackground(taker))
                    => [new Fact.Callback(CallGraph.Node(edge.Member), DisplayName(taker), IsOneOf(taker, _timerElapsed))],
                _ => [],
            }),
            .. Contexts(operation, analysis),
        ];
    }

    // --- [CALLBACKS]

    private bool UsesDefaultScheduler(IOperation operation, DataFlow flow) {
        bool IsDefault(IOperation scheduler) => flow.ReachingDefinitions(scheduler) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), _defaultScheduler));
        IOperation? Scheduler(IOperation creation) => CallGraph.Arguments(creation).FirstOrDefault(argument => IsSame(argument.Parameter?.Type, _scheduler))?.Value;
        return Scheduler(operation) is { } scheduler
            ? IsDefault(scheduler)
            : operation is IInvocationOperation { Instance: { } factory } && flow.ReachingDefinitions(factory) is { IsEmpty: false } factories
                && factories.All(origin => origin is IObjectCreationOperation && Scheduler(origin) is { } configured && IsDefault(configured));
    }

    // --- [CONTEXTS]

    private IEnumerable<Fact> Contexts(IOperation operation, OperationAnalysisContext analysis)
        => TargetSymbol(operation) is not null && !IsInside<INameOfOperation>(operation)
            && _threadChanges.GetValue(Root(operation), root => new(root.DescendantsAndSelf().Any(step => step is IAwaitOperation || TestsThread(step)))).Value
            && Context(operation, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is (var context, var source)
            ? CallSites.Of(operation).Select(site => new Fact.Thread(CallGraph.Caller(operation, analysis), site.Syntax.GetLocation(), context, source))
            : [];

    private (ThreadContext? Context, string? Source)? Context(IOperation operation, DataFlow flow) {
        (ImmutableArray<IOperation> nearest, bool fromEntry) = flow.Before(operation, step => TestsThread(step) || Resumption(step, flow) is not null);
        bool isTested = !fromEntry && !nearest.IsEmpty && nearest.All(TestsThread);
        if (isTested && IsGuarded(operation, flow, sdk.IsOnMainThread, sdk.InvokeRequired)) return (ThreadContext.Interface, null);
        if (isTested && IsGuarded(operation, flow, sdk.InvokeRequired, sdk.IsOnMainThread)) return (ThreadContext.Worker, null);

        (ImmutableArray<IOperation> resumptions, bool entered) = nearest.Any(TestsThread)
            ? flow.Before(operation, step => Resumption(step, flow) is not null)
            : (nearest, fromEntry);
        return resumptions.Select(step => Resumption(step, flow)).OrderBy(static resumption => resumption?.Context).FirstOrDefault() switch {
            (var context, var source) when !entered => (context, source),
            (_, { } source) => (null, source),
            _ => null,
        };
    }

    private static bool IsGuarded(IOperation operation, DataFlow flow, ImmutableArray<ISymbol> whenTrue, ImmutableArray<ISymbol> whenFalse)
        => ContainingBody(operation).Syntax.Span is var extent && flow.Guarded(operation, (condition, outcome)
            => extent.Contains(condition.Syntax.Span) && IsOneOf(TargetSymbol(SkipConversions(condition)), outcome ? whenTrue : whenFalse));

    private bool TestsThread(IOperation operation) => TargetSymbol(operation) is var member && (IsOneOf(member, sdk.InvokeRequired) || IsOneOf(member, sdk.IsOnMainThread));

    private (ThreadContext Context, string? Source)? Resumption(IOperation operation, DataFlow flow) {
        if (operation is not IAwaitOperation { Operation: var awaited } || BaseTypesAndSelf(awaited.Type).Any(type => IsOneOf(type, _capturingTypes))) return null;

        ImmutableArray<(string Method, bool? Captures)> configurations = [
            .. from call in flow.ReachingDefinitions(awaited).OfType<IInvocationOperation>()
               where IsOneOf(call.TargetMethod, _configurations)
               select (DisplayName(call.TargetMethod), Argument(call, 0)?.ConstantValue.Value switch {
                   bool captures => captures,
                   int options => (options & _capturingOption) is not 0,
                   _ => (bool?)null,
               }),
        ];
        return configurations.Where(static configuration => configuration.Captures is false).Select(static configuration => configuration.Method).FirstOrDefault() is { } method
            ? (ThreadContext.Worker, method)
            : configurations.All(static configuration => configuration.Captures is true) && !configurations.IsEmpty ? null : (ThreadContext.Unknown, null);
    }
}

file sealed class Threads(CallGraph graph, RhinoCommonSymbols sdk, ImmutableArray<Fact> facts) {
    private readonly ILookup<Location, Fact.Thread> _contexts = facts.OfType<Fact.Thread>().ToLookup(static thread => thread.Site);

    internal IEnumerable<(ISymbol Body, string Source)> Callbacks { get; } = [
        .. from callback in facts.OfType<Fact.Callback>()
           where !callback.IsTimer || !facts.OfType<Fact.SynchronizedTimer>().Any()
           select (callback.Body, callback.Source),
    ];

    internal bool IsDetached(CallGraph.Edge edge) => _contexts[edge.Site].Any(static thread => thread.Context is ThreadContext.Worker or ThreadContext.Unknown);

    internal IEnumerable<(Location Site, string Source)> Reached(
        IEnumerable<(ISymbol Body, string Source)> callbacks, Func<ISymbol, bool> isResumedCaller, Func<ISymbol, bool> isTarget) {
        bool IsDispatched(ISymbol member) => IsOneOf(member, sdk.Dispatchers);
        bool LeavesWorker(CallGraph.Edge edge) => _contexts[edge.Site].Any(static thread => thread.Context is ThreadContext.Interface or ThreadContext.Unknown);
        ImmutableArray<(CallGraph.Edge Edge, string Source)> resumptions = [
            .. from caller in _contexts.SelectMany(static threads => threads).Where(static thread => thread.Source is not null).Select(static thread => thread.Caller)
                   .Distinct(SymbolEqualityComparer.Default)
               where isResumedCaller(caller)
               from edge in graph.EdgesFrom(caller, IsDispatched, LeavesWorker)
               from source in _contexts[edge.Site].Select(static thread => thread.Source).OfType<string>().Take(1)
               select (edge, source),
        ];
        ILookup<ISymbol, string> roots = callbacks.Concat(from resumption in resumptions from body in resumption.Edge.Bodies select (Body: body, resumption.Source))
            .ToLookup(static root => root.Body, static root => root.Source, SymbolEqualityComparer.Default);
        return (from call in graph.Reached(roots.Select(static root => root.Key), isTarget, IsDispatched, LeavesWorker)
                from source in roots[call.Root]
                select (call.Site, source))
            .Concat(from resumption in resumptions where isTarget(resumption.Edge.Member) select (resumption.Edge.Site, resumption.Source));
    }
}

// --- [DOCUMENTS]

file sealed class HeadlessDocuments(CompilationStart host, RhinoCommonSymbols sdk, Func<ISymbol, bool> isDocumentUse) {
    internal IEnumerable<Fact> Facts(IOperation operation, OperationAnalysisContext analysis)
        => sdk.Headless.IsEmpty || TargetSymbol(operation) is not { } member ? []
            : IsInSource(member) ? CallGraph.Arguments(operation).SelectMany(argument => argument.Parameter is { } parameter && IsSame(parameter.Type, sdk.Document)
                ? Sources(argument.Value, analysis).Select(source => new Fact.DocumentArgument(source, OriginalDeclaration(parameter)))
                : [])
            : isDocumentUse(member) && CallGraph.Instance(operation) is { } receiver
                ? Sources(receiver, analysis).Select(source => new Fact.DocumentReceiver(operation.Syntax.GetLocation(), source))
            : [];

    internal ImmutableHashSet<Location> Sites(ImmutableArray<Fact> facts) {
        ILookup<ISymbol, ISymbol> parameters = facts.OfType<Fact.DocumentArgument>()
            .ToLookup(static argument => argument.Source, static argument => argument.Parameter, SymbolEqualityComparer.Default);
        ImmutableHashSet<ISymbol> documents = TraverseBreadthFirst(sdk.Headless.Select(OriginalDeclaration), source => parameters[source], SymbolEqualityComparer.Default)
            .ToImmutableHashSet(SymbolEqualityComparer.Default);
        return [
            .. from receivers in facts.OfType<Fact.DocumentReceiver>().GroupBy(static receiver => receiver.Site)
               where receivers.All(receiver => documents.Contains(receiver.Source))
               select receivers.Key,
        ];
    }

    private IEnumerable<ISymbol> Sources(IOperation value, OperationAnalysisContext analysis)
        => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value, CallGraph.Instance)
            .Select(static origin => Variable(origin) ?? TargetSymbol(origin)).OfType<ISymbol>().Select(OriginalDeclaration);
}

file sealed class UndoStateComparer : IEqualityComparer<(ISymbol Body, ImmutableArray<object> Document)> {
    public bool Equals((ISymbol Body, ImmutableArray<object> Document) x, (ISymbol Body, ImmutableArray<object> Document) y)
        => SymbolEqualityComparer.Default.Equals(x.Body, y.Body) && IsSameDocument(x.Document, y.Document);

    public int GetHashCode((ISymbol Body, ImmutableArray<object> Document) obj) => SymbolEqualityComparer.Default.GetHashCode(obj.Body);

    internal static bool IsSameDocument(ImmutableArray<object> left, ImmutableArray<object> right) => left.IsEmpty ? right.IsEmpty : DataFlow.SameIdentity(left, right);
}

// --- [COMPONENTS]

file sealed class ComponentFacts(CompilationStart host, GrasshopperSymbols sdk, IPropertySymbol threading, IFieldSymbol interfaceThread) {
    internal IEnumerable<Fact> Facts(OperationBlockAnalysisContext block) {
        ImmutableArray<IOperation> operations = block.OwningSymbol switch {
            IFieldSymbol { IsStatic: true, IsReadOnly: true } field when IsSame(field.Type, interfaceThread.ContainingType) => block.OperationBlocks,
            IMethodSymbol { MethodKind: MethodKind.Constructor } constructor when InheritsFrom(constructor.ContainingType, sdk.Component)
                => [.. block.OperationBlocks.Select(Root).Distinct().SelectMany(static root => root.DescendantsAndSelf())],
            IMethodSymbol { MethodKind: MethodKind.StaticConstructor } constructor
                when constructor.ContainingType.GetMembers().OfType<IFieldSymbol>()
                    .Any(field => field is { IsStatic: true, IsReadOnly: true } && IsSame(field.Type, interfaceThread.ContainingType))
                => [.. block.OperationBlocks.Select(Root).Distinct().SelectMany(static root => root.DescendantsAndSelf())],
            IMethodSymbol method when OverriddenMembersAndSelf(method).Any(hook => IsOneOf(hook, sdk.Hooks))
                => [.. block.OperationBlocks.Select(Root).Distinct().SelectMany(static root => root.DescendantsAndSelf())],
            _ => [],
        };
        if (operations.IsEmpty) return [];

        ImmutableArray<ISymbol> owners = block.OwningSymbol is IMethodSymbol { IsStatic: false } instanceMethod ? [OriginalDeclaration(instanceMethod)] : [];
        return [
            .. operations.SelectMany(Fields),
            .. from owner in owners
               from body in block.OperationBlocks.Select(Root).OfType<IConstructorBodyOperation>().Distinct()
               where body.Initializer is not null
               from call in body.Initializer.DescendantsAndSelf().OfType<IInvocationOperation>().Where(static call => call.TargetMethod.MethodKind is MethodKind.Constructor).Take(1)
               select new Fact.ConstructorCall(owner, call.TargetMethod),
            .. from owner in owners
               from write in operations.Where(WritesThreading).Take(1)
               from body in block.OperationBlocks.Where(body => Root(body) == Root(write)).Take(1)
               let flow = host.Flow(Root(body), block.GetControlFlowGraph(body), block.CancellationToken)
               let final = flow.Before(Root(body), WritesThreading)
               from row in final.Nearest.SelectMany(last => WrittenThreading(last, flow))
                   .Concat(final.FromEntry || final.Nearest.IsEmpty ? [(ComponentThreading.Inherited, null)] : []).Distinct()
               select new Fact.ThreadingWrite(owner, row.Threading, row.Field),
        ];
    }

    private IEnumerable<Fact> Fields(IOperation operation)
        => (operation switch {
            IFieldInitializerOperation { InitializedFields: [var initialized, ..], Value: var initial } => (Field: initialized, Value: initial),
            ISimpleAssignmentOperation { Target: IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true } assigned }, Value: var assignment } => (assigned, assignment),
            _ => default((IFieldSymbol Field, IOperation Value)?),
        }) is (var field, var value) && IsSame(field.Type, interfaceThread.ContainingType)
            ? [new Fact.ThreadingField(OriginalDeclaration(field), ConstantThreading(value))]
            : [];

    // --- [ASSIGNMENTS]

    private bool WritesThreading(IOperation operation)
        => operation switch {
            ISimpleAssignmentOperation { Target: var target } => IsThreading(target),
            IDeconstructionAssignmentOperation { Target: var target }
                => TraverseBreadthFirst([target], static part => part is ITupleOperation { Elements: var elements } ? elements : []).Any(IsThreading),
            _ => false,
        } && ContainingBody(operation) == Root(operation);

    private bool IsThreading(IOperation target)
        => target is IPropertyReferenceOperation { Property: var property, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }
        && IsSame(property, threading);

    private IOperation? AssignedValue(IOperation target, IOperation value)
        => (target, SkipConversions(value)) switch {
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, AssignedValue).OfType<IOperation>().LastOrDefault(),
            _ => IsThreading(target) ? value : null,
        };

    private IEnumerable<(ComponentThreading Threading, ISymbol? Field)> WrittenThreading(IOperation write, DataFlow flow)
        => write is IAssignmentOperation { Target: var target, Value: var assigned } && AssignedValue(target, assigned) is { } value
            ? flow.ReachingDefinitions(value)
                .Select(origin => (ConstantThreading(origin), origin is IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true } field } ? OriginalDeclaration(field) : null))
                .DefaultIfEmpty((ComponentThreading.Unknown, null))
            : [(ComponentThreading.Unknown, null)];

    private ComponentThreading ConstantThreading(IOperation value)
        => value.ConstantValue switch {
            { HasValue: false } => ComponentThreading.Unknown,
            { Value: var constant } => Equals(constant, interfaceThread.ConstantValue) ? ComponentThreading.Interface : ComponentThreading.Worker,
        };
}

file sealed class Components(CallGraph graph, GrasshopperSymbols sdk, ImmutableArray<Fact> facts) {
    private readonly ILookup<ISymbol, Fact.ThreadingWrite> _writes = facts.OfType<Fact.ThreadingWrite>().ToLookup(static write => write.Method, SymbolEqualityComparer.Default);

    private readonly ILookup<ISymbol, ComponentThreading> _fields = facts.OfType<Fact.ThreadingField>()
        .ToLookup(static field => field.Field, static field => field.Threading, SymbolEqualityComparer.Default);

    private readonly ILookup<ISymbol, IMethodSymbol> _constructorCalls = facts.OfType<Fact.ConstructorCall>()
        .ToLookup(static call => call.Constructor, static call => call.Target, SymbolEqualityComparer.Default);

    internal IEnumerable<(IMethodSymbol Process, ImmutableArray<ComponentThreading> Threading)> Solves
        => from solve in graph.Implementations(sdk.Processes)
           let hooks = from hook in sdk.Hooks
                       from method in BaseTypesAndSelf(solve.Type).SelectMany(type => type.GetMembers(hook.Name)).OfType<IMethodSymbol>()
                           .Where(method => OverriddenMembersAndSelf(method).Any(overridden => IsSame(overridden, hook))).Take(1)
                       select method
           select (solve.Method, solve.Method.Parameters.Length is 1
               ? hooks.Aggregate(
                   solve.Type.InstanceConstructors.SelectMany(constructor => ConstructedThreading(constructor, [with(SymbolEqualityComparer.Default)])).Distinct().ToImmutableArray(),
                   (current, hook) => [.. WrittenThreading(hook).SelectMany(IEnumerable<ComponentThreading> (written) => written is ComponentThreading.Inherited ? current : [written]).Distinct()])
               : [ComponentThreading.Worker]);

    private IEnumerable<ComponentThreading> WrittenThreading(IMethodSymbol method)
        => _writes[OriginalDeclaration(method)]
            .SelectMany(write => write.Field is { } field ? _fields[field].DefaultIfEmpty(ComponentThreading.Unknown) : [write.Threading])
            .DefaultIfEmpty(IsInSource(method) || InAssemblyOf(method, sdk.Component) ? ComponentThreading.Inherited : ComponentThreading.Unknown);

    private IEnumerable<ComponentThreading> ConstructedThreading(IMethodSymbol constructor, ImmutableHashSet<ISymbol> seen)
        => seen.Contains(OriginalDeclaration(constructor)) ? [] : WrittenThreading(constructor).SelectMany(written
            => written is ComponentThreading.Inherited ? BaseThreading(constructor, seen.Add(OriginalDeclaration(constructor))) : [written]);

    private IEnumerable<ComponentThreading> BaseThreading(IMethodSymbol constructor, ImmutableHashSet<ISymbol> seen)
        => (_constructorCalls[OriginalDeclaration(constructor)].FirstOrDefault()
            ?? constructor.ContainingType.BaseType?.InstanceConstructors.OrderBy(static candidate => candidate.Parameters.Length)
                .FirstOrDefault(static candidate => candidate.Parameters.All(static parameter => parameter.IsOptional || parameter.IsParams))) switch {
                    var target when IsSame(target?.ContainingType ?? constructor.ContainingType.BaseType, sdk.Component) => [ComponentThreading.Worker],
                    null => [ComponentThreading.Unknown],
                    var target => ConstructedThreading(target, seen),
                };
}

// --- [SCRIPTS]

file sealed class ScriptedCommands(CompilationStart host, RhinoCommonSymbols sdk) : ReachabilityScope(host) {
    protected override IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis) => [];

    protected override IEnumerable<Diagnostic> Find(CallGraph graph, ImmutableArray<Fact> facts, CancellationToken token)
        => (from watcher in sdk.Deletions
            from call in graph.Reached(graph.HandlersOf(raised => IsSame(raised, watcher)), sdk.IsScript, IsPosted)
            group DisplayName(watcher) by call.Site into sites
            select Diagnostic.Create(Descriptors.ScriptInEventWatcher, sites.Key, sites.OrderBy(static name => name, StringComparer.Ordinal).First()))
            .Concat(
                from command in graph.Implementations(sdk.RunCommand)
                let style = BaseTypesAndSelf(command.Type).Select(type => FindAttribute(type, sdk.CommandStyle)).FirstOrDefault(static attribute => attribute is not null)
                where style?.ConstructorArguments is not [{ Value: int flags }] || sdk.ScriptRunner?.ConstantValue is not int runner || (flags & runner) is 0
                where graph.Reached([command.Method], sdk.IsScript, member => IsPosted(member) || sdk.IsBackground(member)).Any()
                from location in command.Type.Locations.Where(static location => location.IsInSource).Take(1)
                select Diagnostic.Create(Descriptors.ScriptRunner, location, command.Type.Name));

    private bool IsPosted(ISymbol member) => IsOneOf(member, sdk.AsynchronousDispatchers);
}

// --- [EDITS]

file sealed class UnrecordedEdits(CompilationStart host, HeadlessDocuments headless, RhinoCommonSymbols sdk) : ReachabilityScope(host) {
    private readonly ImmutableArray<ISymbol> _recordEnds = host.Members("M:Rhino.RhinoDoc.EndUndoRecord(System.UInt32)");

    private readonly ImmutableArray<ISymbol> _recordConstructors = host.Members("O:Rhino.RhinoDocUndoRecord.#ctor");

    private readonly ImmutableArray<ISymbol> _recordDisposals = host.Members("M:Rhino.RhinoDocUndoRecord.Dispose", "M:System.IDisposable.Dispose");

    private readonly ImmutableArray<ISymbol> _recordingTests = host.Members("P:Rhino.RhinoDoc.UndoRecordingIsActive");

    private readonly ImmutableArray<ISymbol> _recordSerials = host.Members("P:Rhino.RhinoDoc.CurrentUndoRecordSerialNumber");

    private readonly ConditionalWeakTable<IOperation, StrongBox<ImmutableArray<IOperation>>> _undoOperations = new();

    protected override IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis) {
        bool isEdit = operation is IInvocationOperation { TargetMethod: var method } && sdk.IsObjectEdit(method);
        ImmutableArray<IArgumentOperation> documentArguments = [
            .. from argument in CallGraph.Arguments(operation)
               where argument.Parameter is { } parameter && IsSame(parameter.Type, sdk.Document) && IsInSource(parameter)
               select argument,
        ];
        ImmutableArray<IOperation> undoOperations = isEdit || edges.Any(static edge => !edge.Bodies.IsEmpty)
            ? _undoOperations.GetValue(Root(operation), root => new([
                .. from step in root.DescendantsAndSelf()
                   let member = TargetSymbol(step)
                   where IsOneOf(member, sdk.UndoRecords) || IsOneOf(member, _recordConstructors) || IsOneOf(member, _recordingTests) || IsOneOf(member, _recordSerials)
                   select step,
            ])).Value
            : [];
        return headless.Facts(operation, analysis).Concat(
            isEdit || !documentArguments.IsEmpty || !undoOperations.IsEmpty
                ? UndoFacts(operation, isEdit, documentArguments, undoOperations, Host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                : []);
    }

    protected override IEnumerable<Diagnostic> Find(CallGraph graph, ImmutableArray<Fact> facts, CancellationToken token) {
        ImmutableHashSet<Location> headlessSites = headless.Sites(facts);
        ILookup<Location, Fact.ObjectEdit> edits = facts.OfType<Fact.ObjectEdit>().ToLookup(static edit => edit.Site);
        ILookup<Location, Fact.UndoRecord> records = facts.OfType<Fact.UndoRecord>().ToLookup(static record => record.Site);
        ILookup<Location, Fact.ArgumentIdentity> arguments = facts.OfType<Fact.ArgumentIdentity>().ToLookup(static argument => argument.Site);
        ILookup<ISymbol, string> roots = graph.Implementations(sdk.Inputs).Select(static input => (Body: CallGraph.Node(input.Method), Name: DisplayName(input.Method)))
            .Concat(from raised in sdk.InputEvents from handler in graph.HandlersOf(taker => IsSame(taker, raised)) select (Body: CallGraph.Node(handler), Name: DisplayName(raised)))
            .ToLookup(static root => root.Body, static root => root.Name, SymbolEqualityComparer.Default);

        bool IsRecordedInput(ISymbol body) => OverriddenMembersAndSelf(body).Any(member => IsOneOf(member, sdk.RecordedInputs));
        ImmutableArray<(ISymbol Caller, CallGraph.Edge Edge)> calls = [
            .. from body in TraverseBreadthFirst(
                   roots.Select(static root => root.Key), body => graph.EdgesFrom(body, IsRecordedInput).SelectMany(static edge => edge.Bodies), SymbolEqualityComparer.Default)
               from edge in graph.EdgesFrom(body, IsRecordedInput)
               select (body, edge),
        ];
        ILookup<ISymbol, (ISymbol Caller, CallGraph.Edge Edge)> callers = (from call in calls from body in call.Edge.Bodies select (Body: body, Call: call))
            .ToLookup(static row => row.Body, static row => row.Call, SymbolEqualityComparer.Default);

        bool IsCovered(Location site, ImmutableArray<object> document) => records[site].Any(record => document.IsEmpty || record.Document.IsEmpty || DataFlow.SameIdentity(record.Document, document));

        ImmutableArray<object> CallerDocument(CallGraph.Edge edge, ImmutableArray<object> document)
            => document is not [IParameterSymbol parameter, ..] || !edge.Bodies.Any(body => IsSame(body, parameter.ContainingSymbol)) ? document
                : arguments[edge.Site].FirstOrDefault(argument => IsSame(argument.Parameter, parameter)) is { Document: { IsEmpty: false } source } && (source.Length is 1 || document.Length is 1)
                    ? source.AddRange(document.Skip(1))
                    : [];

        return from finding in (
                   from call in calls
                   where sdk.IsObjectEdit(call.Edge.Member) && !headlessSites.Contains(call.Edge.Site)
                   from edit in edits[call.Edge.Site]
                   where !IsCovered(edit.Site, edit.Document)
                   from state in TraverseBreadthFirst([(Body: call.Caller, edit.Document)],
                       state => from outer in callers[state.Body]
                                let document = CallerDocument(outer.Edge, state.Document)
                                where !IsCovered(outer.Edge.Site, document)
                                select (Body: outer.Caller, Document: document),
                       new UndoStateComparer())
                   from root in roots[state.Body]
                   select (edit.Site, Root: root)).Distinct()
               select Diagnostic.Create(Descriptors.UnrecordedEdit, finding.Site, finding.Site.SourceTree?.GetText(token).ToString(finding.Site.SourceSpan), finding.Root);
    }

    // --- [UNDO]

    private IEnumerable<Fact> UndoFacts(
        IOperation operation, bool isEdit, ImmutableArray<IArgumentOperation> documentArguments, ImmutableArray<IOperation> undoOperations, DataFlow flow)
        => [
            .. isEdit && operation is IInvocationOperation { Instance: var target }
                ? [new Fact.ObjectEdit(operation.Syntax.GetLocation(),
                    target is not null && flow.ReachingDefinitions(target) is [var origin]
                    && (origin is IInvocationOperation { Instance: { } objects } && flow.ReachingDefinitions(objects) is [var table] ? table : origin)
                        is IPropertyReferenceOperation { Property: var property, Instance: var owner } && IsOneOf(property, sdk.Objects)
                        ? DocumentIdentity(owner, flow)
                        : [])]
                : Array.Empty<Fact>(),
            .. from argument in documentArguments
               select new Fact.ArgumentIdentity(operation.Syntax.GetLocation(), OriginalDeclaration(argument.Parameter!), DocumentIdentity(argument.Value, flow)),
            .. from document in undoOperations.Select(undo => DocumentIdentity(RecordedDocument(undo), flow))
                   .Aggregate(ImmutableArray<ImmutableArray<object>>.Empty, static (known, document)
                       => known.Any(existing => UndoStateComparer.IsSameDocument(existing, document)) ? known : known.Add(document))
               where IsRecorded(operation, document, flow)
               from site in CallSites.Of(operation)
               select new Fact.UndoRecord(site.Syntax.GetLocation(), document),
        ];

    private static IOperation? RecordedDocument(IOperation undo)
        => undo is IObjectCreationOperation creation ? creation.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value : CallGraph.Instance(undo);

    private ImmutableArray<object> DocumentIdentity(IOperation? value, DataFlow flow)
        => value switch {
            null => [],
            _ when flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Property: var serial, Instance: { } owner }] && IsOneOf(serial, sdk.Serials) => DocumentIdentity(owner, flow),
            _ when IsSame(SkipConversions(value).Type, sdk.Document) && flow.Identity(value) is var identity && identity.All(static part => part is ISymbol) => identity,
            _ => [],
        };

    private bool IsRecorded(IOperation operation, ImmutableArray<object> document, DataFlow flow) {
        bool IsDocument(IOperation? value) => UndoStateComparer.IsSameDocument(DocumentIdentity(value, flow), document);

        bool Opens(IOperation step)
            => step switch {
                IInvocationOperation call => IsOneOf(call.TargetMethod, sdk.UndoRecords) && IsDocument(call.Instance),
                IObjectCreationOperation creation => IsOneOf(creation.Constructor, _recordConstructors) && IsInScope(creation, operation) && IsDocument(RecordedDocument(creation)),
                _ => false,
            };

        bool Closes(IOperation step)
            => step is IInvocationOperation { TargetMethod: var method, Instance: var instance } call
            && ((IsOneOf(method, _recordEnds) && IsDocument(instance) && Argument(call, 0)?.ConstantValue is not { HasValue: true, Value: 0u })
                || (IsOneOf(method, _recordDisposals) && instance is not null && flow.ReachingDefinitions(instance).Any(Opens)));

        bool IsUnopened(IOperation condition, bool outcome)
            => DataFlow.NonzeroTest(condition, outcome) is (var serial, false) && flow.ReachingDefinitions(serial) is { IsEmpty: false } origins && origins.All(Opens);

        bool IsActive(IOperation condition, bool outcome)
            => (outcome && condition is IPropertyReferenceOperation test && IsOneOf(test.Property, _recordingTests) && IsDocument(test.Instance))
            || (DataFlow.NonzeroTest(condition, outcome) is (var value, true)
                && flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Property: var serial, Instance: var owner }] && IsOneOf(serial, _recordSerials) && IsDocument(owner));

        (ImmutableArray<IOperation> nearest, bool fromEntry) = flow.Before(operation, step => Opens(step) || Closes(step));
        return (!fromEntry && !nearest.IsEmpty && nearest.All(Opens) && !flow.Guarded(operation, IsUnopened)) || (!nearest.Any(Closes) && flow.Guarded(operation, IsActive));
    }

    private static bool IsInScope(IObjectCreationOperation record, IOperation operation)
        => (FirstAncestor<IUsingOperation>(record, region => region.Resources.Syntax.Span.Contains(record.Syntax.Span)) is not { } scope
                || scope.Body.Syntax.Span.Contains(operation.Syntax.Span))
            && (FirstAncestor<IUsingDeclarationOperation>(record, static _ => true)?.Parent is not { } block || block.Syntax.Span.Contains(operation.Syntax.Span));
}

file sealed class WorkerAccess(CompilationStart host, ThreadFacts threadFacts, HeadlessDocuments headless, RhinoCommonSymbols sdk) : ReachabilityScope(host) {
    private readonly ImmutableArray<ISymbol> _watcherConstructor = host.Members("M:Rhino.EventWatcher.#ctor(System.Boolean)");

    protected override IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis)
        => [
            .. threadFacts.Facts(operation, edges, analysis),
            .. headless.Facts(operation, analysis),
            .. operation is IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised, Instance: { } watcher } } && IsOneOf(raised, sdk.Watchers)
                && Host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(watcher).Any(origin
                    => origin is IObjectCreationOperation { Constructor: { } constructor, Arguments: [{ Value.ConstantValue: { HasValue: true, Value: true } }] }
                    && IsOneOf(constructor, _watcherConstructor))
                ? edges.Select(edge => new Fact.WatcherHandler(CallGraph.Node(edge.Member), DisplayName(raised)))
                : [],
        ];

    protected override IEnumerable<Diagnostic> Find(CallGraph graph, ImmutableArray<Fact> facts, CancellationToken token) {
        Threads threads = new(graph, sdk, facts);
        ImmutableHashSet<Location> headlessSites = headless.Sites(facts);
        bool IsInterfaceAccess(ISymbol member) => sdk.IsThreadBound(member) || IsOneOf(member, sdk.RuntimeData);
        return from access in threads.Reached(threads.Callbacks, static _ => true, IsInterfaceAccess).Concat(threads.Reached(
                   facts.OfType<Fact.WatcherHandler>().Select(static handler => (handler.Body, handler.Event)), static _ => false,
                   member => IsInterfaceAccess(member) || IsOneOf(member, sdk.ObjectEdits)))
               where !headlessSites.Contains(access.Site)
               group access.Source by access.Site into sources
               select Diagnostic.Create(Descriptors.BackgroundControl, sources.Key, sources.Key.SourceTree?.GetText(token).ToString(sources.Key.SourceSpan),
                   sources.OrderBy(static source => source, StringComparer.Ordinal).First());
    }
}

// --- [SOLUTIONS]

file sealed class InterfaceReads(
    CompilationStart host, ThreadFacts threadFacts, ComponentFacts componentFacts, HeadlessDocuments headless, GrasshopperSymbols grasshopper, RhinoCommonSymbols rhino)
    : ReachabilityScope(host) {
    internal override bool ReadsBlocks => true;

    protected override IEnumerable<Fact> Facts(OperationBlockAnalysisContext block) => componentFacts.Facts(block);

    protected override IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis)
        => [
            .. threadFacts.Facts(operation, edges, analysis),
            .. headless.Facts(operation, analysis),
            .. from site in CallSites.Of(operation)
               from member in new[] { TargetSymbol(site is IDelegateCreationOperation { Target: IMethodReferenceOperation method } ? method : site) }.OfType<ISymbol>()
               from kind in new[] { InterfaceKind(member) }.OfType<string>()
               where !(ExplicitParent(site) is { } parent && TargetSymbol(parent) is { } containing && InterfaceKind(containing) is not null)
               select new Fact.InterfaceRead(site.Syntax.GetLocation(), member.Name, kind),
        ];

    protected override IEnumerable<Diagnostic> Find(CallGraph graph, ImmutableArray<Fact> facts, CancellationToken token) {
        Threads threads = new(graph, rhino, facts);
        ImmutableHashSet<Location> headlessSites = headless.Sites(facts);
        ILookup<Location, Fact.InterfaceRead> reads = facts.OfType<Fact.InterfaceRead>().ToLookup(static read => read.Site);
        ImmutableArray<(IMethodSymbol Process, ImmutableArray<ComponentThreading> Threading)> solves = [.. new Components(graph, grasshopper, facts).Solves];
        ImmutableArray<ISymbol> progress = [.. graph.HandlersOf(raised => IsOneOf(raised, grasshopper.AnimationProgress))];
        ImmutableArray<ISymbol> entries = [.. solves.Select(static solve => solve.Process).Concat(progress).Select(CallGraph.Node)];
        ImmutableHashSet<ISymbol> reachable = graph.Reached(entries, static _ => true, static _ => false)
            .SelectMany(static call => call.Bodies).Concat(entries).ToImmutableHashSet(SymbolEqualityComparer.Default);
        return from site in threads.Reached(
                   solves.Where(static solve => solve.Threading.Contains(ComponentThreading.Worker)).Select(static solve => solve.Process).Concat(progress)
                       .Select(static root => (Body: CallGraph.Node(root), Source: DisplayName(root))).Concat(threads.Callbacks.Where(callback => reachable.Contains(callback.Body))),
                   reachable.Contains,
                   member => InterfaceKind(member) is not null).Select(static access => access.Site).Distinct()
               where !headlessSites.Contains(site)
               from read in reads[site].Take(1)
               select Diagnostic.Create(Descriptors.UiThreadRead, site, read.Member, read.Kind);
    }

    private string? InterfaceKind(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction } => null,
            _ when IsOneOf(member, rhino.Dispatchers) || IsOneOf(member, rhino.Headless) => null,
            { ContainingType: var owner } when rhino.Document is { } document && InheritsFrom(owner, document) => "the Rhino document",
            _ when rhino.IsControlMember(member) => "an Eto control",
            { ContainingType: var owner } when rhino.IsInterfaceType(owner) => "a Rhino UI member",
            { ContainingType: var owner } when IsSame(owner, rhino.App) && MemberType(member) is var type
                && (rhino.IsInterfaceType(type) || (rhino.Control is { } control && InheritsFrom(type, control))) => "a `RhinoApp` UI member",
            _ => null,
        };
}

file sealed class InterfaceWaits(CompilationStart host, ThreadFacts threadFacts, ComponentFacts componentFacts, GrasshopperSymbols grasshopper, RhinoCommonSymbols rhino)
    : ReachabilityScope(host) {
    internal override bool ReadsBlocks => true;

    protected override IEnumerable<Fact> Facts(OperationBlockAnalysisContext block) => componentFacts.Facts(block);

    protected override IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis) => threadFacts.Facts(operation, edges, analysis);

    protected override IEnumerable<Diagnostic> Find(CallGraph graph, ImmutableArray<Fact> facts, CancellationToken token)
        => from call in graph.Reached(
               graph.Implementations(rhino.RunCommand).Select(static command => command.Method)
                   .Concat(new Components(graph, grasshopper, facts).Solves
                       .Where(static solve => !solve.Threading.IsEmpty && solve.Threading.All(static threading => threading is ComponentThreading.Interface)).Select(static solve => solve.Process))
                   .Concat(graph.HandlersOf(taker => (taker is IEventSymbol && rhino.IsControlMember(taker)) || IsOneOf(taker, rhino.Dispatchers))),
               member => IsOneOf(member, grasshopper.Waits),
               member => rhino.IsBackground(member) && !threadFacts.IsScheduled(member),
               new Threads(graph, rhino, facts).IsDetached)
           group DisplayName(EnclosingMember(call.Root)) by call.Site into roots
           select Diagnostic.Create(Descriptors.UiThreadSolve, roots.Key, DisplayName(grasshopper.Waits[0]), roots.OrderBy(static root => root, StringComparer.Ordinal).First());
}

file sealed class ParallelCalls(CompilationStart host, GrasshopperSymbols sdk) : ReachabilityScope(host) {
    private readonly ImmutableArray<ISymbol> _operatorTypes = host.Members($"T:{typeof(ParallelEnumerable).FullName}", $"T:{typeof(Enumerable).FullName}");

    private readonly ImmutableArray<ISymbol> _deferredTypes = host.Members(
        $"T:{typeof(ParallelQuery).FullName}", $"T:{typeof(ParallelQuery<>).FullName}", $"T:{typeof(OrderedParallelQuery<>).FullName}",
        $"T:{typeof(IEnumerable<>).FullName}", $"T:{typeof(IOrderedEnumerable<>).FullName}");

    private readonly ImmutableArray<ISymbol> _enumerators = host.Members(
        $"M:{typeof(IEnumerable).FullName}.{nameof(IEnumerable.GetEnumerator)}", $"M:{typeof(IEnumerable<>).FullName}.{nameof(IEnumerable<>.GetEnumerator)}");

    protected override IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis)
        => operation is IInvocationOperation { TargetMethod: var method } call && IsOneOf(method, sdk.Parallels)
            && (!IsOneOf(method.ContainingType, _operatorTypes) || IsExecuted(call, Host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken)))
            ? [new Fact.ParallelCall(call.Syntax.GetLocation(), NameLocation(call), DisplayName(method))]
            : [];

    protected override IEnumerable<Diagnostic> Find(CallGraph graph, ImmutableArray<Fact> facts, CancellationToken token) {
        ImmutableArray<Fact.ParallelCall> calls = [.. facts.OfType<Fact.ParallelCall>()];
        return calls.IsEmpty
            ? []
            : from site in graph.Reached(graph.Implementations(sdk.Processes).Select(static solve => solve.Method), member => IsOneOf(member, sdk.Parallels), static _ => false)
                  .Select(static call => call.Site).Distinct()
              join call in calls on site equals call.Site
              select Diagnostic.Create(Descriptors.UnbudgetedParallel, call.Name, call.Method);
    }

    private bool IsExecuted(IOperation query, DataFlow flow)
        => flow.Copies(query).Any(read => ExplicitParent(read) switch {
            IForEachLoopOperation or ISpreadOperation => true,
            IInvocationOperation { TargetMethod: var method } when OverridesOrImplements(method, member => IsOneOf(member, _enumerators)) => true,
            IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var next } call } when IsOneOf(next.ContainingType, _operatorTypes)
                => !IsOneOf(call.Type, _deferredTypes) || IsExecuted(call, flow),
            _ => false,
        });
}

file sealed class SolutionBodies(CompilationStart host, HeadlessDocuments headless, GrasshopperSymbols grasshopper, RhinoCommonSymbols rhino) : ReachabilityScope(host) {
    private readonly ImmutableArray<ISymbol> _cancellationChecks = host.Members(
        $"M:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.ThrowIfCancellationRequested)}",
        $"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.IsCancellationRequested)}",
        $"P:{typeof(CancellationTokenSource).FullName}.{nameof(CancellationTokenSource.IsCancellationRequested)}");

    private readonly ImmutableArray<ISymbol> _linkedSources = host.Members($"O:{typeof(CancellationTokenSource).FullName}.{nameof(CancellationTokenSource.CreateLinkedTokenSource)}");

    private readonly ImmutableArray<ISymbol> _sourceTokens = host.Members($"P:{typeof(CancellationTokenSource).FullName}.{nameof(CancellationTokenSource.Token)}");

    private readonly INamedTypeSymbol? _token = host.Type(typeof(CancellationToken));

    internal override ImmutableArray<OperationKind> Kinds { get; } = [.. CallGraph.s_kinds, OperationKind.Loop];

    protected override IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis)
        => headless.Facts(operation, analysis).Concat(operation switch {
            _ when grasshopper.Tokens.IsEmpty => [],
            IForEachLoopOperation { Collection: var items } when SkipConversions(items) switch {
                IArrayCreationOperation { DimensionSizes: var sizes } => sizes.All(static size => size.ConstantValue.HasValue),
                ICollectionExpressionOperation { Elements: var elements } => elements.All(static element => element is not ISpreadOperation),
                _ => false,
            } => [],
            IForLoopOperation {
                Before: [IVariableDeclarationGroupOperation { Declarations: [IVariableDeclarationOperation { Declarators: [var counter] }] }],
                Condition: IBinaryOperation {
                    OperatorMethod: null, LeftOperand: ILocalReferenceOperation left,
                    RightOperand.ConstantValue: { HasValue: true, Value: int limit },
                } test,
                AtLoopBottom: [IExpressionStatementOperation { Operation: var update }],
            } iteration when counter.Symbol.Type.SpecialType is SpecialType.System_Int32 && counter.Initializer?.Value.ConstantValue.HasValue is true
                && IsSame(left.Local, counter.Symbol)
                && !iteration.Body.DescendantsAndSelf().SelectMany(AssignedVariables).Any(variable => IsSame(variable, counter.Symbol))
                && (test.OperatorKind, Step(update, counter.Symbol)) switch {
                    (BinaryOperatorKind.LessThan, > 0 and var step) => limit - 1L + step <= int.MaxValue,
                    (BinaryOperatorKind.LessThanOrEqual, > 0 and var step) => limit + step <= int.MaxValue,
                    (BinaryOperatorKind.GreaterThan, < 0 and var step) => limit + 1L + step >= int.MinValue,
                    (BinaryOperatorKind.GreaterThanOrEqual, < 0 and var step) => limit + step >= int.MinValue,
                    _ => false,
                } => [],
            ILoopOperation loop => [new Fact.Loop(CallGraph.Caller(loop, analysis), loop.Syntax.GetLocation())],
            _ => from use in TokenUses(operation)
                 from origin in TokenOrigins(use.Value, Host.Flow(use.Value, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                 from source in new[] { Variable(origin) ?? TargetSymbol(origin) }.OfType<ISymbol>()
                 where source is IParameterSymbol || IsOneOf(source, grasshopper.Tokens)
                 select new Fact.TokenUse(OriginalDeclaration(source), use.Parameter, operation.Syntax.GetLocation()),
        });

    protected override IEnumerable<Diagnostic> Find(CallGraph graph, ImmutableArray<Fact> facts, CancellationToken token) {
        ImmutableArray<ISymbol> solves = [.. graph.Implementations(grasshopper.Processes).Select(static ISymbol (solve) => solve.Method).Distinct(SymbolEqualityComparer.Default)];
        if (solves.IsEmpty) return [];

        ImmutableHashSet<Location> headlessSites = headless.Sites(facts);
        ImmutableArray<(ISymbol Solve, ImmutableArray<ISymbol> Bodies)> solveBodies = [
            .. from solve in solves
               select (solve, graph.Reached([solve], static _ => true, static _ => false).SelectMany(static call => call.Bodies)
                   .Prepend(CallGraph.Node(solve)).Distinct(SymbolEqualityComparer.Default).ToImmutableArray()),
        ];
        ImmutableHashSet<ISymbol> reachable = [with(SymbolEqualityComparer.Default), .. solveBodies.SelectMany(static row => row.Bodies)];
        ILookup<ISymbol, Location> loops = UncancelledLoops(graph, facts, solves, reachable);
        return (from write in graph.Reached(solves, rhino.IsDocumentEdit, static _ => false)
                where !headlessSites.Contains(write.Site)
                select Diagnostic.Create(Descriptors.SolveWrite, write.Site, write.Site.SourceTree?.GetText(token).ToString(write.Site.SourceSpan), DisplayName(write.Root)))
            .Concat(
                from row in solveBodies
                where loops.Count > 0
                from body in row.Bodies
                from loop in loops[body]
                select Diagnostic.Create(Descriptors.UncancelledSolve, loop, DisplayName(row.Solve)));
    }

    // --- [TOKENS]

    private IEnumerable<(IOperation Value, ISymbol? Parameter)> TokenUses(IOperation operation)
        => operation switch {
            IInvocationOperation { Instance: { } checkedToken, TargetMethod: var method } when IsOneOf(method, _cancellationChecks) => [(checkedToken, null)],
            IPropertyReferenceOperation { Instance: { } checkedToken } check when IsOneOf(check.Property, _cancellationChecks)
                && ExplicitParent(check) is not ISimpleAssignmentOperation { Target: IDiscardOperation } => [(checkedToken, null)],
            IPropertyReferenceOperation { Property: var option, Parent: ISimpleAssignmentOperation { Target: var target, Value: var assigned } }
                when target == operation && IsSame(option.Type, _token) && !IsInSource(option) => [(assigned, null)],
            IInvocationOperation or IObjectCreationOperation when TargetSymbol(operation) is { } method && !IsSame(method.ContainingType, _token) && !IsOneOf(method, _linkedSources)
                => from argument in CallGraph.Arguments(operation)
                   where !argument.IsImplicit && IsSame(argument.Parameter?.Type, _token)
                   select (argument.Value, IsInSource(method) && argument.Parameter is { } parameter ? OriginalDeclaration(parameter) : null),
            _ => [],
        };

    private IEnumerable<IOperation> TokenOrigins(IOperation value, DataFlow flow)
        => flow.ReachingDefinitions(value, step => step is IPropertyReferenceOperation { Instance: var source } read && IsOneOf(read.Property, _sourceTokens) ? source : null)
            .SelectMany(origin => origin is IInvocationOperation link && IsOneOf(link.TargetMethod, _linkedSources)
                ? link.Arguments.SelectMany(static argument => argument.Value.DescendantsAndSelf()).SelectMany(token => flow.ReachingDefinitions(token))
                : [origin]);

    // --- [LOOPS]

    private ILookup<ISymbol, Location> UncancelledLoops(
        CallGraph graph, ImmutableArray<Fact> facts, ImmutableArray<ISymbol> solves, ImmutableHashSet<ISymbol> reachable) {
        ILookup<ISymbol, Location> candidateLoops = facts.OfType<Fact.Loop>().Where(loop => reachable.Contains(loop.Body))
            .ToLookup(static loop => loop.Body, static loop => loop.Site, SymbolEqualityComparer.Default);
        if (candidateLoops.Count is 0) return candidateLoops;

        ImmutableArray<Fact.TokenUse> uses = [.. facts.OfType<Fact.TokenUse>()];
        ILookup<ISymbol?, ISymbol> sources = uses.ToLookup(static use => use.Parameter, static use => use.Source, SymbolEqualityComparer.Default);
        ILookup<ISymbol, ISymbol?> parameters = uses.ToLookup(static use => use.Source, static use => use.Parameter, SymbolEqualityComparer.Default);
        ImmutableHashSet<ISymbol> checkedTokens = TraverseBreadthFirst(sources[null], source => sources[source], SymbolEqualityComparer.Default).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ImmutableHashSet<ISymbol> solutionTokens = TraverseBreadthFirst(
            grasshopper.Tokens.Select(OriginalDeclaration).Concat(
                solves.OfType<IMethodSymbol>().SelectMany(static solve => solve.Parameters)
                    .Where(parameter => IsSame(parameter.Type, _token)).Select(OriginalDeclaration)),
            source => parameters[source].OfType<ISymbol>(), SymbolEqualityComparer.Default).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ImmutableHashSet<Location> checks = [
            .. from use in uses
               where solutionTokens.Contains(use.Source) && (use.Parameter is null || checkedTokens.Contains(use.Parameter))
               select use.Site,
        ];
        return (from loops in candidateLoops
                let calls = graph.Reached([loops.Key], static _ => true, static _ => false).ToLookup(static call => call.Site.SourceTree)
                from loop in loops
                let inside = calls[loop.SourceTree].Where(call => loop.SourceSpan.Contains(call.Site.SourceSpan))
                where !inside.Any(call => checks.Contains(call.Site))
                    && !graph.Reached(inside.SelectMany(static call => call.Bodies), static _ => true, static _ => false).Any(call => checks.Contains(call.Site))
                select (Body: loops.Key, Loop: loop)).ToLookup(static row => row.Body, static row => row.Loop, SymbolEqualityComparer.Default);
    }

    private static long Step(IOperation update, ILocalSymbol counter)
        => update switch {
            IIncrementOrDecrementOperation { OperatorMethod: null, Kind: var kind, Target: var target } when IsSame(Variable(target), counter)
                => kind is OperationKind.Increment ? 1L : -1L,
            ICompoundAssignmentOperation { OperatorMethod: null, OperatorKind: BinaryOperatorKind.Add, Target: var target, Value.ConstantValue: { HasValue: true, Value: int step } }
                when IsSame(Variable(target), counter) => step,
            ICompoundAssignmentOperation { OperatorMethod: null, OperatorKind: BinaryOperatorKind.Subtract, Target: var target, Value.ConstantValue: { HasValue: true, Value: int step } }
                when IsSame(Variable(target), counter) => -(long)step,
            _ => 0L,
        };
}

// --- [RESOLVERS]

file sealed class ResolverOrder(CompilationStart host, RhinoCommonSymbols sdk, ImmutableArray<ISymbol> resolvers) : ReachabilityScope(host) {
    private readonly ImmutableArray<ISymbol> _resolverEvents = host.Members(
        "E:System.Runtime.Loader.AssemblyLoadContext.Resolving", $"E:{typeof(AppDomain).FullName}.{nameof(AppDomain.AssemblyResolve)}");

    internal override ImmutableArray<OperationKind> Kinds { get; } = [
        .. CallGraph.s_kinds, OperationKind.FieldReference, OperationKind.MethodReference, OperationKind.TypeOf,
        OperationKind.DefaultValue, OperationKind.IsType, OperationKind.VariableDeclarator,
    ];

    protected override IEnumerable<Fact> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, OperationAnalysisContext analysis)
        => operation switch {
            IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised } } when IsOneOf(raised, _resolverEvents) => [new Fact.AssemblyResolver()],
            _ when operation.ConstantValue.HasValue || IsInside<INameOfOperation>(operation) || IsInside<IAttributeOperation>(operation) => [],
            _ when (operation switch {
                ITypeOfOperation { TypeOperand: var type } => SdkType(type),
                IIsTypeOperation { TypeOperand: var type } => SdkType(type),
                IVariableDeclaratorOperation { Symbol.Type: var type } => SdkType(type),
                _ when TargetSymbol(operation) is { } target && InAssemblyOf(target, sdk.Document) => target,
                _ when TargetSymbol(operation) is IMethodSymbol method
                    => method.TypeArguments.Select(SdkType).FirstOrDefault(static found => found is not null) ?? SdkType(method.ContainingType) ?? SdkType(operation.Type),
                _ => SdkType(TargetSymbol(operation)?.ContainingType) ?? SdkType(operation.Type),
            }) is { } member => [new Fact.SdkReference(CallGraph.Caller(operation, analysis), member, operation.Syntax.GetLocation())],
            _ => [],
        };

    protected override IEnumerable<Diagnostic> Find(CallGraph graph, ImmutableArray<Fact> facts, CancellationToken token) {
        if (facts.OfType<Fact.AssemblyResolver>().Any()) return [];

        ConcurrentDictionary<Location, bool> unconditional = new();
        bool Initializes(ISymbol member) => IsOneOf(member, resolvers);
        bool IsUnconditional(Location site)
            => unconditional.GetOrAdd(site, location => location.SourceTree is { } tree
                && Host.Operation(tree.GetRoot(token).FindNode(location.SourceSpan, getInnermostNodeForTie: true), token) is { } operation
                && ContainingBody(operation) == Root(operation)
                && ControlFlowGraph.Create(Root(operation).Syntax, Host.Model(tree), token) is { } cfg
                && !Host.Flow(operation, cfg, token).Before(Root(operation), step => step.Syntax == operation.Syntax).FromEntry);

        return from references in facts.OfType<Fact.SdkReference>().GroupBy(static reference => reference.Body, SymbolEqualityComparer.Default)
               where graph.EdgesFrom(references.Key, static _ => false, static edge => edge.Taker is not null).Any(edge => Initializes(edge.Member)
                   || graph.Reached(edge.Bodies, Initializes, static _ => false, inner => inner.Taker is not null || !IsUnconditional(inner.Site)).Any())
               let first = references.OrderBy(static reference => reference.Site.SourceSpan.Start).First()
               let memberName = first.Member is ITypeSymbol type ? type.ToDisplayString(s_displayFormat) : DisplayName(first.Member)
               select Diagnostic.Create(Descriptors.TypeBeforeResolver, first.Site, memberName, DisplayName(resolvers[0]));
    }

    private ITypeSymbol? SdkType(ITypeSymbol? type)
        => type switch {
            null => null,
            _ when InAssemblyOf(type, sdk.Document) => type,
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
public sealed class ScriptRunnerRule() : CompilationStartAnalyzer(Descriptors.ScriptRunner, Descriptors.ScriptInEventWatcher) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new RhinoCommonSymbols(start)) is var sdk && (!sdk.Scripts.IsEmpty || !sdk.MenuScripts.IsEmpty)
            ? [new AnalyzerAction.CompilationEnd(() => new ScriptedCommands(host, sdk))]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnrecordedEditRule() : CompilationStartAnalyzer(Descriptors.UnrecordedEdit) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new RhinoCommonSymbols(start)) is { ObjectEdits.IsEmpty: false } sdk && (!sdk.Inputs.IsEmpty || !sdk.InputEvents.IsEmpty)
            ? [new AnalyzerAction.CompilationEnd(() => new UnrecordedEdits(host, new HeadlessDocuments(host, sdk, sdk.IsObjectEdit), sdk))]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BackgroundControlRule() : CompilationStartAnalyzer(Descriptors.BackgroundControl) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new RhinoCommonSymbols(start)) is var sdk
            && (sdk.Control is not null || !sdk.ThreadBound.IsEmpty || !sdk.ObjectEdits.IsEmpty || !sdk.RuntimeData.IsEmpty)
            ? [new AnalyzerAction.CompilationEnd(() => new WorkerAccess(
                host, new ThreadFacts(host, sdk), new HeadlessDocuments(host, sdk, member => IsOneOf(member, sdk.RuntimeData) || IsOneOf(member, sdk.ObjectEdits)), sdk))]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UiThreadReadRule() : CompilationStartAnalyzer(Descriptors.UiThreadRead) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new GrasshopperSymbols(start)) is {
            Processes.IsEmpty: false, Threading: [IPropertySymbol threading, ..], InterfaceThread: { } interfaceThread,
        } grasshopper && host.Table(static start => new RhinoCommonSymbols(start)) is var rhino
            ? [new AnalyzerAction.CompilationEnd(() => new InterfaceReads(
                host, new ThreadFacts(host, rhino), new ComponentFacts(host, grasshopper, threading, interfaceThread),
                new HeadlessDocuments(host, rhino, member => rhino.Document is { } document && InheritsFrom(member.ContainingType, document)), grasshopper, rhino))]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UiThreadSolveRule() : CompilationStartAnalyzer(Descriptors.UiThreadSolve) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new GrasshopperSymbols(start)) is {
            Waits.IsEmpty: false, Threading: [IPropertySymbol threading, ..], InterfaceThread: { } interfaceThread,
        } grasshopper && host.Table(static start => new RhinoCommonSymbols(start)) is var rhino
            ? [new AnalyzerAction.CompilationEnd(() => new InterfaceWaits(
                host, new ThreadFacts(host, rhino), new ComponentFacts(host, grasshopper, threading, interfaceThread), grasshopper, rhino))]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnbudgetedParallelRule() : CompilationStartAnalyzer(Descriptors.UnbudgetedParallel) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new GrasshopperSymbols(start)) is { Processes.IsEmpty: false, Parallels.IsEmpty: false } sdk
            ? [new AnalyzerAction.CompilationEnd(() => new ParallelCalls(host, sdk))]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SolveRule() : CompilationStartAnalyzer(Descriptors.SolveWrite, Descriptors.UncancelledSolve) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new GrasshopperSymbols(start)) is { Processes.IsEmpty: false } grasshopper
            && host.Table(static start => new RhinoCommonSymbols(start)) is var rhino
            ? [new AnalyzerAction.CompilationEnd(() => new SolutionBodies(host, new HeadlessDocuments(host, rhino, rhino.IsDocumentEdit), grasshopper, rhino))]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeBeforeResolverRule() : CompilationStartAnalyzer(Descriptors.TypeBeforeResolver) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Members("O:RhinoInside.Resolver.Initialize") is { IsEmpty: false } resolvers && host.Table(static start => new RhinoCommonSymbols(start)) is { Document: not null } sdk
            ? [new AnalyzerAction.CompilationEnd(() => new ResolverOrder(host, sdk, resolvers))]
            : [];
}
