using System.Collections.Concurrent;
using System.Collections.Generic;
using Grasshopper2.Animation;
using Grasshopper2.Components;
using Grasshopper2.Components.Standard;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Parameters.Standard;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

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
    public Fin<Tree<T>> Output<T>(int index = 0, CancellationToken cancellationToken = default) where T : notnull
        => Conversions.Within(index, Component.Parameters.OutputCount).Bind(_ => Component.Parameters.Output(index).Solved<T>(cancellationToken));
}

public sealed record OutputDifference(Option<ITree> Before, Option<ITree> After, Seq<Site> Sites) {
    internal static OutputDifference Between(ITree? before, ITree? after) {
        ITree left = before ?? Garden.ITreeEmpty();
        ITree right = after ?? Garden.ITreeEmpty();
        return new(Optional(before), Optional(after), toSeq(left.Paths.Forwards.Union(right.Paths.Forwards)).Bind(path => {
            ITwig first = At(left);
            ITwig last = At(right);
            return toSeq(Enumerable.Range(0, int.Max(first.LeafCount, last.LeafCount)))
                .Filter(index => index >= first.LeafCount || index >= last.LeafCount || !IterationInputs.Same(first[index], last[index]))
                .Map(index => new Site(path, index));

            ITwig At(ITree tree) => tree.Paths.Index(path) is >= 0 and var index ? tree.Twigs[index] : Garden.ITwigEmpty();
        }).Strict());
    }

    internal bool Changed => !Sites.IsEmpty || Before.Map(static tree => (tree.Type, tree.Paths)) != After.Map(static tree => (tree.Type, tree.Paths));
}

internal readonly record struct ModelContext(uint Serial, LengthUnit Units, double Absolute, double Relative, double Angle) {
    internal static ModelContext Of(RhinoDoc model)
        => new(model.RuntimeSerialNumber, model.ModelUnits, model.ModelAbsoluteTolerance, model.ModelRelativeTolerance, model.ModelAngleToleranceRadians);
}

public sealed class DocumentEvaluation {
    private readonly Document _host;
    private readonly Document _inner;
    private readonly FrozenDictionary<string, (IParameter Parameter, ITree Fallback)> _inputs;
    private readonly Seq<(string Name, IParameter Parameter)> _outputs;
    private Option<ModelContext> _context;

    internal DocumentEvaluation(
        Document host,
        Document inner,
        FrozenDictionary<string, (IParameter Parameter, ITree Fallback)> inputs,
        Seq<(string Name, IParameter Parameter)> outputs)
        => (_host, _inner, _inputs, _outputs) = (host, inner, inputs, outputs);

    public Seq<string> Inputs => toSeq(_inputs.Keys).Strict();
    public Seq<string> Outputs => _outputs.Map(static output => output.Name).Strict();

    public IO<Map<string, OutputDifference>> Compare(DocumentEvaluation other, Map<string, ITree> inputs, RhinoDoc? model = null)
        => from supplied in Known(toHashSet(Inputs + other.Inputs).SymmetricExcept(inputs.Keys).ToSeq().Head)
           from before in Solve(inputs, model)
           from after in other.Solve(inputs, model)
           select before.Outputs.Union(after.Outputs,
               static (_, first) => OutputDifference.Between(first, after: null),
               static (_, last) => OutputDifference.Between(before: null, last),
               static (_, first, last) => OutputDifference.Between(first, last)).Filter(static difference => difference.Changed);

    public IO<(Map<string, ITree> Outputs, SolutionReport Report)> Evaluate(Map<string, ITree> values, RhinoDoc? model = null)
        => Known(toSeq(values.Keys).Find(name => !_inputs.ContainsKey(name))) >> Solve(values, model);

    private static IO<Unit> Known(Option<string> unknown)
        => unknown.Match(Some: static name => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, name)), None: static () => unitIO);

    private IO<(Map<string, ITree> Outputs, SolutionReport Report)> Solve(Map<string, ITree> values, RhinoDoc? model)
        => _host.Exclusively(
            from assigned in IO.lift(() => toSeq(_inputs)
                .Map(row => (row.Value.Parameter, Tree: values.Find(row.Key).IfNone(row.Value.Fallback)))
                .Filter(static row => !ReferenceEquals(row.Parameter.PersistentDataWeak, row.Tree))
                .Iter(static row => {
                    row.Parameter.PersistentDataWeak = row.Tree;
                    row.Parameter.Expire();
                })).OnMainThread
            from context in IO.lift(() => Optional(model).Map(ModelContext.Of)).OnMainThread
            from refreshed in when(context != _context, IO.lift(() => {
                _inner.Objects.ExpireAll();
                _host.Objects.ExpireAll();
                _context = context;
            }).OnMainThread).As()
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
    private sealed class SolutionPause {
        private readonly Lock _gate = new();
        private (int Depth, bool Prior, Seq<Document> Documents) _state;

        internal bool CanSchedule(Document document) {
            lock (_gate) {
                _state = _state.Depth is 0 || _state.Documents.Exists(held => ReferenceEquals(held, document))
                    ? _state : _state with { Documents = _state.Documents.Add(document) };
                return _state.Depth is 0 && SolutionServer.EnableSolutions;
            }
        }

        internal Seq<Document> Acquire(Seq<Document> documents) {
            Seq<Document> tracked = documents.Distinct().Strict();
            lock (_gate) {
                _state = _state.Depth is 0
                    ? (1, SolutionServer.EnableSolutions, tracked)
                    : (_state.Depth + 1, _state.Prior, _state.Documents + tracked);
                return Enabled(value: false).Return(tracked);
            }
        }

        internal Seq<Document> Release() {
            lock (_gate) {
                (int depth, bool prior, Seq<Document> held) = _state;
                _state = depth > 1 ? _state with { Depth = depth - 1 } : default;
                return depth > 1 ? [] : Enabled(prior).Return(prior ? held.Distinct().Strict() : []);
            }
        }

        private static Unit Enabled(bool value)
            => Try.lift(() => SolutionServer.EnableSolutions = value).Run().Map(static _ => unit).IfFail(static error => Session.Failed(error));
    }

    private static readonly SolutionPause s_pause = new();
    private static readonly ConcurrentDictionary<CancellationToken, (RhinoDoc? Model, AnimationFrame? Frame)> s_context = new();

    public static HostEvent<bool> EnabledChanged { get; } = HostEvent
        .Of(static handler => SolutionServer.EnabledChanged += handler, static handler => SolutionServer.EnabledChanged -= handler)
        .Choose(static _ => Some(SolutionServer.EnableSolutions));

    // --- [SCHEDULING]

    internal static void Schedule(Document? document) => Scheduled(document).Iter(static doc => _ = doc.Solution.Start());

    public static void Schedule(IDocumentObject root)
        => Scheduled(root.Document).Match(Some: document => document.Solution.DelayedExpire(root), None: () => {
            root.Expire();
            Schedule(root.Document);
        });

    private static Option<Document> Scheduled(Document? document)
        => Optional(document).Filter(static doc => doc.State is DocumentState.Active && s_pause.CanSchedule(doc));

    public static IO<T> Paused<T>(Seq<Document> documents, IO<T> body)
        => (from tracked in Scopes.Acquired(IO.lift(() => s_pause.Acquire(documents)),
                static _ => IO.lift(s_pause.Release).Bind(static held => held.Map(static document => IO.lift(() => Schedule(document))).RunEvery()))
            from stopped in IO.lift(() => tracked.Iter(static document => document.Solution.Stop()))
            from value in body
            select value).Bracket();

    // --- [HOST_VALUES]

    extension(Solution solution) {
        public RhinoDoc? Model => s_context.GetValueOrDefault(solution.Token).Model;
        public AnimationFrame? Frame => s_context.GetValueOrDefault(solution.Token).Frame;
    }

    // --- [DOCUMENTS]

    extension(Document document) {

        // --- [SOLVING]

        public IO<SolutionReport> Solve(SolutionMode mode = SolutionMode.Regular)
            => Solve(document, mode, model: null, frame: null);

        public IO<SolutionReport> Solve(RhinoDoc model, SolutionMode mode = SolutionMode.Regular)
            => Solve(document, mode, model, frame: null, refresh: true);

        public IO<(Map<string, ITree> Outputs, SolutionReport Report)> Evaluate(Map<string, ITree> inputs, RhinoDoc? model = null)
            => document.WithEvaluation(evaluation => evaluation.Evaluate(inputs, model));

        public IO<T> WithEvaluation<T>(Func<DocumentEvaluation, IO<T>> evaluate) {
            static Fin<Seq<(string Name, IParameter Parameter)>> Ports(IDocumentObject?[] members, Func<int, IParameter> parameter)
                => Conversions.Unique(toSeq(members.Index())
                    .Choose(slot => Optional(slot.Item).Map(member => (Name: member.UserName, Parameter: parameter(slot.Index))))
                    .Strict(), static port => port.Name, StringComparer.Ordinal);

            return (from inner in DefinitionFiles.Snapshot(document)
                    from host in Scopes.Acquired(IO.lift(static () => Document.NewInertDocument()).OnMainThread, DefinitionFiles.Close)
                    from cluster in IO.lift(() => DocumentEdit.Added(host, new Cluster { InnerDocument = inner, RelayMessages = false })).OnMainThread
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

        // --- [ANIMATION]

        public IO<AnimationReport> Capture(Animation animation, IProgress<AnimationProgressEventArgs>? progress = null,
            bool resume = false)
            => document.Exclusively(from caller in cancelToken
                                    from live in IO.lift(() => Fault.Unless(!caller.IsCancellationRequested, RhinoReason.Declined, document.Identity))
                                    from setup in IO.lift(() => {
                                        Animation authored = GrasshopperIO.IO.Duplicate(animation);
                                        _ = authored.CaptureCanvas && authored.EnsureCanvasRegion(document);
                                        Option<RhinoView> view = authored.CaptureViewport ? Optional(AnimationServer.FindView(authored.ViewportName)) : None;
                                        return from free in Fault.Unless(!document.Animations.IsRunning, RhinoReason.Taken, document.Identity)
                                               from output in Fault.Unless(authored.CaptureViewport || authored.CaptureCanvas, RhinoReason.Invalid, authored.Id)
                                               from tracks in Fault.Unless(authored.ResolveTracks(document).Length > 0, RhinoReason.Missing, authored.Id)
                                               from canvas in Fault.Unless(!authored.CaptureCanvas || AnimationServer.ResolveCanvas(document) is not null,
                                                   RhinoReason.Unavailable, document.Identity)
                                               from target in Fault.Unless(!authored.CaptureViewport || view.IsSome, RhinoReason.Missing, authored.ViewportName)
                                               from verified in Fault.Unless(!resume || AnimationManifest.Read(authored.ResolvedFolder)?.Matches(authored) is true,
                                                   RhinoReason.Mismatched, authored.ResolvedFolder)
                                               select (Authored: authored,
                                                   Model: view.Bind(static found => Conversions.Serial(found.Document)),
                                                   View: view.Map(static found => found.RuntimeSerialNumber));
                                    }).OnMainThread
                                    let server = document.Animations
                                    let authored = setup.Authored
                                    from stop in use(() => CancellationTokenSource.CreateLinkedTokenSource(caller))
                                    from watched in (ViewportPreview.Unavailable(document, setup.View, authored.CaptureCanvas)
                                        + setup.Model.Match(Some: model => DocumentEvents.Activated.Choose(args => Conversions.Present(args.DocumentSerialNumber != model, unit))
                                            + DocumentEvents.Closing.Marks().Choose(serial => Conversions.Present(serial == model, unit)), None: HostEvent.Empty<Unit>))
                                        .Subscribe(_ => stop.Cancel())
                                    from progressWatch in Optional(progress).Traverse(sink =>
                                        HostEvent.Of<AnimationProgressEventArgs>(handler => server.Progress += handler, handler => server.Progress -= handler)
                                            .Choose(args => Conversions.Present(ReferenceEquals(args.Animation, authored), args))
                                            .Subscribe(sink.Report)).As()
                                    from report in (
                                        from started in IO.lift(() => {
                                            stop.Token.ThrowIfCancellationRequested();
                                            return server.Run(authored, resume);
                                        }).OnMainThread
                                        from registration in use(() => stop.Token.UnsafeRegister(_ => Optional(server.Running)
                                            .Filter(running => ReferenceEquals(running, authored)).Iter(_ => server.Cancel()), state: null))
                                        from finished in IO.liftAsync(() => started)
                                        select finished).Bracket().Ensuring(IO.lift(() => Animations.RestoreNative(authored)).OnMainThread).Uninterrupted
                                    select report);

        public IO<T> Animate<T>(Animation animation, Func<AnimationEvaluation, IO<T>> use, RhinoDoc? model = null, Seq<AnimationKey> keys = default, bool live = false)
            => IO.lift(() => GrasshopperIO.IO.Duplicate(animation)).OnMainThread.Bind(authored => live
                ? document.Exclusively(IO.lift(() => Fault.Unless(!document.Animations.IsRunning, RhinoReason.Taken, document.Identity)
                    .Map(_ => {
                        document.Solution.Stop();
                        return AnimationServer.HaltTimers(document);
                    })).OnMainThread.Using(
                        _ => OpenEvaluation(document, authored, SolutionMode.Regular, use, model, keys),
                        static timers => IO.lift(() => AnimationServer.RestoreTimers(timers)).OnMainThread))
                : DefinitionFiles.Snapshot(document).Bind(graph => OpenEvaluation(graph, authored, SolutionMode.Headless, use, model, keys)).Bracket());

        // --- [PREVIEW]

        public IO<Option<BoundingBox>> PreviewBounds(RhinoDoc model, Guid viewport, bool selectedOnly = false)
            => IO.lift(() => Fault.Unless(ViewportPreview.Visible(document, model), RhinoReason.Unavailable, viewport)).OnMainThread
                >> ViewportPreview.BoundsOf(document, model, viewport, selectedOnly).Map(Conversions.Present);

        public IO<Seq<Guid>> FramePreview(RhinoDoc model, ViewportSet targets, bool selectedOnly = false)
            => IO.lift(() => Fault.Unless(ViewportPreview.Visible(document, model), RhinoReason.Unavailable, document.Identity)).OnMainThread
                >> Viewports.Edit(model, targets, viewport =>
                    from space in IO.lift(() => Fault.Unless(Viewports.SpaceIn(Some(viewport.Viewport)).Equals(Space.Model), RhinoReason.Unsupported, viewport.Id))
                    from box in ViewportPreview.BoundsOf(document, model, viewport.Id, selectedOnly)
                    from valid in IO.lift(Fault.Unless(box.IsValid, RhinoReason.Nothing, viewport.Id))
                    from framed in box.Diagonal.IsTiny()
                        ? IO.lift(() => viewport.Viewport.SetCameraTarget(box.Center, updateCameraLocation: true))
                        : Calls.Accepted(() => viewport.Viewport.ZoomBoundingBox(box))
                    select unit, new Redraw.AllViews(Deferred: true));

        public IO<ViewportRef> Present(SolutionReport solution, RhinoDoc model, ViewportTarget target, TimeProvider clock, NodaTime.Duration timeout)
            => from valid in IO.lift(() => Fault.Unless(timeout > NodaTime.Duration.Zero, RhinoReason.OutOfRange, timeout))
               from accepted in IO.lift(solution.Valid())
               from view in Viewports.Resolve(model, target)
               from drawn in ViewportPreview.Drawn(clock, document, accepted.Id, model, view, timeout.ToTimeSpan())
               select view;

        // --- [EVENTS]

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

    // --- [SOLVING]

    public static IO<SolvedComponent> Solve<TMarker>(Seq<ITree> inputs, RhinoDoc? model = null) where TMarker : IDefined<ObjectDefinition> {
        return from document in Scopes.Acquired(IO.lift(static () => Document.NewInertDocument()).OnMainThread, DefinitionFiles.Close)
               from component in IO.lift(static () => Hosting.Create<TMarker, Component>()).OnMainThread
               from placed in IO.lift(() => Place(document, component)).OnMainThread
               from report in Solve(document, SolutionMode.Headless, model, frame: null)
               select new SolvedComponent(component, report);

        Fin<Unit> Place(Document document, Component component)
            => from added in Fault.Unless(document.Objects.Add(component), RhinoReason.Declined, typeof(TMarker))
               from fitted in Fault.Unless(inputs.Count <= component.Parameters.InputCount, RhinoReason.OutOfRange, (typeof(TMarker), inputs.Count))
               from plugged in toSeq(inputs.Index()).Filter(static row => row.Item.PathCount > 0).Traverse(row => {
                   GenericParameter source = new() { PersistentDataWeak = row.Item };
                   return Fault.Unless(document.Objects.Add(source) && Connections.Connect(source, component.Parameters.Input(row.Index)),
                       RhinoReason.Declined, (typeof(TMarker), row.Index));
               }).As()
               select unit;
    }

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

    internal static HostEvent<SolutionEventArgs> Stopped(Document document)
        => HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler);

    // --- [EVALUATION]

    private static IO<T> OpenEvaluation<T>(Document graph, Animation authored, SolutionMode mode, Func<AnimationEvaluation, IO<T>> use, RhinoDoc? model, Seq<AnimationKey> keys)
        => (from needsSolve in IO.lift(() => authored.Bindings.Any(binding => binding.Enabled
                && graph.Objects.Find(binding.ObjectId) is IAnimatableObject { CanAnimate: false })).OnMainThread
            from primed in when(needsSolve, Solve(graph, mode, model, frame: null).Map(unit)).As()
            from evaluation in Scopes.Serialized(serialize => IO.lift(() => AnimationEvaluation.Open(graph, authored, keys, model, mode, serialize)).OnMainThread
                .Map(open => (open, open.Restore)))
            from result in use(evaluation)
            select result).Bracket();
}
