using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino;

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Sites {
    internal static (SyntaxTree Tree, TextSpan Span) Position(SyntaxReference site) => (site.SyntaxTree, site.Span);

    internal static (SyntaxTree Tree, TextSpan Span) Position(IOperation found) => (found.Syntax.SyntaxTree, found.Syntax.Span);

    internal static ImmutableArray<IArgumentOperation> Arguments(IOperation found)
        => found switch {
            IInvocationOperation call => call.Arguments,
            IObjectCreationOperation creation => creation.Arguments,
            _ => [],
        };

    internal static IEnumerable<IOperation> Handing(IOperation found)
        => Arguments(found).SelectMany(static argument => argument.Value.DescendantsAndSelf()).Where(static value => value.Type?.TypeKind is TypeKind.Delegate).Prepend(found);
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ThreadFacts(CompilationStart host, CallGraph graph, RhinoCommonSymbols sdk) {
    private enum Standing {
        Interface,
        Worker,
        Unknown,
    }

    private readonly ImmutableArray<ISymbol> _configured = host.Members(
        $"O:{typeof(Task).FullName}.{nameof(Task.ConfigureAwait)}", $"O:{typeof(Task<>).FullName}.{nameof(Task<>.ConfigureAwait)}",
        "O:System.Threading.Tasks.ValueTask.ConfigureAwait", "O:System.Threading.Tasks.ValueTask`1.ConfigureAwait");

    private readonly ImmutableArray<ISymbol> _captured = host.Members(
        $"T:{typeof(Task).FullName}", $"T:{typeof(Task<>).FullName}", "T:System.Threading.Tasks.ValueTask", "T:System.Threading.Tasks.ValueTask`1",
        $"T:{typeof(YieldAwaitable).FullName}");

    private readonly int _resumesCaptured = host.Members("F:System.Threading.Tasks.ConfigureAwaitOptions.ContinueOnCapturedContext")
        .OfType<IFieldSymbol>().Select(static option => option.ConstantValue).OfType<int>().FirstOrDefault();

    private readonly ImmutableArray<ISymbol> _scheduled = host.Members(
        $"O:{typeof(TaskFactory).FullName}.{nameof(TaskFactory.StartNew)}", $"O:{typeof(TaskFactory<>).FullName}.{nameof(TaskFactory<>.StartNew)}",
        $"O:{typeof(Task).FullName}.{nameof(Task.ContinueWith)}", $"O:{typeof(Task<>).FullName}.{nameof(Task<>.ContinueWith)}");

    private readonly ImmutableArray<ISymbol> _defaultScheduler = host.Members($"P:{typeof(TaskScheduler).FullName}.{nameof(TaskScheduler.Default)}");

    private readonly INamedTypeSymbol? _scheduler = host.Type(typeof(TaskScheduler));

    private readonly ImmutableArray<ISymbol> _elapsed = host.Members("E:System.Timers.Timer.Elapsed");

    private readonly ImmutableArray<ISymbol> _synchronizing = host.Members("P:System.Timers.Timer.SynchronizingObject");

    private readonly ImmutableArray<ISymbol> _uiEffects = host.Configured("taraz.ui_effects");

    private readonly ImmutableArray<ISymbol> _deferred = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");

    private readonly ConditionalWeakTable<IOperation, StrongBox<bool>> _turns = new();

    private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), Standing> _standings = new();

    private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), (ISymbol Caller, string Source)> _continued = new();

    private readonly ConcurrentDictionary<ISymbol, string> _pooled = new(SymbolEqualityComparer.Default);

    private volatile bool _synchronized;

    private CompilationStart Host { get; } = host;

    internal void See(IOperation found, OperationAnalysisContext analysis) {
        graph.See(found, analysis);
        if (Target(found) is not { } member || Inside<INameOfOperation>(found)) return;

        if (Among(member, _synchronizing)) _synchronized = true;
        bool scheduled = found is IInvocationOperation && Among(member, _scheduled);
        bool turned = _turns.GetValue(Root(found), root => new(root.DescendantsAndSelf().Any(held => held is IAwaitOperation || Probes(held)))).Value;
        if (!scheduled && !turned) return;

        DataFlow flow = Host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
        bool Pooled(IOperation scheduler)
            => flow.ReachingDefinitions(scheduler) is { IsEmpty: false } origins && origins.All(origin => Among(Target(origin), _defaultScheduler));
        IOperation? Scheduler(IOperation made) => Sites.Arguments(made).FirstOrDefault(argument => Same(argument.Parameter?.Type, _scheduler))?.Value;
        if (scheduled && found is IInvocationOperation call && (Scheduler(call) is { } stated
                ? Pooled(stated)
                : call.Instance is { } factory && flow.ReachingDefinitions(factory) is { IsEmpty: false } factories
                    && factories.All(created => created is IObjectCreationOperation && Scheduler(created) is { } inherited && Pooled(inherited))))
            foreach (IMethodSymbol body in call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)
                .SelectMany(argument => graph.Targets(argument.Value, analysis)))
                _pooled.TryAdd(CallGraph.Node(body), Label(member));
        if (!turned) return;

        IOperation extent = Extent(found);
        bool Proves(ImmutableArray<ISymbol> passing, ImmutableArray<ISymbol> failing)
            => flow.Guarded(found, (condition, outcome) => extent.Syntax.Span.Contains(condition.Syntax.Span) && Among(Target(Stripped(condition)), outcome ? passing : failing));
        (Standing Held, string? Source)? Resumed(IOperation held) {
            if (held is not IAwaitOperation { Operation: var awaited } || Bases(awaited.Type).Any(type => Among(type, _captured))) return null;

            ImmutableArray<IInvocationOperation> configured = [
                .. flow.ReachingDefinitions(awaited).OfType<IInvocationOperation>().Where(origin => Among(origin.TargetMethod, _configured)),
            ];
            ImmutableArray<bool?> captures = [
                .. configured.Select(origin => Argument(origin, 0)?.ConstantValue.Value switch {
                    bool kept => kept,
                    int options => (options & _resumesCaptured) is not 0,
                    _ => (bool?)null,
                }),
            ];
            return captures.Contains(false) ? (Standing.Worker, Label(configured[0].TargetMethod))
                : captures.IsEmpty || captures.Contains(null) ? (Standing.Unknown, null)
                : null;
        }

        (ImmutableArray<IOperation> nearest, bool entered) = flow.Before(found, held => Probes(held) || Resumed(held) is not null);
        bool probed = !entered && !nearest.IsEmpty && nearest.All(Probes);
        (Standing Held, string? Source)? standing = probed && Proves(sdk.IsOnMainThread, sdk.InvokeRequired) ? (Standing.Interface, null)
            : probed && Proves(sdk.InvokeRequired, sdk.IsOnMainThread) ? (Standing.Worker, null)
            : flow.Before(found, held => Resumed(held) is not null).Nearest.Select(Resumed).OrderBy(static resumed => resumed?.Held).FirstOrDefault();
        if (standing is not (var settled, var source)) return;

        foreach ((SyntaxTree Tree, TextSpan Span) position in Sites.Handing(found).Select(Sites.Position)) {
            _standings.TryAdd(position, settled);
            if (source is not null) _continued.TryAdd(position, (CallGraph.Caller(found, analysis), source));
        }
    }

    private bool Probes(IOperation held) => Among(Target(held), sdk.InvokeRequired) || Among(Target(held), sdk.IsOnMainThread);

    // --- [QUERIES]

    internal IEnumerable<(ISymbol Body, string Source)> Callbacks
        => (from overloads in sdk.Backgrounds.Concat(sdk.Concurrency).Concat(_synchronized ? [] : _elapsed)
                .Where(member => !Among(member, _scheduled)).GroupBy(Label, StringComparer.Ordinal)
            let members = overloads.ToImmutableArray()
            from body in graph.Given(taker => Among(taker, members))
            select (Body: CallGraph.Node(body), Source: overloads.Key))
            .Concat(_pooled.Select(static row => (Body: row.Key, Source: row.Value)));

    internal IEnumerable<(CallGraph.Edge Edge, string Source)> Continued(Func<ISymbol, bool> within)
        => from caller in _continued.Values.Select(static row => row.Caller).Distinct(SymbolEqualityComparer.Default)
           where within(caller)
           from edge in graph.Leaving(caller, Dispatched, Departs)
           where _continued.ContainsKey(Sites.Position(edge.Site))
           select (edge, _continued[Sites.Position(edge.Site)].Source);

    internal IEnumerable<(SyntaxReference Site, string Source)> Reached(
        IEnumerable<(ISymbol Body, string Source)> started, IEnumerable<(CallGraph.Edge Edge, string Source)> continued, Func<ISymbol, bool> target) {
        ImmutableArray<(CallGraph.Edge Edge, string Source)> resumed = [.. continued];
        ILookup<ISymbol, string> roots = started.Concat(from row in resumed from body in row.Edge.Bodies select (Body: body, row.Source))
            .ToLookup(static row => row.Body, static row => row.Source, SymbolEqualityComparer.Default);
        return (from row in graph.Reached(roots.Select(static root => root.Key), target, Dispatched, Departs)
                from source in roots[row.Root]
                select (row.Site, source))
            .Concat(from row in resumed where target(row.Edge.Member) select (row.Edge.Site, row.Source));
    }

    internal bool Dispatched(ISymbol member) => Among(member, sdk.Dispatchers);

    internal bool Background(ISymbol member) => Among(member, sdk.Backgrounds) || Among(member, sdk.Concurrency);

    internal bool Detached(CallGraph.Edge edge) => _standings.TryGetValue(Sites.Position(edge.Site), out Standing held) && held is not Standing.Interface;

    private bool Departs(CallGraph.Edge edge)
        => (Among(edge.Consumer, _uiEffects) && Among(edge.Taker, _deferred))
        || (_standings.TryGetValue(Sites.Position(edge.Site), out Standing held) && held is not Standing.Worker);
}

file sealed class HeadlessDocuments(CompilationStart host, RhinoCommonSymbols sdk, Func<ISymbol, bool> uses) {
    private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), ImmutableArray<ISymbol>> _owners = new();

    private readonly ConcurrentQueue<(ISymbol From, ISymbol Into)> _passed = new();

    private ILookup<ISymbol, ISymbol> Passed => field ??= _passed.ToLookup(static row => row.From, static row => row.Into, SymbolEqualityComparer.Default);

    private ImmutableHashSet<ISymbol> Opened
        => field ??= Reached(sdk.Headless.Select(Declaration), source => Passed[source], SymbolEqualityComparer.Default).ToImmutableHashSet(SymbolEqualityComparer.Default);

    internal void See(IOperation found, OperationAnalysisContext analysis) {
        if (sdk.Headless.IsEmpty || Target(found) is not { } member) return;

        IEnumerable<ISymbol> Sources(IOperation value)
            => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value, static held => held switch {
                IMemberReferenceOperation { Instance: var owner } => owner,
                IInvocationOperation { Instance: var owner } => owner,
                _ => null,
            }).Select(static origin => Variable(origin) ?? Target(origin)).OfType<ISymbol>().Select(Declaration);

        if (IsInSource(member))
            foreach (IArgumentOperation argument in Sites.Arguments(found).Where(argument => Same(argument.Parameter?.Type, sdk.Document)))
                foreach (ISymbol source in Sources(argument.Value)) _passed.Enqueue((source, Declaration(argument.Parameter!)));

        if (uses(member) && found switch {
            IInvocationOperation { Instance: var owner } => owner,
            IMemberReferenceOperation { Instance: var owner } => owner,
            _ => null,
        } is { } receiver)
            _owners.TryAdd(Sites.Position(found), [.. Sources(receiver)]);
    }

    internal bool Owns((SyntaxTree Tree, TextSpan Span) position) => _owners.TryGetValue(position, out ImmutableArray<ISymbol> sources) && sources.Any(Opened.Contains);
}

file sealed class ComponentThreads(CompilationStart host, CallGraph graph, GrasshopperSymbols sdk, IPropertySymbol threading, IFieldSymbol interfaceThread) {
    internal enum Mode {
        Inherited,
        Worker,
        Ui,
        Unknown,
    }

    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<(Mode Mode, ISymbol? Field)>> _written = new(SymbolEqualityComparer.Default);

    private readonly ConcurrentDictionary<ISymbol, IMethodSymbol> _chained = new(SymbolEqualityComparer.Default);

    private readonly ConcurrentQueue<(ISymbol Field, Mode Mode)> _fields = new();

    private ILookup<ISymbol, Mode> Fields => field ??= _fields.ToLookup(static row => row.Field, static row => row.Mode, SymbolEqualityComparer.Default);

    internal void Collect(OperationBlockAnalysisContext analysis) {
        ImmutableArray<IOperation> held = analysis.OwningSymbol switch {
            IFieldSymbol { IsStatic: true, IsReadOnly: true } state when Same(state.Type, interfaceThread.ContainingType) => [.. analysis.OperationBlocks],
            IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor } => Executed(analysis.OperationBlocks),
            IMethodSymbol method when Overridden(method).Any(hook => Among(hook, sdk.Hooks)) => Executed(analysis.OperationBlocks),
            _ => [],
        };
        foreach (IOperation operation in held) {
            (IFieldSymbol? Field, IOperation? Value) settled = operation switch {
                IFieldInitializerOperation { InitializedFields: [var initialized, ..], Value: var given } => (initialized, given),
                ISimpleAssignmentOperation { Target: IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true } assigned }, Value: var given } => (assigned, given),
                _ => default,
            };
            if (settled is ( { } state, { } value) && Same(state.Type, interfaceThread.ContainingType)) _fields.Enqueue((Declaration(state), Constant(value)));
        }

        if (analysis.OwningSymbol is not IMethodSymbol { IsStatic: false } owner) return;

        if (held.OfType<IInvocationOperation>().FirstOrDefault(static call => call.TargetMethod.MethodKind is MethodKind.Constructor) is { TargetMethod: var chained })
            _chained.TryAdd(Declaration(owner), chained);
        if (held.FirstOrDefault(Sets) is not { } written) return;

        IOperation body = analysis.OperationBlocks.First(block => Root(block) == Root(written));
        DataFlow flow = host.Flow(Root(body), analysis.GetControlFlowGraph(body), analysis.CancellationToken);
        (ImmutableArray<IOperation> writes, bool inherited) = flow.Before(Root(body), Sets);
        _written.TryAdd(Declaration(owner), [.. writes.SelectMany(write => Chosen(flow, write)).Concat(inherited || writes.IsEmpty ? [(Mode.Inherited, null)] : []).Distinct()]);
    }

    private static ImmutableArray<IOperation> Executed(ImmutableArray<IOperation> blocks)
        => [.. blocks.Select(Root).Distinct().SelectMany(static root => root.DescendantsAndSelf())];

    internal IEnumerable<(IMethodSymbol Process, ImmutableArray<Mode> Modes)> Solves
        => graph.Implementations(sdk.Processes).Select(row => (row.Method, sdk.Hooks
            .Select(hook => Bases(row.Type).SelectMany(owner
                => owner.GetMembers(hook.Name)).OfType<IMethodSymbol>().FirstOrDefault(method => Overridden(method).Any(held => Same(held, hook))))
            .OfType<IMethodSymbol>()
            .Aggregate(
                row.Type.InstanceConstructors.SelectMany(made => Made(made, [with(SymbolEqualityComparer.Default)])).Distinct().ToImmutableArray(),
                (modes, hook) => [.. Modes(hook).SelectMany(IEnumerable<Mode> (written) => written is Mode.Inherited ? modes : [written]).Distinct()])));

    // --- [ASSIGNMENTS]

    private bool Sets(IOperation held)
        => held switch {
            ISimpleAssignmentOperation { Target: var target } => Threaded(target),
            IDeconstructionAssignmentOperation { Target: var target } => Writes(target),
            _ => false,
        } && Ancestor<IOperation>(held, static outer => outer is IAnonymousFunctionOperation or ILocalFunctionOperation) is null;

    private bool Threaded(IOperation target)
        => target is IPropertyReferenceOperation { Property: var property, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }
        && Same(property, threading);

    private bool Writes(IOperation target)
        => target is ITupleOperation { Elements: var elements } ? elements.Any(Writes) : Threaded(target);

    private IOperation? Assigned(IOperation target, IOperation value)
        => (target, Stripped(value)) switch {
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, Assigned).OfType<IOperation>().LastOrDefault(),
            _ => Threaded(target) ? value : null,
        };

    private IEnumerable<(Mode Mode, ISymbol? Field)> Chosen(DataFlow flow, IOperation write)
        => write is IAssignmentOperation { Target: var target, Value: var given } && Assigned(target, given) is { } value
            ? flow.ReachingDefinitions(value).Select(origin => (
                Mode: Constant(origin),
                Field: origin is IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true } state } ? Declaration(state) : null)).DefaultIfEmpty((Mode.Unknown, null))
            : [(Mode.Unknown, null)];

    private Mode Constant(IOperation value)
        => value.ConstantValue switch {
            { HasValue: false } => Mode.Unknown,
            { Value: var state } => Equals(state, interfaceThread.ConstantValue) ? Mode.Ui : Mode.Worker,
        };

    // --- [MODES]

    private IEnumerable<Mode> Modes(IMethodSymbol method)
        => _written.TryGetValue(Declaration(method), out ImmutableArray<(Mode Mode, ISymbol? Field)> rows)
            ? rows.SelectMany(IEnumerable<Mode> (row) => row.Field is { } state ? Fields[state].DefaultIfEmpty(Mode.Unknown) : [row.Mode])
            : [IsInSource(method) || InAssemblyOf(method, sdk.Component) ? Mode.Inherited : Mode.Unknown];

    private IEnumerable<Mode> Made(IMethodSymbol made, ImmutableHashSet<ISymbol> seen)
        => seen.Contains(Declaration(made)) ? [] : Modes(made).SelectMany(IEnumerable<Mode> (mode) => mode is not Mode.Inherited ? [mode]
            : (_chained.TryGetValue(Declaration(made), out IMethodSymbol? stated) ? stated
                : made.ContainingType.BaseType?.InstanceConstructors.OrderBy(static held => held.Parameters.Length)
                    .FirstOrDefault(static held => held.Parameters.All(static parameter => parameter.IsOptional || parameter.IsParams))) switch {
                        null => [Same(made.ContainingType.BaseType, sdk.Component) ? Mode.Worker : Mode.Unknown],
                { ContainingType: var owner } when Same(owner, sdk.Component) => [Mode.Worker],
                        var next => Made(next, seen.Add(Declaration(made))),
                    });
}

file sealed class SolverReads(
    CallGraph graph, ThreadFacts threads, ComponentThreads components, HeadlessDocuments headless, GrasshopperSymbols grasshopper, RhinoCommonSymbols rhino) : CompilationAnalyzer {
    private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), (string Member, string What)> _reads = new();

    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
        threads.See(found, analysis);
        headless.See(found, analysis);
        foreach (IOperation site in Sites.Handing(found))
            if (Target(site is IDelegateCreationOperation { Target: IMethodReferenceOperation handed } ? handed : site) is { } member && Reading(member) is { } what
                && !(Consumer(site) is { } outer && Target(outer) is { } wider && Reading(wider) is not null))
                _reads.TryAdd(Sites.Position(site), (member.Name, what));
    }

    internal override void End(CompilationAnalysisContext end) {
        ImmutableArray<(IMethodSymbol Process, ImmutableArray<ComponentThreads.Mode> Modes)> solves = [.. components.Solves];
        ImmutableArray<ISymbol> progress = [.. graph.Given(taker => Among(taker, grasshopper.AnimationProgress))];
        ImmutableArray<ISymbol> entries = [.. solves.Select(static row => row.Process).Concat(progress).Select(CallGraph.Node)];
        ImmutableHashSet<ISymbol> reachable = graph.Reached(entries, static _ => true, static _ => false)
            .SelectMany(static row => row.Bodies).Concat(entries).ToImmutableHashSet(SymbolEqualityComparer.Default);
        IEnumerable<ISymbol> roots = solves.Where(static row => row.Modes.Contains(ComponentThreads.Mode.Worker)).Select(static row => row.Process).Concat(progress);
        foreach ((SyntaxTree Tree, TextSpan Span) position in threads.Reached(
                roots.Select(static root => (Body: CallGraph.Node(root), Source: Label(root))).Concat(threads.Callbacks.Where(row => reachable.Contains(row.Body))),
                threads.Continued(reachable.Contains),
                member => Reading(member) is not null)
            .Select(static row => Sites.Position(row.Site)).Distinct())
            if (_reads.TryGetValue(position, out (string Member, string What) read) && !headless.Owns(position))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.UiThreadRead, Location.Create(position.Tree, position.Span), read.Member, read.What));
    }

    private string? Reading(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction } => null,
            _ when threads.Dispatched(member) || Among(member, rhino.Headless) => null,
            { ContainingType: var owner } when rhino.Document is { } document && Derives(owner, document) => "the Rhino document",
            _ when rhino.EtoMember(member) => "an Eto control",
            { ContainingType: var owner } when rhino.InterfaceType(owner) => "a Rhino UI member",
            { ContainingType: var owner } when Same(owner, rhino.App) && Typed(member) is var shown
                && (rhino.InterfaceType(shown) || (rhino.Control is { } control && Derives(shown, control))) => "a `RhinoApp` UI member",
            _ => null,
        };
}

file sealed class CallsIn(
    CallGraph graph,
    Action<IOperation, OperationAnalysisContext> see,
    Func<IEnumerable<ISymbol>> roots,
    Func<ISymbol, bool> targets,
    Func<ISymbol, bool> stops,
    Func<CallGraph.Edge, bool>? skip,
    Func<SyntaxReference, ISymbol, Diagnostic?> find) : CompilationAnalyzer {
    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) => see(found, analysis);

    internal override void End(CompilationAnalysisContext end) {
        foreach (Diagnostic diagnostic in (
            from reached in graph.Reached(roots(), targets, stops, skip)
            group reached by Sites.Position(reached.Site) into site
            let evidence = site.OrderBy(static row => Label(Enclosing(row.Root)), StringComparer.Ordinal).First()
            select find(evidence.Site, evidence.Root)).OfType<Diagnostic>())
            end.ReportDiagnostic(diagnostic);
    }
}

file sealed class ScriptedCommands(CallGraph graph, ThreadFacts threads, RhinoCommonSymbols sdk) : CompilationAnalyzer {
    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) => graph.See(found, analysis);

    internal override void End(CompilationAnalysisContext end) {
        bool Scripts(ISymbol member) => Among(member, sdk.Scripts) || Among(member, sdk.MenuScripts);
        bool Posted(ISymbol member) => Among(member, sdk.Posts);
        IEnumerable<Diagnostic> watchers
            = from position in graph.Reached(graph.Given(taker => Among(taker, sdk.Deletions)), Scripts, Posted).Select(static row => Sites.Position(row.Site)).Distinct()
              from watcher in sdk.Deletions
              select Diagnostic.Create(Descriptors.ScriptInEventWatcher, Location.Create(position.Tree, position.Span), Label(watcher));
        ILookup<ISymbol, INamedTypeSymbol> commands = (
            from command in graph.Implementations(sdk.RunCommand)
            let style = Bases(command.Type).Select(held => Marked(held, sdk.CommandStyle)).FirstOrDefault(static held => held is not null)
            where style?.ConstructorArguments is not [{ Value: int flags }] || sdk.ScriptRunner?.ConstantValue is not int runner || (flags & runner) is 0
            select command).ToLookup(static ISymbol (command) => command.Method, static command => command.Type, SymbolEqualityComparer.Default);
        IEnumerable<Diagnostic> unstyled
            = from body in graph.Reached(commands.Select(static command => command.Key), Scripts, member => Posted(member) || threads.Background(member))
                  .Select(static row => row.Root).Distinct(SymbolEqualityComparer.Default)
              from command in commands[body]
              from location in command.Locations.Where(static site => site.IsInSource).Take(1)
              select Diagnostic.Create(Descriptors.ScriptRunner, location, command.Name);

        foreach (Diagnostic finding in watchers.Concat(unstyled)) end.ReportDiagnostic(finding);
    }
}

file sealed class DocumentStateComparer : IEqualityComparer<(ISymbol Body, ImmutableArray<object> Document)> {
    public bool Equals((ISymbol Body, ImmutableArray<object> Document) x, (ISymbol Body, ImmutableArray<object> Document) y)
        => SymbolEqualityComparer.Default.Equals(x.Body, y.Body)
        && ((x.Document.IsEmpty && y.Document.IsEmpty) || DataFlow.SameIdentity(x.Document, y.Document));

    public int GetHashCode((ISymbol Body, ImmutableArray<object> Document) obj) => SymbolEqualityComparer.Default.GetHashCode(obj.Body);
}

file sealed class UnrecordedEdits(CompilationStart host, CallGraph graph, HeadlessDocuments headless, RhinoCommonSymbols sdk) : CompilationAnalyzer {
    private readonly ImmutableArray<ISymbol> _ends = host.Members("M:Rhino.RhinoDoc.EndUndoRecord(System.UInt32)");
    private readonly ImmutableArray<ISymbol> _records = host.Members("O:Rhino.RhinoDocUndoRecord.#ctor");
    private readonly ImmutableArray<ISymbol> _active = host.Members("P:Rhino.RhinoDoc.UndoRecordingIsActive");
    private readonly ImmutableArray<ISymbol> _serials = host.Members("P:Rhino.RhinoDoc.CurrentUndoRecordSerialNumber");
    private readonly ImmutableArray<ISymbol> _dispose = host.Members("M:Rhino.RhinoDocUndoRecord.Dispose", "M:System.IDisposable.Dispose");
    private readonly ConditionalWeakTable<IOperation, StrongBox<ImmutableArray<IOperation>>> _boundaries = new();
    private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), ImmutableArray<object>> _writes = new();
    private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), ImmutableArray<ImmutableArray<object>>> _recorded = new();
    private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), ImmutableArray<(ISymbol Into, ImmutableArray<object> From)>> _passed = new();

    private CompilationStart Host { get; } = host;

    internal static bool Changes(ISymbol member, RhinoCommonSymbols sdk) => Among(member, sdk.ObjectEdits) || Among(member, sdk.Commits);

    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
        graph.See(found, analysis);
        headless.See(found, analysis);
        if (Target(found) is not { } member || Inside<INameOfOperation>(found)) return;

        bool writes = found is IInvocationOperation && Changes(member, sdk);
        ImmutableArray<IOperation> sites = [.. Sites.Handing(found)];
        if (!writes && sites.Length is 1 && !IsInSource(member) && member is not IMethodSymbol { MethodKind: MethodKind.DelegateInvoke }) return;

        DataFlow flow = Host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
        ImmutableArray<object> Document(IOperation? value)
            => value is null ? []
                : flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Property: var serial, Instance: { } owner }] && Among(serial, sdk.Serials) ? Document(owner)
                : Same(Stripped(value).Type, sdk.Document) && flow.Identity(value) is var identity && identity.All(static part => part is ISymbol) ? identity
                : [];

        if (writes)
            _writes.TryAdd(Sites.Position(found), found is IInvocationOperation { Instance: { } table }
                && flow.ReachingDefinitions(table) is [IPropertyReferenceOperation { Property: var property, Instance: { } receiver }] && Among(property, sdk.Objects)
                ? Document(receiver) : []);
        if (IsInSource(member))
            _passed.TryAdd(Sites.Position(found), [
                .. Sites.Arguments(found).Where(argument => Same(argument.Parameter?.Type, sdk.Document))
                    .Select(argument => (Declaration(argument.Parameter!), Document(argument.Value))),
            ]);

        ImmutableArray<IOperation> boundaries = _boundaries.GetValue(Root(found), root => new([
            .. root.DescendantsAndSelf().Where(held => Target(held) is { } boundary
                && (Among(boundary, sdk.UndoRecords) || Among(boundary, _records) || Among(boundary, _active) || Among(boundary, _serials))),
        ])).Value;
        IOperation? Recorder(IOperation boundary)
            => boundary switch {
                IInvocationOperation call => call.Instance,
                IObjectCreationOperation creation => creation.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value,
                IPropertyReferenceOperation read => read.Instance,
                _ => null,
            };

        bool Recorded(ImmutableArray<object> document) {
            bool Matches(IOperation? value) => Document(value) is var held && (document.IsEmpty ? held.IsEmpty : DataFlow.SameIdentity(held, document));

            bool Opens(IOperation held)
                => (held switch {
                    IInvocationOperation call => Among(call.TargetMethod, sdk.UndoRecords),
                    IObjectCreationOperation creation => Among(creation.Constructor, _records)
                        && (Ancestor<IUsingOperation>(creation, region => region.Resources.Syntax.Span.Contains(creation.Syntax.Span)) is not { } scope
                            || scope.Body.Syntax.Span.Contains(found.Syntax.Span))
                        && (Ancestor<IUsingDeclarationOperation>(creation, static _ => true)?.Parent is not { } block || block.Syntax.Span.Contains(found.Syntax.Span)),
                    _ => false,
                }) && Matches(Recorder(held));

            bool Closes(IOperation held)
                => held is IInvocationOperation call && ((Among(call.TargetMethod, _ends) && Matches(call.Instance)
                        && Argument(call, 0)?.ConstantValue is not { HasValue: true, Value: 0u })
                    || (Among(call.TargetMethod, _dispose) && call.Instance is { } record && flow.ReachingDefinitions(record).Any(Opens)));

            (ImmutableArray<IOperation> prior, bool entered) = flow.Before(found, held => Opens(held) || Closes(held));
            return (!entered && !prior.IsEmpty && prior.All(Opens) && !flow.Guarded(found, (condition, outcome) => DataFlow.UndoState(condition, outcome) is (var value, false)
                    && flow.ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(Opens)))
                || (!prior.Any(Closes) && flow.Guarded(found, (condition, outcome) =>
                    (outcome && condition is IPropertyReferenceOperation active && Among(active.Property, _active) && Matches(active.Instance))
                    || (DataFlow.UndoState(condition, outcome) is (var value, true)
                        && flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Property: var serial, Instance: var owner }] && Among(serial, _serials) && Matches(owner))));
        }

        ImmutableArray<ImmutableArray<object>> recorded = [
            .. boundaries.Select(boundary => Document(Recorder(boundary)))
                .Aggregate(ImmutableArray<ImmutableArray<object>>.Empty, static (known, document)
                    => known.Any(held => (held.IsEmpty && document.IsEmpty) || DataFlow.SameIdentity(held, document)) ? known : known.Add(document))
                .Where(Recorded),
        ];
        if (!recorded.IsEmpty)
            foreach (IOperation site in sites) _recorded.TryAdd(Sites.Position(site), recorded);
    }

    internal override void End(CompilationAnalysisContext end) {
        ILookup<ISymbol, string> roots = graph.Implementations(sdk.Inputs).Select(static input => (Body: CallGraph.Node(input.Method), Shown: Label(input.Method)))
            .Concat(from raised in sdk.InputEvents from body in graph.Given(taker => Same(taker, raised)) select (Body: CallGraph.Node(body), Shown: Label(raised)))
            .ToLookup(static root => root.Body, static root => root.Shown, SymbolEqualityComparer.Default);

        bool Records(ISymbol body) => Overridden(body).Any(held => Among(held, sdk.RecordedInputs));
        ImmutableArray<(ISymbol Caller, CallGraph.Edge Edge)> edges = [
            .. from body in Reached(roots.Select(static root => root.Key), body => graph.Leaving(body, Records, skip: null).SelectMany(static edge => edge.Bodies),
                   SymbolEqualityComparer.Default)
               from edge in graph.Leaving(body, Records, skip: null)
               select (body, edge),
        ];
        ILookup<ISymbol, (ISymbol Caller, CallGraph.Edge Edge)> callers = (from row in edges from body in row.Edge.Bodies select (Body: body, Row: row))
            .ToLookup(static row => row.Body, static row => row.Row, SymbolEqualityComparer.Default);

        bool Covered(CallGraph.Edge edge, ImmutableArray<object> document)
            => _recorded.TryGetValue(Sites.Position(edge.Site), out ImmutableArray<ImmutableArray<object>> recorded)
            && (document.IsEmpty || recorded.Any(held => held.IsEmpty || DataFlow.SameIdentity(held, document)));

        ImmutableArray<object> Passed(CallGraph.Edge edge, ImmutableArray<object> document)
            => document is not [IParameterSymbol parameter, ..] || !edge.Bodies.Any(body => Same(body, parameter.ContainingSymbol)) ? document
                : _passed.TryGetValue(Sites.Position(edge.Site), out ImmutableArray<(ISymbol Into, ImmutableArray<object> From)> given)
                    && given.FirstOrDefault(row => Same(row.Into, parameter)).From is { IsDefaultOrEmpty: false } source && (source.Length is 1 || document.Length is 1)
                    ? source.AddRange(document.Skip(1))
                : [];

        foreach (((SyntaxTree Tree, TextSpan Span) Position, string Root) finding in (
            from row in edges
            let position = Sites.Position(row.Edge.Site)
            where Changes(row.Edge.Member, sdk) && _writes.ContainsKey(position) && !headless.Owns(position) && !Covered(row.Edge, _writes[position])
            from held in Reached([(Body: row.Caller, Document: _writes[position])],
                held => from call in callers[held.Body]
                        let document = Passed(call.Edge, held.Document)
                        where !Covered(call.Edge, document)
                        select (Body: call.Caller, Document: document),
                new DocumentStateComparer())
            from shown in roots[held.Body]
            select (position, shown)).Distinct())
            end.ReportDiagnostic(Diagnostic.Create(Descriptors.UnrecordedEdit, Location.Create(finding.Position.Tree, finding.Position.Span),
                finding.Position.Tree.GetText(end.CancellationToken).ToString(finding.Position.Span), finding.Root));
    }
}

file sealed class WorkerAccess(CompilationStart host, CallGraph graph, ThreadFacts threads, HeadlessDocuments headless, RhinoCommonSymbols sdk) : CompilationAnalyzer {
    private readonly ImmutableArray<ISymbol> _watcherConstructor = host.Members("M:Rhino.EventWatcher.#ctor(System.Boolean)");

    private readonly ConcurrentDictionary<ISymbol, string> _watching = new(SymbolEqualityComparer.Default);

    private CompilationStart Host { get; } = host;

    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
        threads.See(found, analysis);
        headless.See(found, analysis);
        if (found is IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised, Instance: { } watcher }, HandlerValue: var handler }
            && Among(raised, sdk.Watchers)
            && Host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(watcher).Any(origin
                => origin is IObjectCreationOperation { Constructor: { } constructor, Arguments: [{ Value.ConstantValue: { HasValue: true, Value: true } }] }
                && Among(constructor, _watcherConstructor)))
            foreach (IMethodSymbol body in graph.Targets(handler, analysis)) _watching.TryAdd(CallGraph.Node(body), Label(raised));
    }

    internal override void End(CompilationAnalysisContext end) {
        bool Bound(ISymbol member) => sdk.Bound(member) || Among(member, sdk.RuntimeData);
        foreach (((SyntaxTree Tree, TextSpan Span) Position, string Source) finding in threads.Reached(threads.Callbacks, threads.Continued(static _ => true), Bound)
            .Concat(threads.Reached(_watching.Select(static row => (Body: row.Key, Source: row.Value)), [], member => Bound(member) || Among(member, sdk.ObjectEdits)))
            .GroupBy(static row => Sites.Position(row.Site), static row => row.Source)
            .Where(rows => !headless.Owns(rows.Key))
            .Select(static rows => (rows.Key, rows.OrderBy(static source => source, StringComparer.Ordinal).First())))
            end.ReportDiagnostic(Diagnostic.Create(Descriptors.BackgroundControl, Location.Create(finding.Position.Tree, finding.Position.Span),
                finding.Position.Tree.GetText(end.CancellationToken).ToString(finding.Position.Span), finding.Source));
    }
}

file sealed class SolveBodies(CompilationStart host, CallGraph graph, HeadlessDocuments headless, GrasshopperSymbols grasshopper, RhinoCommonSymbols rhino) : CompilationAnalyzer {
    private readonly ImmutableArray<ISymbol> _polls = host.Members(
        $"M:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.ThrowIfCancellationRequested)}",
        $"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.IsCancellationRequested)}",
        $"P:{typeof(CancellationTokenSource).FullName}.{nameof(CancellationTokenSource.IsCancellationRequested)}");
    private readonly ImmutableArray<ISymbol> _linked = host.Members($"O:{typeof(CancellationTokenSource).FullName}.{nameof(CancellationTokenSource.CreateLinkedTokenSource)}");
    private readonly ImmutableArray<ISymbol> _sourced = host.Members($"P:{typeof(CancellationTokenSource).FullName}.{nameof(CancellationTokenSource.Token)}");
    private readonly INamedTypeSymbol? _token = host.Type(typeof(CancellationToken));
    private readonly ConcurrentQueue<(ISymbol From, ISymbol? Into, SyntaxReference Site)> _uses = new();
    private readonly ConcurrentQueue<(ISymbol Body, SyntaxReference Loop)> _loops = new();

    private CompilationStart Host { get; } = host;

    internal static bool Writes(ISymbol member, RhinoCommonSymbols sdk)
        => Among(member, sdk.ObjectEdits) || Among(member, sdk.Commits) || Among(member, sdk.TableEdits) || Among(member, sdk.Scripts) || Among(member, sdk.MenuScripts);

    internal override ImmutableArray<OperationKind> Kinds { get; } = [.. CallGraph.s_kinds, OperationKind.Loop];

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
        graph.See(found, analysis);
        headless.See(found, analysis);
        if (grasshopper.Tokens.IsEmpty) return;

        if (found is ILoopOperation loop && !Bounded(loop)) _loops.Enqueue((CallGraph.Caller(loop, analysis), loop.Syntax.GetReference()));
        IEnumerable<(IOperation Value, ISymbol? Into)> reads = found switch {
            IInvocationOperation { Instance: { } receiver } poll when Among(poll.TargetMethod, _polls) => [(receiver, null)],
            IPropertyReferenceOperation { Instance: { } receiver } poll when Among(poll.Property, _polls)
                && Consumer(poll) is not ISimpleAssignmentOperation { Target: IDiscardOperation } => [(receiver, null)],
            IPropertyReferenceOperation { Property: var option } stored when Same(option.Type, _token) && !IsInSource(option)
                && stored.Parent is ISimpleAssignmentOperation { Target: var target, Value: var given } && target == stored => [(given, null)],
            IInvocationOperation call when !Same(call.TargetMethod.ContainingType, _token) && !Among(call.TargetMethod, _linked)
                => from argument in call.Arguments
                   where !argument.IsImplicit && Same(argument.Parameter?.Type, _token)
                   select (argument.Value, IsInSource(call.TargetMethod) ? Declaration(argument.Parameter!) : null),
            _ => [],
        };
        foreach ((IOperation value, ISymbol? into) in reads) {
            DataFlow flow = Host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            foreach (IOperation origin in flow.ReachingDefinitions(value, held => held is IPropertyReferenceOperation { Instance: var owner } read && Among(read.Property, _sourced) ? owner : null)
                .SelectMany(origin => origin is IInvocationOperation link && Among(link.TargetMethod, _linked)
                    ? link.Arguments.SelectMany(static argument => argument.Value.DescendantsAndSelf()).SelectMany(token => flow.ReachingDefinitions(token))
                    : [origin]))
                if ((Variable(origin) ?? Target(origin)) is { } source && (source is IParameterSymbol || Among(source, grasshopper.Tokens)))
                    _uses.Enqueue((Declaration(source), into, found.Syntax.GetReference()));
        }
    }

    internal override void End(CompilationAnalysisContext end) {
        ImmutableArray<ISymbol> solves = [.. graph.Implementations(grasshopper.Processes).Select(static row => (ISymbol)row.Method).Distinct(SymbolEqualityComparer.Default)];
        ILookup<ISymbol, SyntaxReference> loops = _loops.ToLookup(static row => row.Body, static row => row.Loop, SymbolEqualityComparer.Default);
        Func<ISymbol, bool> everywhere = static _ => false;
        ImmutableArray<(ISymbol From, ISymbol Into)> passed = [.. from use in _uses where use.Into is not null select (use.From, use.Into)];
        ILookup<ISymbol, ISymbol> suppliers = passed.ToLookup(static row => row.Into, static row => row.From, SymbolEqualityComparer.Default);
        ILookup<ISymbol, ISymbol> receivers = passed.ToLookup(static row => row.From, static row => row.Into, SymbolEqualityComparer.Default);
        ImmutableHashSet<ISymbol> checkedTokens = Reached(_uses.Where(static use => use.Into is null).Select(static use => use.From),
            token => suppliers[token], SymbolEqualityComparer.Default).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ImmutableHashSet<ISymbol> solutionTokens = Reached(grasshopper.Tokens.Select(Declaration),
            token => receivers[token], SymbolEqualityComparer.Default).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ImmutableHashSet<(SyntaxTree, TextSpan)> observations = [
            .. from use in _uses
               where solutionTokens.Contains(use.From) && (use.Into is null || checkedTokens.Contains(use.Into))
               select Sites.Position(use.Site),
        ];
        ILookup<ISymbol, SyntaxReference> uncancelled = (
            from body in loops
            let edges = graph.Reached([body.Key], static _ => true, everywhere).ToLookup(static row => row.Site.SyntaxTree)
            from loop in body
            let inside = edges[loop.SyntaxTree].Where(row => loop.Span.Contains(row.Site.Span))
            where !inside.Any(row => observations.Contains(Sites.Position(row.Site)))
                && !graph.Reached(inside.SelectMany(static row => row.Bodies), static _ => true, everywhere).Any(row => observations.Contains(Sites.Position(row.Site)))
            select (Body: body.Key, Loop: loop)).ToLookup(static row => row.Body, static row => row.Loop, SymbolEqualityComparer.Default);

        foreach (Diagnostic finding in
            (from row in graph.Reached(solves, member => Writes(member, rhino), everywhere)
             where !headless.Owns(Sites.Position(row.Site))
             select Diagnostic.Create(Descriptors.SolveWrite,
                 Location.Create(row.Site.SyntaxTree, row.Site.Span), row.Site.GetSyntax(end.CancellationToken), Label(row.Root)))
            .Concat(
                from solve in solves
                where uncancelled.Count > 0
                from body in graph.Reached([solve], static _ => true, everywhere).SelectMany(static row => row.Bodies)
                    .Prepend(CallGraph.Node(solve)).Distinct(SymbolEqualityComparer.Default)
                from loop in uncancelled[body]
                select Diagnostic.Create(Descriptors.UncancelledSolve, Location.Create(loop.SyntaxTree, loop.Span), Label(solve))))
            end.ReportDiagnostic(finding);
    }

    private static bool Bounded(ILoopOperation loop)
        => loop switch {
            IForEachLoopOperation { Collection: var items } => Stripped(items) switch {
                IArrayCreationOperation { DimensionSizes: var sizes } => sizes.All(static size => size.ConstantValue.HasValue),
                ICollectionExpressionOperation { Elements: var elements } => elements.All(static element => element is not ISpreadOperation),
                _ => false,
            },
            IForLoopOperation {
                Before: [IVariableDeclarationGroupOperation { Declarations: [IVariableDeclarationOperation { Declarators: [var counter] }] }],
                Condition: IBinaryOperation {
                    OperatorMethod: null, LeftOperand: ILocalReferenceOperation left,
                    RightOperand.ConstantValue: { HasValue: true, Value: int limit }
                } test,
                AtLoopBottom: [IExpressionStatementOperation { Operation: var update }],
            } iteration when counter.Symbol.Type.SpecialType is SpecialType.System_Int32 && counter.Initializer?.Value.ConstantValue.HasValue is true
                && Same(left.Local, counter.Symbol) && Assigned(update).All(stepped => Same(stepped, counter.Symbol))
                && !iteration.Body.DescendantsAndSelf().SelectMany(Assigned).Any(assigned => Same(assigned, counter.Symbol))
                => (test.OperatorKind, update switch {
                    IIncrementOrDecrementOperation { OperatorMethod: null, Kind: var kind } => kind is OperationKind.Increment ? 1L : -1L,
                    ICompoundAssignmentOperation { OperatorMethod: null, OperatorKind: BinaryOperatorKind.Add, Value.ConstantValue: { HasValue: true, Value: int step } } => step,
                    ICompoundAssignmentOperation { OperatorMethod: null, OperatorKind: BinaryOperatorKind.Subtract, Value.ConstantValue: { HasValue: true, Value: int step } } => -(long)step,
                    _ => 0L,
                }) switch {
                    (BinaryOperatorKind.LessThan, > 0 and var step) => limit - 1L + step <= int.MaxValue,
                    (BinaryOperatorKind.LessThanOrEqual, > 0 and var step) => limit + step <= int.MaxValue,
                    (BinaryOperatorKind.GreaterThan, < 0 and var step) => limit + 1L + step >= int.MinValue,
                    (BinaryOperatorKind.GreaterThanOrEqual, < 0 and var step) => limit + step >= int.MinValue,
                    _ => false,
                },
            _ => false,
        };
}

file sealed class ResolverOrder(CompilationStart host, CallGraph graph, RhinoCommonSymbols sdk, ImmutableArray<ISymbol> resolvers) : CompilationAnalyzer {
    private readonly ImmutableArray<ISymbol> _resolving = host.Members(
        "E:System.Runtime.Loader.AssemblyLoadContext.Resolving", $"E:{typeof(AppDomain).FullName}.{nameof(AppDomain.AssemblyResolve)}");
    private readonly ConcurrentQueue<(ISymbol Body, ISymbol Member, SyntaxReference Site)> _bound = new();
    private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), bool> _executed = new();
    private volatile bool _resolved;

    private CompilationStart Host { get; } = host;

    internal override ImmutableArray<OperationKind> Kinds { get; } = [.. CallGraph.s_kinds, OperationKind.FieldReference, OperationKind.MethodReference, OperationKind.TypeOf];

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
        graph.See(found, analysis);
        if (found is IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised } } && Among(raised, _resolving)) _resolved = true;
        if ((found is ITypeOfOperation { TypeOperand: var named } ? named : Target(found)) is not { } member
            || found.ConstantValue.HasValue || Inside<INameOfOperation>(found) || Inside<IAttributeOperation>(found)) return;

        if (InAssemblyOf(member, sdk.Document)) _bound.Enqueue((CallGraph.Caller(found, analysis), member, found.Syntax.GetReference()));
        if (found is IInvocationOperation or IObjectCreationOperation && (IsInSource(member) || Among(member, resolvers)) && Extent(found) == Root(found)
            && !Host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken).Before(Root(found), held => held.Syntax == found.Syntax).FromEntry)
            _executed.TryAdd(Sites.Position(found), value: true);
    }

    internal override void End(CompilationAnalysisContext end) {
        if (_resolved) return;

        bool Resolves(ISymbol member) => Among(member, resolvers);
        Func<ISymbol, bool> everywhere = static _ => false;
        foreach ((ISymbol _, ISymbol member, SyntaxReference site) in
            from body in _bound.GroupBy(static row => row.Body, SymbolEqualityComparer.Default)
            where graph.Leaving(body.Key, everywhere, static edge => edge.Taker is not null).Any(edge => Resolves(edge.Member)
                || graph.Reached(edge.Bodies, Resolves, everywhere, inner => inner.Taker is not null || !_executed.ContainsKey(Sites.Position(inner.Site))).Any())
            select body.OrderBy(static row => row.Site.Span.Start).First())
            end.ReportDiagnostic(Diagnostic.Create(Descriptors.TypeBeforeResolver, Location.Create(site.SyntaxTree, site.Span), Label(member), Label(resolvers[0])));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ScriptRunnerRule() : CompilationStartAnalyzer(Descriptors.ScriptRunner, Descriptors.ScriptInEventWatcher) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static held => new RhinoCommonSymbols(held)) is var sdk && (!sdk.Scripts.IsEmpty || !sdk.MenuScripts.IsEmpty)
            ? [new AnalyzerAction.CompilationEnd(() => {
                CallGraph graph = host.Table(static held => new CallGraph(held));
                return new ScriptedCommands(graph, new ThreadFacts(host, graph, sdk), sdk);
            })]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnrecordedEditRule() : CompilationStartAnalyzer(Descriptors.UnrecordedEdit) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static held => new RhinoCommonSymbols(held)) is { ObjectEdits.IsEmpty: false } sdk && (!sdk.Inputs.IsEmpty || !sdk.InputEvents.IsEmpty)
            ? [new AnalyzerAction.CompilationEnd(() => new UnrecordedEdits(
                host, host.Table(static held => new CallGraph(held)), new HeadlessDocuments(host, sdk, member => UnrecordedEdits.Changes(member, sdk)), sdk))]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BackgroundControlRule() : CompilationStartAnalyzer(Descriptors.BackgroundControl) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static held => new RhinoCommonSymbols(held)) is var sdk
            && (sdk.Control is not null || !sdk.ThreadBound.IsEmpty || !sdk.ObjectEdits.IsEmpty || !sdk.RuntimeData.IsEmpty)
            ? [new AnalyzerAction.CompilationEnd(() => {
                CallGraph graph = host.Table(static held => new CallGraph(held));
                return new WorkerAccess(host, graph, new ThreadFacts(host, graph, sdk),
                    new HeadlessDocuments(host, sdk, member => Among(member, sdk.RuntimeData) || Among(member, sdk.ObjectEdits)), sdk);
            })]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UiThreadReadRule() : CompilationStartAnalyzer(Descriptors.UiThreadRead) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Table(static held => new GrasshopperSymbols(held)) is not { Processes.IsEmpty: false, Threading: [IPropertySymbol threading, ..], InterfaceThread: { } single } sdk)
            return [];

        RhinoCommonSymbols rhino = host.Table(static held => new RhinoCommonSymbols(held));
        CallGraph graph = host.Table(static held => new CallGraph(held));
        ComponentThreads components = new(host, graph, sdk, threading, single);
        return [
            new AnalyzerAction.CompilationEnd(() => new SolverReads(graph, new ThreadFacts(host, graph, rhino), components,
                new HeadlessDocuments(host, rhino, member => rhino.Document is { } document && Derives(member.ContainingType, document)), sdk, rhino)),
            new AnalyzerAction.OperationBlock(components.Collect),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UiThreadSolveRule() : CompilationStartAnalyzer(Descriptors.UiThreadSolve) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols grasshopper = host.Table(static held => new GrasshopperSymbols(held));
        if (grasshopper is not { Waits: [var wait, ..], Threading: [IPropertySymbol threading, ..], InterfaceThread: { } single }) return [];

        RhinoCommonSymbols rhino = host.Table(static held => new RhinoCommonSymbols(held));
        CallGraph graph = host.Table(static held => new CallGraph(held));
        ThreadFacts threads = new(host, graph, rhino);
        ComponentThreads components = new(host, graph, grasshopper, threading, single);
        return [
            new AnalyzerAction.CompilationEnd(() => new CallsIn(
                graph,
                threads.See,
                () => graph.Implementations(rhino.RunCommand).Select(static row => row.Method)
                    .Concat(components.Solves.Where(static row => row.Modes is { IsEmpty: false } modes && modes.All(static mode => mode is ComponentThreads.Mode.Ui))
                        .Select(static row => row.Process))
                    .Concat(graph.Given(member => (member is IEventSymbol && rhino.EtoMember(member)) || Among(member, rhino.Dispatchers))),
                member => Among(member, grasshopper.Waits),
                threads.Background,
                threads.Detached,
                (site, root) => Diagnostic.Create(Descriptors.UiThreadSolve, Location.Create(site.SyntaxTree, site.Span), Label(wait), Label(Enclosing(root))))),
            new AnalyzerAction.OperationBlock(components.Collect),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnbudgetedParallelRule() : CompilationStartAnalyzer(Descriptors.UnbudgetedParallel) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Table(static held => new GrasshopperSymbols(held)) is not { Processes.IsEmpty: false, Parallels.IsEmpty: false } grasshopper) return [];

        CallGraph graph = host.Table(static held => new CallGraph(held));
        ImmutableArray<ISymbol> operators = host.Members($"T:{typeof(ParallelEnumerable).FullName}", $"T:{typeof(Enumerable).FullName}");
        ImmutableArray<ISymbol> deferred = host.Members(
            $"T:{typeof(ParallelQuery).FullName}", $"T:{typeof(ParallelQuery<>).FullName}", $"T:{typeof(OrderedParallelQuery<>).FullName}",
            $"T:{typeof(IEnumerable<>).FullName}", $"T:{typeof(IOrderedEnumerable<>).FullName}");
        ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), Diagnostic> calls = new();

        bool Executes(IOperation query, DataFlow flow)
            => flow.Copies(query).Any(read => Consumer(read) switch {
                IForEachLoopOperation or ISpreadOperation => true,
                IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var next } call } when Among(next.ContainingType, operators)
                    => !Among(call.Type, deferred) || Executes(call, flow),
                _ => false,
            });

        return [new AnalyzerAction.CompilationEnd(() => new CallsIn(
            graph,
            (found, analysis) => {
                graph.See(found, analysis);
                if (found is IInvocationOperation { TargetMethod: var method } call && Among(method, grasshopper.Parallels)
                    && (!Among(method.ContainingType, operators) || Executes(call, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken))))
                    calls.TryAdd(Sites.Position(call), Diagnostic.Create(Descriptors.UnbudgetedParallel, Named(call), Label(method)));
            },
            () => graph.Implementations(grasshopper.Processes).Select(static row => row.Method),
            member => Among(member, grasshopper.Parallels),
            static _ => false,
            skip: null,
            (site, _) => calls.TryGetValue(Sites.Position(site), out Diagnostic? found) ? found : null))];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SolveRule() : CompilationStartAnalyzer(Descriptors.SolveWrite, Descriptors.UncancelledSolve) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static held => new GrasshopperSymbols(held)) is { Processes.IsEmpty: false } grasshopper && host.Table(static held => new RhinoCommonSymbols(held)) is var rhino
            ? [new AnalyzerAction.CompilationEnd(() => new SolveBodies(
                host, host.Table(static held => new CallGraph(held)), new HeadlessDocuments(host, rhino, member => SolveBodies.Writes(member, rhino)), grasshopper, rhino))]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeBeforeResolverRule() : CompilationStartAnalyzer(Descriptors.TypeBeforeResolver) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Members("O:RhinoInside.Resolver.Initialize") is { IsEmpty: false } resolvers && host.Table(static held => new RhinoCommonSymbols(held)) is { Document: not null } sdk
            ? [new AnalyzerAction.CompilationEnd(() => new ResolverOrder(host, host.Table(static held => new CallGraph(held)), sdk, resolvers))]
            : [];
}
