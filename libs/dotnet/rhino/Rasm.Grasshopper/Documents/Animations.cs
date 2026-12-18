using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Grasshopper2.Animation;
using Grasshopper2.Doc;
using NodaTime;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;

namespace Rasm.Grasshopper.Documents;

public sealed record AnimationTimeline {
    private AnimationTimeline(Animation animation)
        => (Animation, FrameCount, FrameRate, Cyclic) = (animation.Id, animation.FrameCount, animation.FrameRate, animation.Cyclic);

    public Guid Animation { get; }
    public int FrameCount { get; }
    public double FrameRate { get; }
    public bool Cyclic { get; }
    public int ImageCount => Cyclic ? FrameCount - 1 : FrameCount;
    public Duration PlaybackDuration => Duration.FromSeconds(ImageCount / FrameRate);

    public static AnimationTimeline Of(Animation animation) => new(animation);

    public Fin<AnimationFrame> At(int index) => Conversions.Within(index, ImageCount).Map(_ => Sample(index));

    public Fin<AnimationFrame> At(Duration time)
        => Fault.Unless(time >= Duration.Zero && time < PlaybackDuration, RhinoReason.OutOfRange, time)
            .Map(_ => int.Min(ImageCount - 1, (int)double.Ceiling(time.TotalSeconds * FrameRate)))
            .Map(Sample).Map(frame => frame.Time <= time ? frame : Sample(frame.Index - 1));

    internal AnimationFrame Sample(int index) => new(this, index);
}

public sealed record AnimationFrame {
    internal AnimationFrame(AnimationTimeline timeline, int index) => (Timeline, Index) = (timeline, index);

    public AnimationTimeline Timeline { get; }
    public Guid Animation => Timeline.Animation;
    public int Index { get; }
    public int FrameCount => Timeline.FrameCount;
    public int ImageCount => Timeline.ImageCount;
    public double FrameRate => Timeline.FrameRate;
    public double Progress => Index / (FrameCount - 1d);
    public Duration Time => Duration.FromSeconds(Index / FrameRate);
    public Duration PlaybackDuration => Timeline.PlaybackDuration;

    public Fin<CameraView> Camera(CameraTrack track) => track.At(Progress);
}

public sealed record AnimationKey(Guid ObjectId, int Index, IObjectState State);

internal sealed record NativePlayback(AnimationFrame Frame, Option<uint> Model);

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

    /// <summary>Run an attended SDK capture and drain its restoration before releasing the animation.</summary>
    public static IO<AnimationReport> Capture(Document document, Animation animation, IProgress<AnimationProgressEventArgs>? progress = null,
        bool resume = false)
        => IO.liftVAsync(async environment => {
            NativeCapture run = await IO.lift(() => NativeCapture.Start(document, animation, progress, resume, environment.Token))
                .OnMainThread.RunAsync(environment).ConfigureAwait(false);
            try {
                return await run.Result.ConfigureAwait(false);
            }
            finally {
                using EnvIO cleanup = EnvIO.New(token: CancellationToken.None);
                await IO.lift(run.Dispose).OnMainThread.RunAsync(cleanup).ConfigureAwait(false);
            }
        });

    public static IO<Unit> Evaluate(Document document, Animation animation, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> consume,
        Range? frames = null, RhinoDoc? model = null, Seq<AnimationKey> keys = default)
        => IO.lift(() => {
            Animation authored = GrasshopperIO.IO.Duplicate(animation);
            (int start, int length) = (frames ?? Range.All).GetOffsetAndLength(authored.ImageCount);
            return (authored, start, length);
        }).OnMainThread.Bind(range => range.length is 0 ? unitIO : WithSnapshot(document, range.authored,
            evaluation => evaluation.Evaluate(Enumerable.Range(range.start, range.length), consume), model, keys));

    public static IO<T> WithEvaluation<T>(Document document, Animation animation, Func<AnimationEvaluation, IO<T>> use,
        RhinoDoc? model = null, Seq<AnimationKey> keys = default)
        => IO.lift(() => GrasshopperIO.IO.Duplicate(animation)).OnMainThread
            .Bind(authored => WithSnapshot(document, authored, use, model, keys));

    private static IO<T> WithSnapshot<T>(Document document, Animation authored, Func<AnimationEvaluation, IO<T>> use, RhinoDoc? model, Seq<AnimationKey> keys)
        => (from graph in Solutions.Snapshot(document)
            from needsSolve in IO.lift(() => authored.Bindings.Any(binding => binding.Enabled
                && graph.Objects.Find(binding.ObjectId) is IAnimatableObject { CanAnimate: false })).OnMainThread
            from primed in when(needsSolve, Solutions.Solve(graph, SolutionMode.Headless, model, frame: null).Map(unit)).As()
            from evaluation in Scopes.Serialized(serialize => IO.lift(() => AnimationEvaluation.Open(graph, authored, keys, model, serialize)).OnMainThread
                .Map(open => (open, open.Restore)))
            from result in use(evaluation)
            select result).Bracket();

    private sealed class NativeCapture : IDisposable {
        private readonly AnimationServer _server;
        private readonly Animation _animation;
        private readonly IProgress<AnimationProgressEventArgs>? _progress;
        private readonly CancellationTokenRegistration _cancellation;
        private readonly uint? _model;
        private readonly uint? _view;

        private NativeCapture(AnimationServer server, Animation animation, IProgress<AnimationProgressEventArgs>? progress, bool resume,
            CancellationToken token, RhinoView? view) {
            (_server, _animation, _progress, _model, _view) = (server, animation, progress, view?.Document?.RuntimeSerialNumber, view?.RuntimeSerialNumber);
            _server.Document.StateChanged += DocumentChanged;
            _server.Progress += FrameFinished;
            RhinoDoc.ActiveDocumentChanged += ModelChanged;
            RhinoView.Destroy += ViewDestroyed;
            Result = _server.Run(_animation, resume);
            _cancellation = token.UnsafeRegister(static run => ((NativeCapture)run!).Cancel(), this);
        }

        internal Task<AnimationReport> Result { get; }

        internal static Fin<NativeCapture> Start(Document document, Animation animation, IProgress<AnimationProgressEventArgs>? progress, bool resume,
            CancellationToken token)
            => from live in Fault.Unless(!token.IsCancellationRequested, RhinoReason.Declined, document.Identity)
               from ready in Fault.Unless(document.State is not (DocumentState.Closed or DocumentState.Closing), RhinoReason.Unavailable, document.Identity)
               from free in Fault.Unless(!document.Animations.IsRunning, RhinoReason.Taken, document.Identity)
               let authored = Authored(document, animation)
               let view = authored.CaptureViewport ? RhinoDoc.ActiveDoc?.Views.Find(authored.ViewportName, false) : null
               from target in Fault.Unless(!authored.CaptureViewport || view is not null, RhinoReason.Missing, authored.ViewportName)
               from verified in Fault.Unless(!resume || AnimationManifest.Read(authored.ResolvedFolder)?.Matches(authored) is true,
                   RhinoReason.Mismatched, authored.ResolvedFolder)
               select new NativeCapture(document.Animations, authored, progress, resume, token, view);

        private static Animation Authored(Document document, Animation animation) {
            Animation copy = GrasshopperIO.IO.Duplicate(animation);
            _ = copy.CaptureCanvas && copy.EnsureCanvasRegion(document);
            return copy;
        }

        private void Cancel() {
            if (ReferenceEquals(_server.Running, _animation))
                _server.Cancel();
        }

        private void DocumentChanged(object? sender, DocumentStateEventArgs args) {
            if (args.NewState is DocumentState.Closing or DocumentState.Closed || _animation.CaptureCanvas && args.NewState is not DocumentState.Active)
                Cancel();
        }

        private void ModelChanged(object? sender, Rhino.DocumentEventArgs args) {
            if (_model is { } model && args.Document?.RuntimeSerialNumber != model)
                Cancel();
        }

        private void ViewDestroyed(object? sender, ViewEventArgs args) {
            if (_view is { } view && args.View.RuntimeSerialNumber == view)
                Cancel();
        }

        private void FrameFinished(object? sender, AnimationProgressEventArgs args) {
            if (ReferenceEquals(args.Animation, _animation))
                _progress?.Report(args);
        }

        public void Dispose() {
            _cancellation.Dispose();
            RhinoView.Destroy -= ViewDestroyed;
            RhinoDoc.ActiveDocumentChanged -= ModelChanged;
            _server.Progress -= FrameFinished;
            _server.Document.StateChanged -= DocumentChanged;
        }
    }
}

public sealed class AnimationEvaluation {
    private readonly Document _graph;
    private readonly RhinoDoc? _model;
    private readonly Seq<Track> _tracks;
    private readonly Func<IO<Unit>, IO<Unit>> _serialize;
    private bool _applied;
    private AnimationFrame? _lastPresented;

    private AnimationEvaluation(Document graph, AnimationTimeline timeline, RhinoDoc? model, Seq<Track> tracks, Func<IO<Unit>, IO<Unit>> serialize)
        => (_graph, Timeline, _model, _tracks, _serialize) = (graph, timeline, model, tracks, serialize);

    public AnimationTimeline Timeline { get; }

    public Option<AnimationFrame> LastPresented => Optional(Volatile.Read(ref _lastPresented));

    internal static Fin<AnimationEvaluation> Open(Document graph, Animation animation, Seq<AnimationKey> keys, RhinoDoc? model, Func<IO<Unit>, IO<Unit>> serialize) {
        AnimationTimeline timeline = AnimationTimeline.Of(animation);
        AnimationBinding[] bindings = animation.Bindings.Where(static binding => binding.Enabled).ToArray();
        ILookup<Guid, AnimationKey> keyed = keys.ToLookup(static key => key.ObjectId);
        return from matched in Fault.Unless(keyed.All(group => bindings.Any(binding => binding.ObjectId == group.Key)), RhinoReason.Missing, animation.Id)
               from tracks in toSeq(bindings).Traverse(binding => Track.Open(graph, timeline, binding, keyed[binding.ObjectId])).As()
               select new AnimationEvaluation(graph, timeline, model, tracks.Strict(), serialize);
    }

    /// <summary>Evaluate an absolute sample and await the consumer while the graph still holds its solution.</summary>
    public IO<Unit> Seek(int index, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> consume)
        => Sample(index, (frame, graph, report) => consume(frame, graph, report) >> IO.lift(() => Volatile.Write(ref _lastPresented, frame)));

    private IO<Unit> Sample(int index, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> consume)
        => _serialize(from frame in IO.lift(Timeline.At(index))
                      from applied in IO.lift(() => {
                          _applied = true;
                          return _tracks.Iter(track => track.Apply(frame));
                      }).OnMainThread
                      from report in Solutions.Solve(_graph, SolutionMode.Headless, _model, frame, refresh: true)
                      from consumed in consume(frame, _graph, report)
                      select consumed);

    /// <summary>Evaluate every requested index in the caller's order, including repeats.</summary>
    public IO<Unit> Evaluate(IEnumerable<int> indices, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> consume)
        => use(indices.GetEnumerator).Bind(rows => Monad.recur(unit, _ =>
            from found in IO.lift(rows.MoveNext)
            from step in found ? Seek(rows.Current, consume).Map(static _ => Next.Loop<Unit, Unit>(unit))
                : IO.pure(Next.Done<Unit, Unit>(unit))
            select step).As()).Bracket();

    /// <summary>Consume the newest queued seek and skip presentation when a later seek arrives during its solve.</summary>
    public IO<Unit> Scrub(ChannelReader<int> requests, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> present)
        => Monad.recur(unit, state =>
            from ready in IO.liftVAsync(environment => requests.WaitToReadAsync(environment.Token))
            from index in IO.lift(() => ready ? Latest(requests) : Option<int>.None)
            from next in index.Match(
                Some: target => Sample(target, (frame, graph, report) => requests.TryPeek(out _) ? unitIO
                    : IO.lift(report.Valid) >> present(frame, graph, report) >> IO.lift(() => Volatile.Write(ref _lastPresented, frame)))
                    .Map(static _ => Next.Loop<Unit, Unit>(unit)),
                None: () => IO.pure(ready ? Next.Loop<Unit, Unit>(state) : Next.Done<Unit, Unit>(state)))
            select next).As();

    private static Option<int> Latest(ChannelReader<int> requests) {
        int available = requests.CanCount ? requests.Count : 1;
        Option<int> latest = None;
        for (int i = 0; i < available && requests.TryRead(out int index); i++)
            latest = Some(index);
        return latest;
    }

    /// <summary>Run at the authored rate multiplied by speed. Negative speed traverses the same samples in reverse.</summary>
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
                   from presented in Seek(Image(issued), (frame, graph, report) => IO.lift(report.Valid) >> present(frame, graph, report))
                   from next in Timeline.Cyclic || issued < last
                       ? NextFrame(clock, began, rate, issued + 1L)
                           .Map(elapsed => Next.Loop<long, Unit>(Timeline.Cyclic ? elapsed : long.Min(last, elapsed)))
                       : IO.pure(Next.Done<long, Unit>(unit))
                   select next).As()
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
        => IO.lift(() => _applied).OnMainThread
            .Bind(applied => when(applied, Calls.Each(_tracks.Map(static track => IO.lift(track.Restore).OnMainThread)).Map(unit)).As());

    private sealed record Track(IAnimatableObject Animatable, IObjectState Original, ImmutableArray<int> Indices, ImmutableArray<IObjectState> States) {
        internal static Fin<Track> Open(Document graph, AnimationTimeline timeline, AnimationBinding binding, IEnumerable<AnimationKey> keys) {
            (int Index, IObjectState State)[] explicitKeys = keys.OrderBy(static key => key.Index).Select(static key => (key.Index, key.State)).ToArray();
            return from target in Conversions.Required(binding.Resolve(graph), subject: binding.ObjectId)
                   from limits in Fault.Unless(explicitKeys.All(key => key.Index >= 0 && key.Index < timeline.FrameCount && key.State is not null),
                       RhinoReason.OutOfRange, binding.ObjectId)
                   from distinct in Fault.Unless(explicitKeys.Select(static key => key.Index).Distinct().Count() == explicitKeys.Length,
                       RhinoReason.Mismatched, binding.ObjectId)
                   let track = Resolved(target, binding, timeline.FrameCount - 1, explicitKeys)
                   from compatible in Fault.Unless(target is not IDeclaredHost || track.States.All(state => WidgetPose.Held(state).IsSome),
                       RhinoReason.Mismatched, binding.ObjectId)
                   select track;
        }

        private static Track Resolved(IAnimatableObject target, AnimationBinding binding, int last,
            (int Index, IObjectState State)[] explicitKeys) {
            IObjectState original = target.GetCurrentState(out IObjectState low, out IObjectState high);
            IEnumerable<(int Index, IObjectState State)> leading = explicitKeys is [{ Index: 0 }, ..]
                ? explicitKeys : explicitKeys.Prepend((0, binding.Start ?? low));
            (int Index, IObjectState State)[] ordered = explicitKeys is [.., { Index: var end }] && end == last
                ? [.. leading] : [.. leading, (last, binding.End ?? high)];
            return new(target, GrasshopperIO.IO.Duplicate(original),
                [.. ordered.Select(static key => key.Index)],
                [.. ordered.Select(static key => GrasshopperIO.IO.Duplicate(key.State))]);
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
        }

        internal void Restore() => _ = Animatable.Animate(Original, Original, 0L, 0L);
    }
}
