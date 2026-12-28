using System.Collections.Concurrent;
using System.Collections.Generic;
using Grasshopper2.Components;
using Grasshopper2.Components.Standard;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Parameters.Standard;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SolutionReport(SolutionId Id, SolutionPhase Phase, NodaTime.Duration Age, Seq<(IDocumentObject Object, Message Message)> Messages) {
    public Fin<SolutionReport> Valid() {
        Seq<Error> errors = Messages.Filter(static row => row.Message.Level is MessageLevel.Error)
            .Map(static row => (Error)Fault.Of(RhinoReason.Unfinished,
                (Conversions.Present(row.Object.DisplayName).IfNone(row.Object.Nomen.Name), row.Message.Text),
                inner: Conversions.Present(row.Message.Info).Map(static info => Error.New(info))))
            .Strict();
        return Phase is SolutionPhase.Completed && errors.IsEmpty
            ? this
            : Fault.Of(RhinoReason.Unfinished, (Id, Phase), inner: errors.IsEmpty ? None : Some(Error.Many(errors)));
    }
}

public sealed record SolvedComponent(Component Component, SolutionReport Report) {
    public Fin<Tree<T>> Output<T>(int index = 0) where T : notnull
        => Conversions.Within(index, Component.Parameters.OutputCount).Bind(_ => Component.Parameters.Output(index).Solved<T>());
}

public sealed class DocumentEvaluation {
    private readonly Document _host;
    private readonly Document _inner;
    private readonly FrozenDictionary<string, (IParameter Parameter, ITree Fallback)> _inputs;
    private readonly Seq<(string Name, IParameter Parameter)> _outputs;

    internal DocumentEvaluation(
        Document host,
        Document inner,
        FrozenDictionary<string, (IParameter Parameter, ITree Fallback)> inputs,
        Seq<(string Name, IParameter Parameter)> outputs)
        => (_host, _inner, _inputs, _outputs) = (host, inner, inputs, outputs);

    public Seq<string> Inputs => toSeq(_inputs.Keys).Strict();

    public Seq<string> Outputs => _outputs.Map(static output => output.Name).Strict();

    public IO<(Map<string, ITree> Outputs, SolutionReport Report)> Evaluate(Map<string, ITree> values, RhinoDoc? model = null)
        => DocumentEdit.Exclusive(_host,
            from assigned in IO.lift(() => values.ToSeq().Map(static row => row.Key).Find(name => !_inputs.ContainsKey(name))
                .Match(Some: static Fin<Unit> (name) => Fault.Of(RhinoReason.Missing, name), None: static () => unit)
                .Map(_ => toSeq(_inputs)
                    .Map(row => (row.Value.Parameter, Tree: values.Find(row.Key).IfNone(row.Value.Fallback)))
                    .Filter(static row => !ReferenceEquals(row.Parameter.PersistentDataWeak, row.Tree))
                    .Iter(static row => {
                        row.Parameter.PersistentDataWeak = row.Tree;
                        row.Parameter.Expire();
                    }))).OnMainThread
            from report in DocumentSolutions.Solve(_host, SolutionMode.Headless, model, frame: null)
            from evaluated in IO.lift(() => Read(report)).OnMainThread
            select evaluated);

    private Fin<(Map<string, ITree> Outputs, SolutionReport Report)> Read(SolutionReport report) {
        SolutionId revision = report.Id;
        ServerState inner = _inner.Solution.State;
        return from ready in Fault.Unless(_host.Solution.State.RelevantId == revision, RhinoReason.Taken, revision)
               from outer in report.Valid()
               from solved in Conversions.Present(inner is { MostRecentlyCompleted.Phase: SolutionPhase.Completed, CurrentlyRunning: null }, inner.MostRecentlyCompleted)
                   .ToFin(Fault.Of(RhinoReason.Unfinished, (revision, inner.RelevantId, inner.Phase)))
               let inside = DocumentSolutions.Report(solved)
               from accepted in (outer with { Messages = (outer.Messages + inside.Messages).Strict() }).Valid()
               from rows in _outputs.Traverse(output => output.Parameter.State switch {
                   { Phase: Grasshopper2.Doc.Phase.Completed, CurrentId: var id, Data: var data } when id <= revision && data.Tree() is { } tree
                       => Fin.Succ((output.Name, tree)),
                   _ => Fault.Of(RhinoReason.Unfinished, (revision, output.Name)),
               }).As()
               from current in Fault.Unless(_host.Solution.State.RelevantId == revision && _inner.Solution.State.RelevantId == inner.RelevantId,
                   RhinoReason.Taken, revision)
               select (toMap(rows), accepted);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentSolutions {
    private static readonly Lock s_gate = new();
    private static readonly Atom<(int Depth, bool Prior, Seq<Document> Documents)> s_pause = Atom((0, true, Seq<Document>()));
    private static readonly ConcurrentDictionary<CancellationToken, (RhinoDoc? Model, AnimationFrame? Frame)> s_context = new();

    public static HostEvent<bool> EnabledChanged { get; } = HostEvent
        .Of<EventHandler, EventArgs>(static handler => SolutionServer.EnabledChanged += handler, static handler => SolutionServer.EnabledChanged -= handler,
            static deliver => (_, args) => deliver(args))
        .Choose(static _ => Some(SolutionServer.EnableSolutions));

    // --- [SCHEDULING]

    internal static void Schedule(Document? document)
        => Optional(document).Filter(static doc => doc.State is DocumentState.Active && !Deferred(doc) && SolutionServer.EnableSolutions)
            .Iter(static doc => _ = doc.Solution.Start());

    public static void Schedule(IDocumentObject root)
        => (root.Document is { State: DocumentState.Active } document && SolutionServer.EnableSolutions && !Deferred(document)
            ? new Action(() => document.Solution.DelayedExpire(root))
            : () => {
                root.Expire();
                Schedule(root.Document);
            })();

    private static bool Deferred(Document document) {
        lock (s_gate)
            return s_pause.Swap(state => state.Depth is 0 || state.Documents.Exists(held => ReferenceEquals(held, document))
                ? state
                : state with { Documents = state.Documents.Add(document) }).Depth > 0;
    }

    public static IO<T> Paused<T>(Seq<Document> documents, IO<T> body)
        => (from tracked in IO.lift(Seq<Document> () => documents.Distinct().Strict())
            from paused in Scopes.Acquired(
                IO.lift(() => {
                    lock (s_gate) {
                        _ = s_pause.Swap(state => state.Depth is 0
                            ? (1, SolutionServer.EnableSolutions, tracked)
                            : (state.Depth + 1, state.Prior, state.Documents + tracked));
                        return Enabled(value: false);
                    }
                }),
                static paused => IO.lift(static Seq<Document> () => {
                    lock (s_gate) {
                        (int depth, bool prior, Seq<Document> held) = s_pause.Value;
                        _ = s_pause.Swap(static state => state.Depth > 1 ? state with { Depth = state.Depth - 1 } : (0, true, []));
                        return depth > 1 ? [] : Enabled(prior).Return(prior ? held.Distinct().Strict() : []);
                    }
                }).Bind(static held => Calls.Each(held.Map(static document => IO.lift(() => { Schedule(document); }))).Map(unit)))
            from stopped in IO.lift(() => tracked.Iter(static document => document.Solution.Stop()))
            from value in body
            select value).Bracket();

    private static Unit Enabled(bool value)
        => Try.lift(() => SolutionServer.EnableSolutions = value).Run().Map(static _ => unit).IfFail(static error => Session.Failed(error));

    // --- [SOLVING]

    extension(Solution solution) {
        public RhinoDoc? Model => s_context.GetValueOrDefault(solution.Token).Model;

        public AnimationFrame? Frame => s_context.GetValueOrDefault(solution.Token).Frame;
    }

    extension(Document document) {
        public IO<SolutionReport> Solve(SolutionMode mode = SolutionMode.Regular)
            => Solve(document, mode, model: null, frame: null);

        public IO<SolutionReport> Solve(RhinoDoc model, SolutionMode mode = SolutionMode.Regular)
            => Solve(document, mode, model, frame: null, refresh: true);
    }

    public static IO<SolvedComponent> Solve<TMarker>(Seq<ITree> inputs, RhinoDoc? model = null) where TMarker : IDefined<ObjectDefinition>
        => from document in Scopes.Acquired(IO.lift(static () => Document.NewInertDocument()).OnMainThread, GrasshopperSource.Close)
           from component in IO.lift(static () => Hosting.Create<TMarker, Component>()).OnMainThread
           from placed in IO.lift(() =>
               from added in Fault.Unless(document.Objects.Add(component), RhinoReason.Declined, typeof(TMarker))
               from fitted in Fault.Unless(inputs.Count <= component.Parameters.InputCount, RhinoReason.OutOfRange, (typeof(TMarker), inputs.Count))
               from plugged in toSeq(inputs.Index()).Filter(static row => row.Item.PathCount > 0).Traverse(row => {
                   GenericParameter source = new() { PersistentDataWeak = row.Item };
                   return Fault.Unless(document.Objects.Add(source) && Connections.Connect(source, component.Parameters.Input(row.Index)),
                       RhinoReason.Declined, (typeof(TMarker), row.Index));
               }).As()
               select unit).OnMainThread
           from report in Solve(document, SolutionMode.Headless, model, frame: null)
           select new SolvedComponent(component, report);

    internal static bool TryContext(Solution solution, out (RhinoDoc? Model, AnimationFrame? Frame) context)
        => s_context.TryGetValue(solution.Token, out context);

    internal static SolutionReport Report(Solution solution)
        => new(solution.Id, solution.Phase, solution.Age.ToDuration(), toSeq(
            from owner in solution.Document.Objects.Forwards
            from member in owner.EntireFamily
            let state = member.State
            where state is not null && state.RelevantId <= solution.Id
            from message in MessagesAt(state)
            select (Object: owner, Message: message)).Strict());

    private static IEnumerable<Message> MessagesAt(ObjectSolutionState state)
        => state.Phase switch {
            Grasshopper2.Doc.Phase.Completed => NativeMessages(state.Data.Messages),
            Grasshopper2.Doc.Phase.Faulted => NativeMessages(Messages.FromException(state.FaultException)),
            Grasshopper2.Doc.Phase.Cancelled => [Message.Error(state.Phase.ToString(), state.ProcessId.ToString())],
            _ => [],
        };

    private static IEnumerable<Message> NativeMessages(Messages messages)
        => Enumerable.Range(0, messages.Count).Select(index => messages[index]);

    internal static IO<SolutionReport> Solve(Document document, SolutionMode mode, RhinoDoc? model, AnimationFrame? frame, bool refresh = false)
        => (from valid in IO.lift(() => Conversions.Known(mode))
            from ready in IO.lift(() => Fault.Unless(document.State is not (DocumentState.Closed or DocumentState.Closing), RhinoReason.Unavailable, document.Identity))
            from expired in when(refresh, IO.lift(document.Objects.ExpireAll).OnMainThread).As()
            from caller in cancelToken
            from source in use(() => CancellationTokenSource.CreateLinkedTokenSource(caller))
            let token = source.Token
            from bound in when(model is not null || frame is not null || valid is SolutionMode.Headless, Scopes.Acquired(
                IO.lift(() => Fault.Unless(s_context.TryAdd(token, (model, frame)), RhinoReason.Taken, document.Identity)).Map(_ => token),
                static key => IO.lift(() => ignore(s_context.TryRemove(key, out _)))).Map(unit)).As()
            from faults in IO.lift(static () => new ConcurrentQueue<Error>())
            from watched in HostEvent.Of<SolutionExceptionEventArgs>(handler => document.Solution.SolutionFaulted += handler, handler => document.Solution.SolutionFaulted -= handler)
                .Choose(args => Conversions.Present(args.Solution.Token == token, Error.New(args.Exception)))
                .Subscribe(faults.Enqueue)
            from captured in IO.lift(static () => Atom(Option<SolutionReport>.None))
            from watching in Stopped(document).Choose(args => Conversions.Present(args.Solution.Token == token, args.Solution))
                .Subscribe(solution => {
                    SolutionReport report = Report(solution);
                    ignore(captured.Swap(_ => Some(report)));
                })
            from started in IO.liftAsync(() => document.Solution.Start(source, valid))
                .Map(static solution => Optional(solution))
                | @catch(static error => error.IsCancellation || error.Is(Errors.Cancelled), static _ => IO.pure(Option<Solution>.None))
            from stopped in IO.lift(Error () => caller.IsCancellationRequested ? Errors.Cancelled
                : Fault.Of(SolutionServer.EnableSolutions ? RhinoReason.Taken : RhinoReason.Declined, (document.Identity, valid)))
            from report in IO.lift(Reported(started, captured.Value, [.. faults], stopped, caller.IsCancellationRequested, token))
            select report).Bracket();

    private static Fin<SolutionReport> Reported(
        Option<Solution> solution, Option<SolutionReport> captured, Seq<Error> errors, Error stopped, bool cancelled, CancellationToken token) {
        Error Combined(Error error) => errors.IsEmpty ? error : Error.Many(errors.Add(error));

        return solution.Match(
            Some: solved => solved switch {
                _ when solved.Token != token => Fault.Of(RhinoReason.Taken, solved.Id),
                _ when cancelled => Errors.Cancelled,
                { Phase: SolutionPhase.Cancelled } when errors.IsEmpty => solved.Document.Solution.State.RelevantId == solved.Id ? Errors.Cancelled : stopped,
                _ when captured.IsNone && solved.Document.Solution.State.RelevantId > solved.Id => Combined(Fault.Of(RhinoReason.Taken, solved.Id)),
                { Phase: SolutionPhase.Completed } when errors.IsEmpty => captured.IfNone(() => Report(solved)),
                _ => captured.IfNone(() => Report(solved)).Valid().Match<Fin<SolutionReport>>(Succ: _ => Error.Many(errors), Fail: error => Combined(error)),
            },
            None: () => Combined(stopped));
    }

    // --- [EVALUATION]

    extension(Document document) {
        public IO<(Map<string, ITree> Outputs, SolutionReport Report)> Evaluate(Map<string, ITree> inputs, RhinoDoc? model = null)
            => document.WithEvaluation(evaluation => evaluation.Evaluate(inputs, model));

        public IO<T> WithEvaluation<T>(Func<DocumentEvaluation, IO<T>> evaluate) {
            static Fin<Seq<(string Name, IParameter Parameter)>> Ports(IDocumentObject?[] members, Func<int, IParameter> parameter)
                => Conversions.Unique(toSeq(members.Index())
                    .Choose(slot => Optional(slot.Item).Map(member => (Name: member.UserName, Parameter: parameter(slot.Index))))
                    .Strict(), static port => port.Name, StringComparer.Ordinal);

            return (from inner in Snapshot(document)
                    from host in Scopes.Acquired(IO.lift(static () => Document.NewInertDocument()).OnMainThread, GrasshopperSource.Close)
                    from cluster in IO.lift(() => new Cluster { InnerDocument = inner, RelayMessages = false })
                        .Bind(placed => DocumentEdit.Added(host, placed)).OnMainThread
                    from evaluation in IO.lift(() => {
                        cluster.EnsureMaps(out Listen[] listens, out Shout[] shouts);
                        return (Ports(listens, cluster.Parameters.Input), Ports(shouts, cluster.Parameters.Output))
                            .Apply((inlets, outlets) => new DocumentEvaluation(host, inner, inlets.ToFrozenDictionary(static row => row.Name,
                                static row => (row.Parameter, Fallback: row.Parameter.PersistentDataWeak ?? Garden.ITreeEmpty()), StringComparer.Ordinal), outlets)).As();
                    }).OnMainThread
                    from result in evaluate(evaluation)
                    select result)
                .Bracket();
        }
    }

    internal static IO<Document> Snapshot(Document document)
        => Scopes.Acquired(IO.lift(() => {
            GrasshopperIO.DataBase.Node node = GrasshopperIO.DataBase.Node.Create(nameof(Document));
            document.Store(node, FileContents.Small | FileContents.Projection);
            Document copy = new(node);
            copy.Display.Enabled = false;
            return copy;
        }).OnMainThread,
            GrasshopperSource.Close);

    // --- [EVENTS]

    extension(Document document) {
        public HostEvent<SolutionId> Started()
            => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStarted += handler, handler => document.Solution.SolutionStarted -= handler)
                .Choose(static args => Some(args.Solution.Id));

        public HostEvent<SolutionReport> Finished()
            => Stopped(document).Choose(static args => Some(Report(args.Solution)));

        public HostEvent<SolutionReport> Completed()
            => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionCompleted += handler, handler => document.Solution.SolutionCompleted -= handler)
                .Choose(static args => Some(Report(args.Solution)));

        public HostEvent<(SolutionId Id, Error Error)> Faulted()
            => HostEvent.Of<SolutionExceptionEventArgs>(handler => document.Solution.SolutionFaulted += handler, handler => document.Solution.SolutionFaulted -= handler)
                .Choose(static args => Some((args.Solution.Id, Error.New(args.Exception))));
    }

    internal static HostEvent<SolutionEventArgs> Stopped(Document document)
        => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler);
}
