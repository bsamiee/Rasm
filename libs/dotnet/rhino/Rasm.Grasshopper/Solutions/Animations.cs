using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Grasshopper2.Animation;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AnimationTimeline {
    public Guid Id { get; }
    public int FrameCount { get; }
    public double FrameRate { get; }
    public bool Cyclic { get; }

    private AnimationTimeline(Guid animation, int frameCount, double frameRate, bool cyclic)
        => (Id, FrameCount, FrameRate, Cyclic) = (animation, frameCount, frameRate, cyclic);

    public int ImageCount => Cyclic ? FrameCount - 1 : FrameCount;
    public NodaTime.Duration PlaybackDuration => NodaTime.Duration.FromSeconds(ImageCount / FrameRate);

    public static AnimationTimeline Of(Animation animation) => new(animation.Id, animation.FrameCount, animation.FrameRate, animation.Cyclic);

    public static Fin<AnimationTimeline> Create(Guid animation, int frameCount, double frameRate, bool cyclic = false)
        => from count in Fault.Unless(frameCount is >= Animation.MinimumFrameCount and <= Animation.MaximumFrameCount,
               RhinoReason.OutOfRange, frameCount)
           from rate in Fault.Unless(double.IsFinite(frameRate) && frameRate is >= Animation.MinimumFrameRate and <= Animation.MaximumFrameRate,
               RhinoReason.OutOfRange, frameRate)
           select new AnimationTimeline(animation, frameCount, frameRate, cyclic);

    public Fin<AnimationFrame> At(int index) => Conversions.Within(index, ImageCount).Map(_ => Sample(index));

    public Fin<AnimationFrame> At(NodaTime.Duration time)
        => Fault.Unless(time >= NodaTime.Duration.Zero && time < PlaybackDuration, RhinoReason.OutOfRange, time)
            .Map(_ => int.Min(ImageCount - 1, (int)double.Ceiling(time.TotalSeconds * FrameRate)))
            .Map(Sample).Map(frame => frame.Time <= time ? frame : Sample(frame.Index - 1));

    internal AnimationFrame Sample(int index) => new(this, index);
}

public sealed record AnimationFrame {
    public AnimationTimeline Timeline { get; }
    public Guid Animation => Timeline.Id;
    public int Index { get; }
    public int FrameCount => Timeline.FrameCount;
    public int ImageCount => Timeline.ImageCount;
    public double FrameRate => Timeline.FrameRate;
    public double Progress => Index / (FrameCount - 1d);
    public NodaTime.Duration Time => NodaTime.Duration.FromSeconds(Index / FrameRate);
    public NodaTime.Duration PlaybackDuration => Timeline.PlaybackDuration;

    internal AnimationFrame(AnimationTimeline timeline, int index) => (Timeline, Index) = (timeline, index);

    public Fin<CameraView> Camera(CameraTrack track) => track.At(Progress);
}

public sealed record AnimationKey(Guid ObjectId, int Index, IObjectState State);

internal sealed record NativePlayback(AnimationFrame Frame, Option<uint> Model);

public sealed class AnimationEvaluation {
    private sealed record Track(IAnimatableObject Animatable, IObjectState Original, ImmutableArray<int> Indices, ImmutableArray<IObjectState> States) {
        internal static Fin<Track> Open(Document graph, AnimationTimeline timeline, AnimationBinding binding, IEnumerable<AnimationKey> keys) {
            Seq<(int Index, IObjectState State)> explicitKeys = toSeq(keys.OrderBy(static key => key.Index).Select(static key => (key.Index, key.State))).Strict();
            return from target in Conversions.Required(binding.Resolve(graph), subject: binding.ObjectId)
                   from limits in Fault.Unless(explicitKeys.ForAll(key => key.Index >= 0 && key.Index < timeline.FrameCount && key.State is not null),
                       RhinoReason.OutOfRange, binding.ObjectId)
                   from distinct in Conversions.Unique(explicitKeys, static key => key.Index)
                   from track in Resolved(target, binding, timeline.FrameCount - 1, distinct)
                   from compatible in Fault.Unless(target is not IDeclaredHost || track.States.All(state => WidgetPose.Held(state).IsSome),
                       RhinoReason.Mismatched, binding.ObjectId)
                   select track;
        }

        private static Fin<Track> Resolved(IAnimatableObject target, AnimationBinding binding, int last,
            Seq<(int Index, IObjectState State)> explicitKeys) {
            IObjectState? rawOriginal = target.GetCurrentState(out IObjectState? low, out IObjectState? high);
            return from original in Conversions.Required(rawOriginal, subject: binding.ObjectId)
                   from leading in explicitKeys.Head.Exists(static key => key.Index is 0)
                       ? explicitKeys
                       : Conversions.Required(binding.Start ?? low, subject: binding.ObjectId).Map(start => (Index: 0, State: start).Cons(explicitKeys))
                   from ordered in leading.Last.Exists(key => key.Index == last)
                       ? leading
                       : Conversions.Required(binding.End ?? high, subject: binding.ObjectId).Map(end => leading.Add((last, end)))
                   select new Track(target, GrasshopperIO.IO.Duplicate(original),
                       [.. ordered.Map(static key => key.Index)],
                       [.. ordered.Map(static key => GrasshopperIO.IO.Duplicate(key.State))]);
        }

        internal void Apply(AnimationFrame frame) {
            int found = Indices.BinarySearch(frame.Index);
            int right = found >= 0 ? int.Clamp(found + 1, 1, Indices.Length - 1) : ~found;
            int left = right - 1;
            long index = frame.Index - Indices[left];
            long count = Indices[right] - Indices[left] + 1L;
            _ = Animatable is IDeclaredHost declared
                ? declared.Host.Posed(States[left], States[right], index, count, frame)
                : Animatable.Animate(States[left], States[right], index, count);
            _ = Optional(Animatable as IDocumentObject).Iter(static member => member.Expire());
        }

        internal void Restore() {
            _ = Animatable.Animate(Original, Original, 0L, 0L);
            _ = Optional(Animatable as IDocumentObject).Iter(static member => member.Expire());
        }
    }

    private readonly Document _graph;
    private readonly RhinoDoc? _model;
    private readonly SolutionMode _mode;
    private readonly Seq<Track> _tracks;
    private readonly Func<IO<Unit>, IO<Unit>> _serialize;
    private readonly Atom<(bool Applied, Option<AnimationFrame> LastPresented)> _state = Atom((Applied: false, LastPresented: Option<AnimationFrame>.None));

    public AnimationTimeline Timeline { get; }

    private AnimationEvaluation(Document graph, AnimationTimeline timeline, RhinoDoc? model, SolutionMode mode, Seq<Track> tracks, Func<IO<Unit>, IO<Unit>> serialize)
        => (_graph, Timeline, _model, _mode, _tracks, _serialize) = (graph, timeline, model, mode, tracks, serialize);

    public Option<AnimationFrame> LastPresented => _state.Value.LastPresented;

    internal static Fin<AnimationEvaluation> Open(Document graph, Animation animation, Seq<AnimationKey> keys, RhinoDoc? model, SolutionMode mode, Func<IO<Unit>, IO<Unit>> serialize) {
        AnimationTimeline timeline = AnimationTimeline.Of(animation);
        Seq<AnimationBinding> bindings = toSeq(animation.Bindings).Filter(static binding => binding.Enabled).Strict();
        ILookup<Guid, AnimationKey> keyed = keys.ToLookup(static key => key.ObjectId);
        return from unique in Conversions.Unique(bindings, static binding => binding.ObjectId)
               from matched in Fault.Unless(keyed.All(tracks => unique.Exists(binding => binding.ObjectId == tracks.Key)), RhinoReason.Missing, animation.Id)
               from tracks in unique.Traverse(binding => Track.Open(graph, timeline, binding, keyed[binding.ObjectId])).As()
               select new AnimationEvaluation(graph, timeline, model, mode, tracks.Strict(), serialize);
    }

    public IO<Unit> Seek(int index, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> consume)
        => Sample(index, (frame, graph, report) => consume(frame, graph, report).Map(_ => Presented(frame)));

    private Unit Presented(AnimationFrame frame) => ignore(_state.Swap(state => state with { LastPresented = Some(frame) }));

    private IO<Unit> Sample(int index, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> consume)
        => _serialize(from frame in IO.lift(Timeline.At(index))
                      from applied in IO.lift(() => ignore(_state.Swap(static state => state with { Applied = true }))
                          .Return(_tracks).Iter(track => track.Apply(frame))).OnMainThread
                      from report in DocumentSolutions.Solve(_graph, _mode, _model, frame, refresh: true)
                      from consumed in consume(frame, _graph, report)
                      select consumed);

    public IO<Unit> Evaluate(IEnumerable<int> indices, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> consume)
        => use(indices.GetEnumerator).Bind(rows => Monad.recur(unit, _ =>
            IO.lift(rows.MoveNext).Bind(found => found ? Seek(rows.Current, consume).Map(static _ => Next.Loop<Unit, Unit>(unit))
                : IO.pure(Next.Done<Unit, Unit>(unit)))).As()).Bracket();

    public IO<Unit> Scrub(ChannelReader<int> requests, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> present)
        => Monad.recur(unit, state =>
            from ready in IO.liftVAsync(environment => requests.WaitToReadAsync(environment.Token))
            from index in IO.lift(() => ready
                ? toSeq(LanguageExt.List.unfold(requests.CanCount ? requests.Count : 1,
                    remaining => remaining > 0 && requests.TryRead(out int item) ? Some((item, remaining - 1)) : None)).Last
                : Option<int>.None)
            from next in index.Match(
                Some: target => Sample(target, (frame, graph, report) => Latest(requests, frame,
                        IO.lift(report.Valid).Map(unit) >> IO.lift(() => present(frame, graph, report)).Flatten()))
                    .Map(static _ => Next.Loop<Unit, Unit>(unit)),
                None: () => IO.pure(ready ? Next.Loop<Unit, Unit>(state) : Next.Done<Unit, Unit>(state)))
            select next).As();

    private IO<Unit> Latest(ChannelReader<int> requests, AnimationFrame frame, IO<Unit> present)
        => IO.liftVAsync(async scope => {
            using CancellationTokenSource waiting = new();
            using CancellationTokenSource painting = CancellationTokenSource.CreateLinkedTokenSource(scope.Token);

            async Task<bool> ReplacedAsync() {
                try {
                    bool queued = await requests.WaitToReadAsync(waiting.Token).ConfigureAwait(false);
                    await (queued ? painting.CancelAsync() : Task.CompletedTask).ConfigureAwait(false);
                    return queued;
                } catch (OperationCanceledException) when (waiting.IsCancellationRequested) {
                    return false;
                }
            }

            using EnvIO drawing = EnvIO.New(scope.Resources, painting.Token, painting, scope.SyncContext);
            Task<bool> next = ReplacedAsync();
            Fin<Unit> drawn;
            bool replaced;
            try {
                drawn = painting.IsCancellationRequested ? Fin.Succ(unit)
                    : await present.RunSafeAsync(drawing).ConfigureAwait(false);
            } finally {
                await waiting.CancelAsync().ConfigureAwait(false);
                replaced = await next.ConfigureAwait(false);
            }

            scope.Token.ThrowIfCancellationRequested();
            return replaced && drawn.Match(Succ: static _ => true, Fail: SolveNotice.Cancels)
                ? Fin.Succ(unit) : drawn.Map(_ => Presented(frame));
        }).Bind(static result => IO.lift(result));

    public IO<Unit> Play(TimeProvider clock, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> present, double speed = 1d, int? first = null) {
        int start = first ?? (speed < 0d ? Timeline.ImageCount - 1 : 0);
        double rate = double.Abs(speed) * Timeline.FrameRate;
        int direction = speed < 0d ? -1 : 1;
        long last = direction < 0 ? start : Timeline.ImageCount - 1 - start;

        int Image(long step) => (start + direction * (int)(step % Timeline.ImageCount) + Timeline.ImageCount) % Timeline.ImageCount;

        return from valid in IO.lift(Fault.Unless(rate is > 0d and <= TimeSpan.TicksPerSecond, RhinoReason.OutOfRange, speed))
               from initial in IO.lift(Timeline.At(start))
               from began in IO.lift(clock.GetTimestamp)
               from played in Monad.recur(0L, issued =>
                   Seek(Image(issued), (frame, graph, report) => IO.lift(report.Valid).Map(static _ => unit) >> present(frame, graph, report))
                   .Bind(_ => Timeline.Cyclic || issued < last
                       ? NextFrame(clock, began, rate, issued + 1L)
                           .Map(elapsed => Next.Loop<long, Unit>(Timeline.Cyclic ? elapsed : long.Min(last, elapsed)))
                       : IO.pure(Next.Done<long, Unit>(unit)))).As()
               select played;
    }

    private static IO<long> NextFrame(TimeProvider clock, long began, double rate, long next)
        => Monad.recur(unit, _ =>
            from elapsed in IO.lift(() => clock.GetElapsedTime(began).TotalSeconds)
            let step = long.CreateSaturating(double.Floor(elapsed * rate))
            from waiting in step >= next ? IO.pure(Next.Done<Unit, long>(step))
                : IO.liftAsync(environment => Task.Delay(
                    TimeSpan.FromMilliseconds(double.Clamp((next / rate - elapsed) * 1000d, 1d, uint.MaxValue - 1d)),
                    clock, environment.Token).ToUnit()).Map(static _ => Next.Loop<Unit, long>(unit))
            select waiting).As();

    internal IO<Unit> Restore
        => IO.lift(() => _state.Value.Applied)
            .Bind(applied => when(applied, Calls.Each(_tracks.Map(static track => IO.lift(track.Restore).OnMainThread)).Map(unit)).As());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Animations {
    private static readonly ConditionalWeakTable<Animation, NativePlayback> s_native = [];

    internal static Option<NativePlayback> NativeFrame(Document? document)
        => document switch {
            null => None,
            _ when document.Animations.Running is { } running && s_native.TryGetValue(running, out NativePlayback? timed) => Some(timed),
            _ => NativeFrame(document.Parent?.ParentObject?.Document),
        };

    internal static AnimationFrame StageNative(Animation running, long index) {
        NativePlayback next = s_native.TryGetValue(running, out NativePlayback? prior)
            ? prior with { Frame = prior.Frame.Timeline.Sample((int)index) }
            : new(AnimationTimeline.Of(running).Sample((int)index), Optional(RhinoDoc.ActiveDoc).Map(static model => model.RuntimeSerialNumber));
        s_native.AddOrUpdate(running, next);
        return next.Frame;
    }

    internal static void RestoreNative(Animation running) => _ = s_native.Remove(running);

    public static IO<AnimationReport> Capture(Document document, Animation animation, IProgress<AnimationProgressEventArgs>? progress = null,
        bool resume = false)
        => (from caller in cancelToken
            from live in IO.lift(() => Fault.Unless(!caller.IsCancellationRequested, RhinoReason.Declined, document.Identity))
            from setup in IO.lift(() => {
                Animation authored = GrasshopperIO.IO.Duplicate(animation);
                _ = authored.CaptureCanvas && authored.EnsureCanvasRegion(document);
                Option<RhinoView> view = authored.CaptureViewport
                    ? Optional(RhinoDoc.ActiveDoc?.Views.Find(authored.ViewportName, compareCase: false))
                    : None;
                return from ready in Fault.Unless(document.State is not (DocumentState.Closed or DocumentState.Closing), RhinoReason.Unavailable, document.Identity)
                       from free in Fault.Unless(!document.Animations.IsRunning, RhinoReason.Taken, document.Identity)
                       from output in Fault.Unless(authored.CaptureViewport || authored.CaptureCanvas, RhinoReason.Invalid, authored.Id)
                       from tracks in Fault.Unless(authored.ResolveTracks(document).Length > 0, RhinoReason.Missing, authored.Id)
                       from canvas in Fault.Unless(!authored.CaptureCanvas || ReferenceEquals(Editor.Instance?.Canvas?.Document, document),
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
            let cancel = new Action(() => ignore(ReferenceEquals(server.Running, authored) && fun(server.Cancel)().Return(anything: true)))
            from docWatch in HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler)
                .Choose(args => Conversions.Present(args.NewState is DocumentState.Closing or DocumentState.Closed
                    || (authored.CaptureCanvas && args.NewState is not DocumentState.Active), unit))
                .Subscribe(_ => cancel())
            from progressWatch in Optional(progress).Traverse(sink =>
                HostEvent.Of<AnimationProgressEventArgs>(handler => server.Progress += handler, handler => server.Progress -= handler)
                    .Choose(args => Conversions.Present(ReferenceEquals(args.Animation, authored), args))
                    .Subscribe(sink.Report)).As()
            from modelWatch in setup.Model.Traverse(model =>
                HostEvent.Of<DocumentEventArgs>(static handler => RhinoDoc.ActiveDocumentChanged += handler, static handler => RhinoDoc.ActiveDocumentChanged -= handler)
                    .Choose(args => Conversions.Present(args.Document?.RuntimeSerialNumber != model, unit))
                    .Subscribe(_ => cancel())).As()
            from viewWatch in setup.View.Traverse(viewSerial =>
                HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler)
                    .Choose(args => Conversions.Present(args.View.RuntimeSerialNumber == viewSerial, unit))
                    .Subscribe(_ => cancel())).As()
            from cancelReg in Scopes.Acquired(IO.lift(() => caller.UnsafeRegister(static stop => ((Action)stop!)(), cancel)))
            from started in IO.lift(() => server.Run(authored, resume)).OnMainThread
            from report in IO.liftAsync(() => started).Uninterrupted.Ensuring(IO.lift(() => RestoreNative(authored)).OnMainThread)
            select report).Bracket();

    public static IO<Unit> Evaluate(Document document, Animation animation, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> consume,
        System.Range? frames = null, RhinoDoc? model = null, Seq<AnimationKey> keys = default)
        => IO.lift(() => {
            Animation authored = GrasshopperIO.IO.Duplicate(animation);
            (int start, int length) = (frames ?? System.Range.All).GetOffsetAndLength(authored.ImageCount);
            return (authored, start, length);
        }).OnMainThread.Bind(range => range.length is 0 ? unitIO : WithSnapshot(document, range.authored,
            evaluation => evaluation.Evaluate(Enumerable.Range(range.start, range.length), consume), model, keys));

    public static IO<T> WithEvaluation<T>(Document document, Animation animation, Func<AnimationEvaluation, IO<T>> use,
        RhinoDoc? model = null, Seq<AnimationKey> keys = default)
        => IO.lift(() => GrasshopperIO.IO.Duplicate(animation)).OnMainThread
            .Bind(authored => WithSnapshot(document, authored, use, model, keys));

    public static IO<T> WithLiveEvaluation<T>(Document document, Animation animation, Func<AnimationEvaluation, IO<T>> use,
        RhinoDoc? model = null, Seq<AnimationKey> keys = default)
        => DocumentEdit.Exclusive(document, IO.lift(() => GrasshopperIO.IO.Duplicate(animation)).OnMainThread
            .Bind(authored => OpenEvaluation(document, authored, SolutionMode.Regular, use, model, keys)));

    private static IO<T> WithSnapshot<T>(Document document, Animation authored, Func<AnimationEvaluation, IO<T>> use, RhinoDoc? model, Seq<AnimationKey> keys)
        => DocumentSolutions.Snapshot(document)
            .Bind(graph => OpenEvaluation(graph, authored, SolutionMode.Headless, use, model, keys))
            .Bracket();

    private static IO<T> OpenEvaluation<T>(Document graph, Animation authored, SolutionMode mode, Func<AnimationEvaluation, IO<T>> use, RhinoDoc? model, Seq<AnimationKey> keys)
        => (from needsSolve in IO.lift(() => authored.Bindings.Any(binding => binding.Enabled
                && graph.Objects.Find(binding.ObjectId) is IAnimatableObject { CanAnimate: false })).OnMainThread
            from primed in when(needsSolve, DocumentSolutions.Solve(graph, mode, model, frame: null).Map(unit)).As()
            from evaluation in Scopes.Serialized(serialize => IO.lift(() => AnimationEvaluation.Open(graph, authored, keys, model, mode, serialize)).OnMainThread
                .Map(open => (open, open.Restore)))
            from result in use(evaluation)
            select result).Bracket();
}
