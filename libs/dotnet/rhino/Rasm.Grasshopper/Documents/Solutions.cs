using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using Grasshopper2.Components.Standard;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SolutionReport(SolutionId Id, SolutionPhase Phase, NodaTime.Duration Age, Seq<(IDocumentObject Object, Message Message)> Messages) {
    public Fin<SolutionReport> Valid {
        get {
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

    internal static SolutionReport Of(Solution solution)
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
            Grasshopper2.Doc.Phase.Faulted => NativeMessages(Grasshopper2.Doc.Messages.FromException(state.FaultException, null)),
            Grasshopper2.Doc.Phase.Cancelled => [Message.Error(state.Phase.ToString(), state.ProcessId.ToString())],
            _ => [],
        };

    private static IEnumerable<Message> NativeMessages(Messages messages)
        => Enumerable.Range(0, messages.Count).Select(index => messages[index]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Solutions {
    private static readonly Lock s_gate = new();
    private static (int Depth, bool Prior, Seq<Document> Documents) s_pause;
    private static readonly ConcurrentDictionary<CancellationToken, (RhinoDoc? Model, AnimationFrame? Frame)> s_context = new();

    /// <summary>Read the Rhino model supplied to this SDK solve, including from within a nested cluster.</summary>
    public static RhinoDoc? Model(Solution solution) => s_context.GetValueOrDefault(solution.Token).Model;

    public static AnimationFrame? Frame(Solution solution) => s_context.GetValueOrDefault(solution.Token).Frame;

    internal static bool TryContext(Solution solution, out (RhinoDoc? Model, AnimationFrame? Frame) context)
        => s_context.TryGetValue(solution.Token, out context);

    internal static void Schedule(Document? document)
        => Optional(document).Filter(static doc => doc.State is DocumentState.Active && !Deferred(doc) && SolutionServer.EnableSolutions)
            .Iter(static doc => _ = doc.Solution.Start());

    public static void Schedule(IDocumentObject root) {
        Document? document = root.Document;
        if (document is { State: DocumentState.Active } && SolutionServer.EnableSolutions) {
            document.Solution.DelayedExpire(root);
            _ = Deferred(document);
            return;
        }

        root.Expire();
        Schedule(document);
    }

    private static bool Deferred(Document document) {
        lock (s_gate) {
            if (s_pause.Depth is 0) return false;
            if (!s_pause.Documents.Contains(document)) s_pause.Documents = s_pause.Documents.Add(document);
            return true;
        }
    }

    public static IO<SolutionReport> Solve(Document document, SolutionMode mode = SolutionMode.Regular)
        => Solve(document, mode, model: null, frame: null);

    public static IO<SolutionReport> Solve(Document document, RhinoDoc model, SolutionMode mode = SolutionMode.Regular)
        => Solve(document, mode, model, frame: null, refresh: true);

    internal static IO<SolutionReport> Solve(Document document, SolutionMode mode, RhinoDoc? model, AnimationFrame? frame, bool refresh = false)
        => (from ready in IO.lift(() => Fault.Unless(document.State is not (DocumentState.Closed or DocumentState.Closing), RhinoReason.Unavailable, document.Identity))
            from expired in when(refresh, IO.lift(document.Objects.ExpireAll).OnMainThread).As()
            from caller in cancelToken
            from source in use(() => CancellationTokenSource.CreateLinkedTokenSource(caller))
            let token = source.Token
            from bound in when(model is not null || frame is not null || mode is SolutionMode.Headless, Scopes.Acquired(
                IO.lift(() => Fault.Unless(s_context.TryAdd(token, (model, frame)), RhinoReason.Taken, document.Identity)).Map(_ => token),
                static key => IO.lift(() => ignore(s_context.TryRemove(key, out _))))).As()
            from faults in IO.lift(static () => new ConcurrentQueue<Error>())
            from watched in HostEvent.Of<SolutionExceptionEventArgs>(handler => document.Solution.SolutionFaulted += handler, handler => document.Solution.SolutionFaulted -= handler)
                .Choose(args => Conversions.Present(args.Solution.Token == token, Error.New(args.Exception)))
                .Subscribe(faults.Enqueue)
            from captured in IO.lift(static () => new StrongBox<SolutionReport?>())
            from watching in Stopped(document).Choose(args => Conversions.Present(args.Solution.Token == token, args.Solution))
                .Subscribe(solution => Volatile.Write(ref captured.Value, SolutionReport.Of(solution)))
            from started in IO.liftAsync(() => document.Solution.Start(source, mode))
                .Map(static solution => Optional(solution))
                | @catch(static error => error.IsCancellation || error.Is(Errors.Cancelled), static _ => IO.pure(Option<Solution>.None))
            from stopped in IO.lift(Error () => caller.IsCancellationRequested ? Errors.Cancelled
                : Fault.Of(SolutionServer.EnableSolutions ? RhinoReason.Taken : RhinoReason.Declined, (document.Identity, mode)))
            from report in IO.lift(Reported(started.ValueUnsafe(), Volatile.Read(ref captured.Value), [.. faults], stopped, caller.IsCancellationRequested, token))
            select report).Bracket();

    private static Fin<SolutionReport> Reported(Solution? solution, SolutionReport? captured, Seq<Error> errors, Error stopped, bool cancelled, CancellationToken token) {
        Error Combined(Error error) => errors.IsEmpty ? error : Error.Many(errors.Add(error));

        return solution switch {
            null => Combined(stopped),
            _ when solution.Token != token => Fault.Of(RhinoReason.Taken, solution.Id),
            _ when cancelled => Errors.Cancelled,
            { Phase: SolutionPhase.Cancelled } when errors.IsEmpty => solution.Document.Solution.State.RelevantId == solution.Id ? Errors.Cancelled : stopped,
            _ when captured is null && solution.Document.Solution.State.RelevantId > solution.Id => Combined(Fault.Of(RhinoReason.Taken, solution.Id)),
            { Phase: SolutionPhase.Completed } when errors.IsEmpty => captured ?? SolutionReport.Of(solution),
            _ => (captured ?? SolutionReport.Of(solution)).Valid.Match<Fin<SolutionReport>>(Succ: _ => Error.Many(errors), Fail: error => Combined(error)),
        };
    }

    public static IO<(Map<string, ITree> Outputs, SolutionReport Report)> Evaluate(Document document, Map<string, ITree> inputs, RhinoDoc? model = null)
        => WithBoundary(document, boundary => boundary.Evaluate(inputs, model));

    /// <summary>Evaluate a series of complete input sets using one isolated graph and await the consumer before solving the next set.</summary>
    public static IO<Unit> EvaluateMany(Document document, IEnumerable<Map<string, ITree>> inputs,
        Func<int, Map<string, ITree>, SolutionReport, IO<Unit>> consume, RhinoDoc? model = null)
        => WithBoundary(document, boundary => use(inputs.GetEnumerator).Bind(rows => Monad.recur(0, index =>
            from next in IO.lift(rows.MoveNext)
            from result in next ? boundary.Evaluate(rows.Current, model)
                .Bind(frame => consume(index, frame.Outputs, frame.Report))
                .Map(_ => Next.Loop<int, Unit>(index + 1)) : IO.pure(Next.Done<int, Unit>(unit))
            select result).As()).Bracket());

    private static IO<T> WithBoundary<T>(Document document, Func<EvaluationBoundary, IO<T>> evaluate) {
        static Fin<Seq<(string Name, IParameter Parameter)>> Ports(IDocumentObject?[] members, Func<int, IParameter> parameter)
            => Conversions.Unique(toSeq(members.Index())
                .Choose(slot => Optional(slot.Item).Map(member => (Name: member.UserName, Parameter: parameter(slot.Index))))
                .Strict(), static port => port.Name, StringComparer.Ordinal);

        return (from inner in Snapshot(document)
                from host in Scopes.Acquired(IO.lift(static () => Document.NewInertDocument()).OnMainThread, static held => IO.lift(held.Close).OnMainThread)
                from cluster in IO.lift(() => new Cluster { InnerDocument = inner, RelayMessages = false })
                    .Bind(placed => DocumentEdit.Added(host, placed)).OnMainThread
                from boundary in IO.lift(() => {
                    cluster.EnsureMaps(out Listen[] listens, out Shout[] shouts);
                    return (Ports(listens, cluster.Parameters.Input), Ports(shouts, cluster.Parameters.Output))
                        .Apply((inlets, outlets) => new EvaluationBoundary(host, inner, inlets.ToFrozenDictionary(static row => row.Name,
                            static row => (row.Parameter, Fallback: row.Parameter.PersistentDataWeak ?? Garden.ITreeEmpty()), StringComparer.Ordinal), outlets)).As();
                }).OnMainThread
                from result in evaluate(boundary)
                select result)
            .Bracket();
    }

    private sealed record EvaluationBoundary(Document Host, Document Inner, FrozenDictionary<string, (IParameter Parameter, ITree Fallback)> Inputs,
        Seq<(string Name, IParameter Parameter)> Outputs) {
        internal IO<(Map<string, ITree> Outputs, SolutionReport Report)> Evaluate(Map<string, ITree> values, RhinoDoc? model)
            => from assigned in IO.lift(() => {
                Option<string> missing = values.ToSeq().Map(static row => row.Key).Find(name => !Inputs.ContainsKey(name));
                return Fault.Unless(missing.IsNone, RhinoReason.Missing, missing).Map(_ => toSeq(Inputs).Iter(row => {
                    (IParameter parameter, ITree fallback) = row.Value;
                    ITree tree = values.Find(row.Key).IfNone(fallback);
                    if (!ReferenceEquals(parameter.PersistentDataWeak, tree)) {
                        parameter.PersistentDataWeak = tree;
                        parameter.Expire();
                    }
                }));
            }).OnMainThread
               from report in Solve(Host, SolutionMode.Headless, model, frame: null)
               from evaluated in IO.lift(() => Read(report))
               select evaluated;

        private Fin<(Map<string, ITree> Outputs, SolutionReport Report)> Read(SolutionReport report) {
            SolutionId revision = report.Id;
            ServerState inner = Inner.Solution.State;
            return from ready in Fault.Unless(Host.Solution.State.RelevantId == revision, RhinoReason.Taken, revision)
                   from outer in report.Valid
                   from solved in Conversions.Present(inner is { MostRecentlyCompleted.Phase: SolutionPhase.Completed, CurrentlyRunning: null }, inner.MostRecentlyCompleted)
                       .ToFin(Fault.Of(RhinoReason.Unfinished, (revision, inner.RelevantId, inner.Phase)))
                   let inside = SolutionReport.Of(solved)
                   from accepted in (outer with { Messages = (outer.Messages + inside.Messages).Strict() }).Valid
                   from rows in Outputs.Traverse(output => output.Parameter.State switch {
                       { Phase: Phase.Completed, CurrentId: var id, Data: var data } when id <= revision && data.Tree() is { } tree
                           => Fin.Succ((output.Name, tree)),
                       _ => Fault.Of(RhinoReason.Unfinished, (revision, output.Name)),
                   }).As()
                   from current in Fault.Unless(Host.Solution.State.RelevantId == revision && Inner.Solution.State.RelevantId == inner.RelevantId,
                       RhinoReason.Taken, revision)
                   select (toMap(rows), accepted);
        }
    }

    internal static IO<Document> Snapshot(Document document)
        => Scopes.Acquired(IO.lift(() => {
            GrasshopperIO.DataBase.Node node = GrasshopperIO.DataBase.Node.Create(nameof(Document));
            document.Store(node, FileContents.Small | FileContents.Projection);
            return new Document(node);
        }).OnMainThread,
            static held => IO.lift(held.Close).OnMainThread);

    public static IO<T> Paused<T>(Seq<Document> documents, IO<T> body)
        => (from tracked in IO.lift(() => documents.Distinct().Strict())
            from paused in Scopes.Acquired(
                IO.lift(() => {
                    lock (s_gate) {
                        s_pause = s_pause.Depth is 0
                            ? (1, SolutionServer.EnableSolutions, tracked)
                            : (s_pause.Depth + 1, s_pause.Prior, s_pause.Documents + tracked);
                        return Enabled(value: false);
                    }
                }),
                static _ => IO.lift(static Seq<Document> () => {
                    lock (s_gate) {
                        if (--s_pause.Depth > 0) return [];
                        (bool prior, Seq<Document> documents) = (s_pause.Prior, s_pause.Documents);
                        s_pause = default;
                        _ = Enabled(prior);
                        return prior ? documents.Distinct().Strict() : [];
                    }
                }).Bind(static held => Calls.Each(held.Map(static document => IO.lift(() => Schedule(document)))).Map(unit)))
            from stopped in IO.lift(() => tracked.Iter(static document => document.Solution.Stop()))
            from value in body
            select value).Bracket();

    private static Unit Enabled(bool value)
        => Try.lift(() => SolutionServer.EnableSolutions = value).Run().Map(unit).IfFail(static error => Session.Failed(error));

    public static HostEvent<SolutionReport> Finished(Document document)
        => Stopped(document).Choose(static args => Some(SolutionReport.Of(args.Solution)));

    private static HostEvent<SolutionEventArgs> Stopped(Document document)
        => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler);
}
