using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;
using Taraz.Analyzers.Rhino.Grasshopper;
using Taraz.Analyzers.Rhino.RhinoCommon;

namespace Taraz.Analyzers.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class SolverReads(CompilationStart host, CallGraph graph, GrasshopperSymbols grasshopper, RhinoCommonSymbols rhino, IPropertySymbol threading, IFieldSymbol interfaceThread) : CompilationAnalyzer {
    private enum Mode {
        Inherited,
        Worker,
        Ui,
    }
    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<Mode>> _modes = new(SymbolEqualityComparer.Default);
    private readonly ImmutableArray<ISymbol> _uiEffects = host.Configured("taraz.ui_effects");
    private readonly ImmutableArray<ISymbol> _deferred = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");

    private CompilationStart Host { get; } = host;

    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) => graph.See(found, analysis);

    internal void Collect(OperationBlockAnalysisContext analysis) {
        if (analysis.OwningSymbol is not IMethodSymbol method || (method.MethodKind is not MethodKind.Constructor
                && !Overridden(method).Any(held => Among(held, grasshopper.Hooks)))
            || analysis.OperationBlocks.FirstOrDefault() is not { } body
            || !Root(body).Descendants().Any(Sets))
            return;

        DataFlow flow = Host.Flow(body, analysis.GetControlFlowGraph(body), analysis.CancellationToken);
        (ImmutableArray<IOperation> writes, bool inherited) = flow.Before(Root(body), Sets);
        _modes.TryAdd(Declaration(method), [
            .. writes.Select(set => Chosen(flow, set, analysis.CancellationToken))
                .Concat(inherited || writes.IsEmpty ? [Mode.Inherited] : []).Distinct(),
        ]);
    }

    internal override void End(CompilationAnalysisContext end) {
        ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> solves = [.. graph.Implementations(grasshopper.Processes)];
        ImmutableArray<ISymbol> progress = [.. graph.Given(taker => Among(taker, grasshopper.AnimationProgress))];
        ImmutableHashSet<ISymbol> reachable = graph.Reached(solves.Select(static row => row.Method).Concat(progress), static _ => true, static _ => false)
            .SelectMany(static row => row.Bodies).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> roots = [
            .. solves.Where(row => !Interfaced(row.Type, end)).Select(static row => row.Method),
            .. progress,
            .. graph.Given(taker => Among(taker, rhino.Backgrounds)).Where(body => reachable.Contains(CallGraph.Node(body))),
        ];
        foreach (Diagnostic finding in (
            from node in graph.Reached(roots, held => Reading(held) is not null, Dispatched, Deferred).Select(row => row.Site.GetSyntax(end.CancellationToken)).Distinct()
            select Found(Host.Operation(node, end.CancellationToken))).OfType<Diagnostic>())
            end.ReportDiagnostic(finding);
    }

    private Diagnostic? Found(IOperation? read)
        => read is not null && Target(read) is { } member && Reading(member) is { } what
            && !(Consumer(read) is { } outer && Target(outer) is { } wider && Reading(wider) is not null)
            ? Diagnostic.Create(Descriptors.UiThreadRead, read.Syntax.GetLocation(), member.Name, what)
            : null;

    // --- [MODES]

    private bool Sets(IOperation held)
        => held switch {
            ISimpleAssignmentOperation { Target: var target } => Threaded(target),
            IDeconstructionAssignmentOperation { Target: var target } => Writes(target),
            _ => false,
        } && Own(held);

    private bool Threaded(IOperation target)
        => target is IPropertyReferenceOperation { Property: var property, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }
        && Same(property, threading);

    private bool Writes(IOperation target)
        => target is ITupleOperation { Elements: var elements } ? elements.Any(Writes) : Threaded(target);

    private IOperation? AssignedValue(IOperation target, IOperation value)
        => (target, Stripped(value)) switch {
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, AssignedValue).OfType<IOperation>().LastOrDefault(),
            _ => Threaded(target) ? value : null,
        };

    private Mode Chosen(DataFlow flow, IOperation set, CancellationToken token)
        => set is IAssignmentOperation { Target: var target, Value: var given }
            && AssignedValue(target, given) is { } value && flow.ReachingDefinitions(value) is { IsEmpty: false } origins
            && origins.All(origin => Settled(origin, token) is { HasValue: true, Value: var mode } && Equals(mode, interfaceThread.ConstantValue))
            ? Mode.Ui : Mode.Worker;

    private static Optional<object?> Settled(IOperation origin, CancellationToken token)
        => origin switch {
            { ConstantValue.HasValue: true } => origin.ConstantValue,
            IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true, DeclaringSyntaxReferences: [var declared] }, SemanticModel: { } model }
                when declared.SyntaxTree == model.SyntaxTree && declared.GetSyntax(token) is VariableDeclaratorSyntax { Initializer.Value: var value }
                => model.GetConstantValue(value, token),
            _ => default,
        };

    private ImmutableArray<Mode> Modes(IMethodSymbol method) => _modes.TryGetValue(Declaration(method), out ImmutableArray<Mode> held) ? held : [Mode.Inherited];

    private bool Interfaced(INamedTypeSymbol type, CompilationAnalysisContext end)
        => grasshopper.Hooks
            .Select(hook => Bases(type).SelectMany(owner
                => owner.GetMembers(hook.Name)).OfType<IMethodSymbol>().FirstOrDefault(method => Overridden(method).Any(held => Same(held, hook))))
            .OfType<IMethodSymbol>()
            .Aggregate(
                type.InstanceConstructors.All(made => Constructed(made, end, [with(SymbolEqualityComparer.Default)])),
                (mode, hook) => Modes(hook).All(written => written is Mode.Ui || (written is Mode.Inherited && mode)));

    private bool Constructed(IMethodSymbol made, CompilationAnalysisContext end, ImmutableHashSet<ISymbol> seen)
        => !seen.Contains(Declaration(made))
        && Modes(made).All(mode => mode is Mode.Ui
            || (mode is Mode.Inherited && Chained(made, end) is { } next && Constructed(next, end, seen.Add(Declaration(made)))));

    private IMethodSymbol? Chained(IMethodSymbol made, CompilationAnalysisContext end)
        => made.DeclaringSyntaxReferences
            .Select(reference => reference.GetSyntax(end.CancellationToken) switch {
                ConstructorDeclarationSyntax { Initializer: { } initializer } => initializer,
                TypeDeclarationSyntax { BaseList.Types: var types } => types.OfType<PrimaryConstructorBaseTypeSyntax>().FirstOrDefault(),
                _ => (SyntaxNode?)null,
            })
            .OfType<SyntaxNode>()
            .Select(node => Host.Model(node.SyntaxTree).GetSymbolInfo(node, end.CancellationToken).Symbol)
            .OfType<IMethodSymbol>()
            .FirstOrDefault()
        ?? made.ContainingType.BaseType?.InstanceConstructors.FirstOrDefault(static held => held.Parameters.IsEmpty);

    // --- [READS]

    private string? Reading(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction } => null,
            _ when Dispatched(member) || Among(member, rhino.Headless) => null,
            { ContainingType: var owner } when rhino.Document is { } document && Derives(owner, document) => "the Rhino document",
            _ when rhino.EtoMember(member) => "an Eto control",
            { ContainingType: var owner } when rhino.InterfaceType(owner) => "a Rhino UI member",
            { ContainingType: var owner } when Same(owner, rhino.App) && Shown(Typed(member)) => "a `RhinoApp` UI member",
            _ => null,
        };

    private bool Shown(ITypeSymbol? type) => rhino.InterfaceType(type) || (rhino.Control is { } control && Derives(type, control));

    private bool Dispatched(ISymbol held) => Among(held, rhino.Dispatchers);

    private bool Deferred(CallGraph.Edge edge) => Among(edge.Consumer, _uiEffects) && Among(edge.Taker, _deferred);

    private static bool Own(IOperation held)
        => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)
        && Ancestor<IOperation>(held, static outer => outer is IAnonymousFunctionOperation or ILocalFunctionOperation) is null;
}

file sealed class CallsIn(
    CallGraph graph,
    Func<IEnumerable<ISymbol>> roots,
    Func<ISymbol, bool> targets,
    Func<ISymbol, bool> stops,
    Func<SyntaxReference, ISymbol, CompilationAnalysisContext, Diagnostic?> find) : CompilationAnalyzer {
    internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) => graph.See(found, analysis);

    internal override void End(CompilationAnalysisContext end) {
        foreach (Diagnostic diagnostic in (
            from reached in graph.Reached(roots(), targets, stops)
            group reached by (reached.Site.SyntaxTree, reached.Site.Span) into site
            let evidence = site.OrderBy(static row => Label(Enclosing(row.Root)), StringComparer.Ordinal).First()
            select find(evidence.Site, evidence.Root, end)).OfType<Diagnostic>())
            end.ReportDiagnostic(diagnostic);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ScriptRunnerRule() : CompilationStartAnalyzer(Descriptors.ScriptRunner, Descriptors.ScriptInEventWatcher) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static host => new RhinoCommonSymbols(host)) is { } sdk && (!sdk.Scripts.IsEmpty || !sdk.MenuScripts.IsEmpty)
            ? [new AnalyzerAction.CompilationEnd(() => new Scripted(host.Table(static host => new CallGraph(host)), sdk))]
            : [];

    private sealed class Scripted(CallGraph graph, RhinoCommonSymbols sdk) : CompilationAnalyzer {
        private readonly ImmutableHashSet<ISymbol> _posted = [with(DeclarationComparer.s_shared), .. sdk.Posts];
        private readonly ImmutableHashSet<ISymbol> _background = [with(DeclarationComparer.s_shared), .. sdk.Backgrounds];
        private readonly ImmutableHashSet<ISymbol> _scripts = [with(DeclarationComparer.s_shared), .. sdk.Scripts, .. sdk.MenuScripts];

        private RhinoCommonSymbols Sdk { get; } = sdk;

        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) => graph.See(found, analysis);

        internal override void End(CompilationAnalysisContext end) {
            ILookup<SyntaxTree, TextSpan> watched = (
                from row in graph.Reached(graph.Given(taker => Among(taker, Sdk.Deletions)), _scripts.Contains, _posted.Contains)
                select row.Site).ToLookup(static site => site.SyntaxTree, static site => site.Span);
            IEnumerable<Diagnostic> watchers
                = from tree in watched
                  from span in tree.Distinct()
                  from watcher in Sdk.Deletions
                  select Diagnostic.Create(Descriptors.ScriptInEventWatcher, Location.Create(tree.Key, span), Label(watcher));
            ILookup<ISymbol, INamedTypeSymbol> commands = (
                from command in graph.Implementations(Sdk.RunCommand)
                let style = Bases(command.Type).Select(held => Marked(held, Sdk.CommandStyle)).FirstOrDefault(static held => held is not null)
                where style?.ConstructorArguments is not [{ Value: int flags }] || Sdk.ScriptRunner?.ConstantValue is not int runner || (flags & runner) is 0
                select command).ToLookup(static ISymbol (command) => command.Method, static command => command.Type, SymbolEqualityComparer.Default);
            IEnumerable<ISymbol> scripted = graph.Reached(commands.Select(static command => command.Key), _scripts.Contains, held
                => _posted.Contains(held) || _background.Contains(held))
                .Where(row => !watched[row.Site.SyntaxTree].Contains(row.Site.Span))
                .Select(static row => row.Root).Distinct(SymbolEqualityComparer.Default);
            IEnumerable<Diagnostic> unstyled
                = from body in scripted
                  from command in commands[body]
                  from location in command.Locations.Where(static site => site.IsInSource).Take(1)
                  select Diagnostic.Create(Descriptors.ScriptRunner, location, command.Name);

            foreach (Diagnostic finding in watchers.Concat(unstyled)) end.ReportDiagnostic(finding);
        }
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnrecordedEditRule() : CompilationStartAnalyzer(Descriptors.UnrecordedEdit) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static host => new RhinoCommonSymbols(host)) is { ObjectEdits.IsEmpty: false } sdk && (!sdk.Inputs.IsEmpty || !sdk.InputEvents.IsEmpty)
            ? [new AnalyzerAction.CompilationEnd(() => new Unrecorded(host, host.Table(static host => new CallGraph(host)), sdk))]
            : [];

    private sealed class Unrecorded(CompilationStart host, CallGraph graph, RhinoCommonSymbols sdk) : CompilationAnalyzer {
        private readonly ImmutableArray<ISymbol> _ends = host.Members("M:Rhino.RhinoDoc.EndUndoRecord(System.UInt32)");
        private readonly ImmutableArray<ISymbol> _records = host.Members("O:Rhino.RhinoDocUndoRecord.#ctor");
        private readonly ImmutableArray<ISymbol> _active = host.Members("P:Rhino.RhinoDoc.UndoRecordingIsActive");
        private readonly ImmutableArray<ISymbol> _serials = host.Members("P:Rhino.RhinoDoc.CurrentUndoRecordSerialNumber");
        private readonly ImmutableArray<ISymbol> _dispose = host.Members("M:Rhino.RhinoDocUndoRecord.Dispose", "M:System.IDisposable.Dispose");
        private readonly ConditionalWeakTable<ControlFlowGraph, ImmutableHashSet<ISymbol>> _bodies = new();
        private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), byte> _scoped = new();
        private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), byte> _writes = new();

        private CompilationStart Host { get; } = host;

        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            graph.See(found, analysis);
            if (Target(found) is not { } member || Inside<INameOfOperation>(found)) return;

            bool writes = found is IInvocationOperation && Among(member, sdk.ObjectEdits);
            if (!writes && !IsInSource(member) && member is not IMethodSymbol { MethodKind: MethodKind.DelegateInvoke }) return;

            (SyntaxTree SyntaxTree, TextSpan Span) position = (found.Syntax.SyntaxTree, found.Syntax.Span);
            if (writes) _writes.TryAdd(position, 0);

            ControlFlowGraph body = analysis.GetControlFlowGraph();
            ImmutableHashSet<ISymbol> boundaries = _bodies.GetValue(body, root => root.OriginalOperation.DescendantsAndSelf()
                .Select(Target).OfType<ISymbol>().Where(held => Among(held, sdk.UndoRecords) || Among(held, _records)
                    || Among(held, _ends) || Among(held, _active) || Among(held, _serials))
                .ToImmutableHashSet(DeclarationComparer.s_shared));
            if (boundaries.IsEmpty) return;

            DataFlow flow = Host.Flow(found, body, analysis.CancellationToken);
            IOperation? document = writes && found is IInvocationOperation { Instance: { } table }
                && flow.ReachingDefinitions(table) is [IPropertyReferenceOperation { Property: var property, Instance: var receiver }] && Among(property, sdk.Objects)
                ? receiver : null;

            bool Matches(IOperation? value)
                => document is null || (value is not null && (flow.SameOrigin(value, document, static _ => false)
                    || (flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Property: var serial, Instance: var owner }]
                        && Among(serial, sdk.Serials) && flow.SameOrigin(owner, document, static _ => false))));

            bool Opens(IOperation held)
                => held switch {
                    IInvocationOperation call when Among(call.TargetMethod, sdk.UndoRecords) => Matches(call.Instance),
                    IObjectCreationOperation creation when Among(creation.Constructor, _records)
                        && (Ancestor<IUsingOperation>(creation, region => region.Resources.Syntax.Span.Contains(creation.Syntax.Span)) is not { } scope
                            || scope.Body.Syntax.Span.Contains(found.Syntax.Span))
                        && (Ancestor<IUsingDeclarationOperation>(creation, static _ => true)?.Parent is not { } block
                            || block.Syntax.Span.Contains(found.Syntax.Span))
                        => Matches(creation.Arguments.FirstOrDefault(static argument => (argument.Parameter?.Ordinal) is 0)?.Value),
                    _ => false,
                };

            bool Closes(IOperation held)
                => held is IInvocationOperation call && ((Among(call.TargetMethod, _ends) && Matches(call.Instance)
                    && Argument(call, 0)?.ConstantValue is not { HasValue: true, Value: 0u })
                    || (Among(call.TargetMethod, _dispose) && call.Instance is { } record && flow.ReachingDefinitions(record).Any(Opens)));

            (ImmutableArray<IOperation> prior, bool entry) = boundaries.Overlaps(sdk.UndoRecords) || boundaries.Overlaps(_records) || boundaries.Overlaps(_ends)
                ? flow.Before(found, held => Opens(held) || Closes(held))
                : ([], true);
            bool recorded = (!entry && !prior.IsEmpty && prior.All(Opens))
                || ((boundaries.Overlaps(_active) || boundaries.Overlaps(_serials)) && !prior.Any(Closes) && flow.Guarded(found, (condition, truth) =>
                    (truth && condition is IPropertyReferenceOperation reference && Among(reference.Property, _active) && Matches(reference.Instance))
                    || (DataFlow.UndoState(condition, truth) is (var value, true)
                        && flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Property: var serial, Instance: var owner }] && Among(serial, _serials) && Matches(owner))));
            if (recorded) _scoped.TryAdd(position, 0);
        }

        internal override void End(CompilationAnalysisContext end) {
            ILookup<ISymbol, string> roots = graph.Implementations(sdk.Inputs).Select(static input => (Body: (ISymbol)input.Method, Shown: Label(input.Method)))
                .Concat(from raised in sdk.InputEvents from body in graph.Given(taker => Same(taker, raised)) select (Body: body, Shown: Label(raised)))
                .ToLookup(static root => root.Body, static root => root.Shown, SymbolEqualityComparer.Default);

            bool Recorded(ISymbol body) => Overridden(body).Any(held => Among(held, sdk.RecordedInputs));
            bool Scoped(CallGraph.Edge edge) => _scoped.ContainsKey((edge.Site.SyntaxTree, edge.Site.Span));

            foreach (IGrouping<((SyntaxTree SyntaxTree, TextSpan Span) position, string Root), SyntaxReference>? group in
                from row in graph.Reached(roots.Select(static root => root.Key), member => Among(member, sdk.ObjectEdits), Recorded, Scoped)
                let position = (row.Site.SyntaxTree, row.Site.Span)
                where _writes.ContainsKey(position)
                from root in roots[row.Root]
                group row.Site by (position, Root: root)) {
                SyntaxNode syntax = group.First().GetSyntax(end.CancellationToken);
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.UnrecordedEdit, syntax.GetLocation(), syntax, group.Key.Root));
            }
        }
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BackgroundControlRule() : CompilationStartAnalyzer(Descriptors.BackgroundControl) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static held => new RhinoCommonSymbols(held)) is var sdk
            && (sdk.Control is not null || !sdk.ThreadBound.IsEmpty || !sdk.ObjectEdits.IsEmpty)
            ? [new AnalyzerAction.CompilationEnd(() => new Pooled(host, host.Table(static held => new CallGraph(held)), sdk))]
            : [];

    private sealed class Pooled(CompilationStart host, CallGraph graph, RhinoCommonSymbols sdk) : CompilationAnalyzer {
        private readonly ImmutableArray<ISymbol> _factories = host.Members(
            $"O:{typeof(TaskFactory).FullName}.{nameof(TaskFactory.StartNew)}", $"O:{typeof(TaskFactory<>).FullName}.{nameof(TaskFactory<>.StartNew)}");

        private readonly ImmutableArray<ISymbol> _defaultScheduler = host.Members($"P:{typeof(TaskScheduler).FullName}.{nameof(TaskScheduler.Default)}");

        private readonly INamedTypeSymbol? _scheduler = host.Type(typeof(TaskScheduler));

        private readonly ImmutableArray<ISymbol> _watcherConstructor = host.Members("M:Rhino.EventWatcher.#ctor(System.Boolean)");

        private readonly ConcurrentDictionary<ISymbol, string> _pooled = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<ISymbol, string> _watching = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentDictionary<(SyntaxTree Tree, TextSpan Span), byte> _guarded = new();

        private CompilationStart Host { get; } = host;

        internal override ImmutableArray<OperationKind> Kinds => CallGraph.s_kinds;

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            graph.See(found, analysis);
            DataFlow? flow = null;
            DataFlow Within() => flow ??= Host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            bool PoolScheduler(IOperation scheduler)
                => Within().ReachingDefinitions(scheduler) is { IsEmpty: false } schedulers && schedulers.All(origin => Among(Target(origin), _defaultScheduler));
            if (found is IInvocationOperation call && Among(call.TargetMethod, _factories)
                && (call.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, _scheduler)) is { Value: var scheduler }
                    ? PoolScheduler(scheduler)
                    : call.Instance is { } factory && Within().ReachingDefinitions(factory) is { IsEmpty: false } factories
                        && factories.All(created => created is IObjectCreationOperation construction
                            && construction.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, _scheduler)) is { Value: var inherited }
                            && PoolScheduler(inherited)))) {
                foreach (IMethodSymbol body in call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)
                    .SelectMany(argument => graph.Targets(argument.Value, analysis)))
                    _pooled.TryAdd(body, Label(call.TargetMethod));
            }

            if (found is IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised, Instance: { } watcher }, HandlerValue: var handler }
                && Among(raised, sdk.Watchers)
                && Within().ReachingDefinitions(watcher).Any(origin
                    => origin is IObjectCreationOperation { Constructor: { } constructor, Arguments: [{ Value.ConstantValue: { HasValue: true, Value: true } }] }
                    && Among(constructor, _watcherConstructor))) {
                foreach (IMethodSymbol body in graph.Targets(handler, analysis)) _watching.TryAdd(body, Label(raised));
            }

            if (Target(found) is { } member && (sdk.Bound(member) || Among(member, sdk.ObjectEdits))
                && Within().Guarded(found, (condition, outcome) => Among(Target(Stripped(condition)), outcome ? sdk.IsOnMainThread : sdk.InvokeRequired)))
                _guarded.TryAdd((found.Syntax.SyntaxTree, found.Syntax.Span), 0);
        }

        internal override void End(CompilationAnalysisContext end) {
            IEnumerable<(ISymbol Body, string Source)> callbacks =
                from overloads in sdk.Backgrounds.Where(member => !Among(member, _factories)).GroupBy(Label, StringComparer.Ordinal)
                let members = overloads.ToImmutableArray()
                from body in graph.Given(taker => Among(taker, members))
                select (body, overloads.Key);
            ILookup<ISymbol, string> workers = callbacks.Concat(_pooled.Select(static row => (Body: row.Key, Source: row.Value)))
                .ToLookup(static row => row.Body, static row => row.Source, SymbolEqualityComparer.Default);
            bool Dispatched(ISymbol member) => Among(member, sdk.Dispatchers);

            foreach ((SyntaxReference Site, string Source) finding in
                (from row in graph.Reached(workers.Select(static held => held.Key), sdk.Bound, Dispatched)
                 from source in workers[row.Root]
                 select (row.Site, Source: source))
                .Concat(
                    from row in graph.Reached(_watching.Keys, member => sdk.Bound(member) || Among(member, sdk.ObjectEdits), Dispatched)
                    select (row.Site, Source: _watching[row.Root]))
                .Where(row => !_guarded.ContainsKey((row.Site.SyntaxTree, row.Site.Span)))
                .GroupBy(static row => Location.Create(row.Site.SyntaxTree, row.Site.Span))
                .Select(static rows => rows.OrderBy(static row => row.Source, StringComparer.Ordinal).First()))
                end.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.BackgroundControl, Location.Create(finding.Site.SyntaxTree, finding.Site.Span),
                    finding.Site.GetSyntax(end.CancellationToken), finding.Source));
        }
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UiThreadReadRule() : CompilationStartAnalyzer(Descriptors.UiThreadRead) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Table(static held => new GrasshopperSymbols(held)) is not { Processes.IsEmpty: false, Threading: [IPropertySymbol threading, ..], InterfaceThread: { } single } sdk)
            return [];

        SolverReads reads = new(host, host.Table(static held => new CallGraph(held)), sdk, host.Table(static held => new RhinoCommonSymbols(held)), threading, single);
        return [new AnalyzerAction.CompilationEnd(() => reads), new AnalyzerAction.OperationBlock(reads.Collect)];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UiThreadSolveRule() : CompilationStartAnalyzer(Descriptors.UiThreadSolve) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols grasshopper = host.Table(static held => new GrasshopperSymbols(held));
        RhinoCommonSymbols rhino = host.Table(static held => new RhinoCommonSymbols(held));
        return grasshopper.Waits is [var wait, ..] ? [
            new AnalyzerAction.CompilationEnd(() => {
                CallGraph graph = host.Table(static held => new CallGraph(held));
                return new CallsIn(
                    graph,
                    () => graph.Implementations(rhino.RunCommand).Select(static row => row.Method)
                        .Concat(graph.Given(member => (member is IEventSymbol && rhino.EtoMember(member)) || Among(member, rhino.Dispatchers))),
                    member => Among(member, grasshopper.Waits),
                    member => Among(member, rhino.Backgrounds),
                    (site, root, _) => Diagnostic.Create(Descriptors.UiThreadSolve, Location.Create(site.SyntaxTree, site.Span), Label(wait), Label(Enclosing(root))));
            }),
        ] : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnbudgetedParallelRule() : CompilationStartAnalyzer(Descriptors.UnbudgetedParallel) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static held => new GrasshopperSymbols(held)) is { Processes.IsEmpty: false, Parallels.IsEmpty: false } grasshopper
            ? [new AnalyzerAction.CompilationEnd(() => {
                CallGraph graph = host.Table(static held => new CallGraph(held));
                return new CallsIn(
                    graph, () => graph.Implementations(grasshopper.Processes).Select(static row => row.Method), member => Among(member, grasshopper.Parallels), static _ => false,
                    (site, _, end) => host.Operation(site.GetSyntax(end.CancellationToken), end.CancellationToken) is IInvocationOperation call
                        ? Diagnostic.Create(Descriptors.UnbudgetedParallel, Named(call), Label(call.TargetMethod)) : null);
            })]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SolveRule() : CompilationStartAnalyzer(Descriptors.SolveWrite, Descriptors.UncancelledSolve) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static held => new GrasshopperSymbols(held)) is { Processes.IsEmpty: false } grasshopper
            ? [new AnalyzerAction.CompilationEnd(() => new Solves(
                host, host.Table(static held => new CallGraph(held)), grasshopper, host.Table(static held => new RhinoCommonSymbols(held))))]
            : [];

    private sealed class Solves(CompilationStart host, CallGraph graph, GrasshopperSymbols grasshopper, RhinoCommonSymbols rhino) : CompilationAnalyzer {
        private readonly ImmutableArray<ISymbol> _polls = host.Members(
            $"M:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.ThrowIfCancellationRequested)}",
            $"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.IsCancellationRequested)}");
        private readonly INamedTypeSymbol? _token = host.Type(typeof(CancellationToken));
        private readonly ConcurrentBag<(ISymbol From, ISymbol? Into, SyntaxReference Site)> _uses = [];
        private readonly ConcurrentBag<(ISymbol Body, SyntaxReference Loop)> _loops = [];

        private CompilationStart Host { get; } = host;

        internal override ImmutableArray<OperationKind> Kinds { get; } = [.. CallGraph.s_kinds, OperationKind.Loop];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            graph.See(found, analysis);
            if (grasshopper.Tokens.IsEmpty) return;
            if (found is ILoopOperation loop && !Bounded(loop)) _loops.Add((CallGraph.Caller(loop, analysis), loop.Syntax.GetReference()));
            IEnumerable<(IOperation Value, ISymbol? Into)> reads = found switch {
                IInvocationOperation { Instance: { } receiver } poll when Among(poll.TargetMethod, _polls) => [(receiver, null)],
                IPropertyReferenceOperation { Instance: { } receiver } poll when Among(poll.Property, _polls)
                    && Consumer(poll) is not ISimpleAssignmentOperation { Target: IDiscardOperation } => [(receiver, null)],
                IInvocationOperation call when !Same(call.TargetMethod.ContainingType, _token)
                    => from argument in call.Arguments
                       where !argument.IsImplicit && Same(argument.Parameter?.Type, _token)
                       select (argument.Value, IsInSource(call.TargetMethod) ? Declaration(argument.Parameter!) : null),
                _ => [],
            };
            foreach ((IOperation value, ISymbol? into) in reads)
                foreach (IOperation origin in Host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value))
                    if ((Variable(origin) ?? Target(origin)) is { } source && (source is IParameterSymbol || Among(source, grasshopper.Tokens)))
                        _uses.Add((Declaration(source), into, found.Syntax.GetReference()));
        }

        internal override void End(CompilationAnalysisContext end) {
            ImmutableArray<ISymbol> solves = [.. graph.Implementations(grasshopper.Processes).Select(static row => (ISymbol)row.Method).Distinct(SymbolEqualityComparer.Default)];
            ILookup<ISymbol, SyntaxReference> loops = _loops.ToLookup(static row => row.Body, static row => row.Loop, SymbolEqualityComparer.Default);
            Func<ISymbol, bool> everywhere = static _ => false;
            bool Modifies(ISymbol member) => Among(member, rhino.ObjectEdits) || Among(member, rhino.Scripts);
            ILookup<ISymbol, ISymbol> supplied = _uses.Where(static use => use.Into is not null)
                .ToLookup(static use => use.Into!, static use => use.From, SymbolEqualityComparer.Default);
            ImmutableHashSet<ISymbol> checkedTokens = Reached(_uses.Where(static use => use.Into is null).Select(static use => use.From),
                parameter => supplied[parameter], SymbolEqualityComparer.Default).ToImmutableHashSet(SymbolEqualityComparer.Default);
            ImmutableHashSet<(SyntaxTree, TextSpan)> observations = [
                .. from use in _uses
                   where Among(use.From, grasshopper.Tokens) && (use.Into is null || checkedTokens.Contains(use.Into))
                   select (use.Site.SyntaxTree, use.Site.Span),
            ];
            bool Observed(SyntaxReference site) => observations.Contains((site.SyntaxTree, site.Span));
            ILookup<ISymbol, SyntaxReference> uncancelled = (
                from body in loops
                let edges = graph.Reached([body.Key], static _ => true, everywhere).ToLookup(static row => row.Site.SyntaxTree)
                from loop in body
                let inside = edges[loop.SyntaxTree].Where(row => loop.Span.Contains(row.Site.Span))
                where !inside.Any(row => Observed(row.Site))
                    && !graph.Reached(inside.SelectMany(static row => row.Bodies), static _ => true, everywhere).Any(row => Observed(row.Site))
                select (Body: body.Key, Loop: loop)).ToLookup(static row => row.Body, static row => row.Loop, SymbolEqualityComparer.Default);

            foreach (Diagnostic finding in
                (from row in graph.Reached(solves, Modifies, everywhere)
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
                    AtLoopBottom: [IExpressionStatementOperation { Operation: IIncrementOrDecrementOperation { OperatorMethod: null, Target: var stepped } update }],
                } iteration when counter.Symbol.Type.SpecialType is SpecialType.System_Int32 && counter.Initializer?.Value.ConstantValue.HasValue is true
                    && Same(left.Local, counter.Symbol) && Same(Variable(stepped), counter.Symbol)
                    && !iteration.Body.DescendantsAndSelf().SelectMany(Assigned).Any(assigned => Same(assigned, counter.Symbol))
                    => (test.OperatorKind, update.Kind) switch {
                        (BinaryOperatorKind.LessThan, OperationKind.Increment) or (BinaryOperatorKind.GreaterThan, OperationKind.Decrement) => true,
                        (BinaryOperatorKind.LessThanOrEqual, OperationKind.Increment) => limit < int.MaxValue,
                        (BinaryOperatorKind.GreaterThanOrEqual, OperationKind.Decrement) => limit > int.MinValue,
                        _ => false,
                    },
                _ => false,
            };
    }
}
