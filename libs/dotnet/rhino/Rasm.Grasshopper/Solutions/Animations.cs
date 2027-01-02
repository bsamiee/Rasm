using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Grasshopper2.Animation;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon;
using Rasm.Traversals;
using Rhino;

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
           from rate in Fault.Unless(frameRate is >= Animation.MinimumFrameRate and <= Animation.MaximumFrameRate,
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
    public int Index { get; }

    internal AnimationFrame(AnimationTimeline timeline, int index) => (Timeline, Index) = (timeline, index);

    public double Progress => PoseFrame.At(Index, Timeline.FrameCount);
    public NodaTime.Duration Time => NodaTime.Duration.FromSeconds(Index / Timeline.FrameRate);
}

public sealed record AnimationKey(Guid ObjectId, int Index, IObjectState State);
internal sealed record NativePlayback(AnimationFrame Frame, Option<uint> Model);

public sealed class AnimationEvaluation {
    private sealed record Track(IAnimatableObject Animatable, IObjectState Original, Map<int, IObjectState> States) {
        internal static Fin<Track> Open(Document graph, AnimationTimeline timeline, AnimationBinding binding, Seq<AnimationKey> keys)
            => from target in Conversions.Required(binding.Resolve(graph), subject: binding.ObjectId)
               from limits in Fault.Unless(keys.ForAll(key => key.Index >= 0 && key.Index < timeline.FrameCount && key.State is not null),
                   RhinoReason.OutOfRange, binding.ObjectId)
               from distinct in Conversions.Unique(keys, static key => key.Index)
               let states = toMap(distinct.Map(static key => (key.Index, key.State)))
               let last = timeline.FrameCount - 1
               from original in Current(target, binding)
               from start in Conversions.Required(states.Find(0) || original.Start, subject: binding.ObjectId)
               from end in Conversions.Required(states.Find(last) || original.End, subject: binding.ObjectId)
               let held = states.TryAdd(0, start).TryAdd(last, end).Map(static state => GrasshopperIO.IO.Duplicate(state))
               from compatible in Fault.Unless(target is not IDeclaredHost || held.Values.All(static state => WidgetPose.Held(state).IsSome),
                   RhinoReason.Mismatched, binding.ObjectId)
               select new Track(target, GrasshopperIO.IO.Duplicate(original.State), held);

        private static Fin<(IObjectState State, Option<IObjectState> Start, Option<IObjectState> End)> Current(IAnimatableObject target, AnimationBinding binding)
            => Conversions.Required(target.GetCurrentState(out IObjectState? low, out IObjectState? high), subject: binding.ObjectId)
                .Map(state => (state, Optional(binding.Start ?? low), Optional(binding.End ?? high)));

        internal void Apply(AnimationFrame frame) {
            (int last, IObjectState end) = (States.FindSuccessor(frame.Index) || States.Max).ValueUnsafe();
            (int first, IObjectState start) = States.FindPredecessor(last).ValueUnsafe();
            long index = frame.Index - first;
            long count = last - first + 1L;
            _ = Animatable is IDeclaredHost declared
                ? declared.Host.Posed(start, end, index, count, frame)
                : Animatable.Animate(start, end, index, count);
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

    // --- [SAMPLING]

    internal static Fin<AnimationEvaluation> Open(Document graph, Animation animation, Seq<AnimationKey> keys, RhinoDoc? model, SolutionMode mode, Func<IO<Unit>, IO<Unit>> serialize) {
        AnimationTimeline timeline = AnimationTimeline.Of(animation);
        Seq<AnimationBinding> bindings = toSeq(animation.Bindings).Filter(static binding => binding.Enabled).Strict();
        ILookup<Guid, AnimationKey> keyed = keys.ToLookup(static key => key.ObjectId);
        return from unique in Conversions.Unique(bindings, static binding => binding.ObjectId)
               let enabled = toHashSet(unique.Map(static binding => binding.ObjectId))
               from matched in Fault.Unless(keyed.All(track => enabled.Contains(track.Key)), RhinoReason.Missing, animation.Id)
               from tracks in unique.Traverse(binding => Track.Open(graph, timeline, binding, toSeq(keyed[binding.ObjectId]))).As()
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
        => indices.IterM(index => Seek(index, consume)).Bracket();

    // --- [PLAYBACK]

    public IO<Unit> Scrub(ChannelReader<int> requests, Func<AnimationFrame, Document, SolutionReport, IO<Unit>> present)
        => cancelToken.Bind(token => requests.ReadAllAsync(token).FoldWhileM(unit, (_, index) => {
            int target = toSeq(LanguageExt.List.unfold(requests.CanCount ? requests.Count : 0,
                remaining => remaining > 0 && requests.TryRead(out int item) ? Some((item, remaining - 1)) : None)).Last.IfNone(index);
            return Sample(target, (frame, graph, report) => Latest(requests, frame,
                IO.lift(report.Valid()).Bind(valid => present(frame, graph, valid)))).Map(Next.Loop<Unit, Unit>);
        }, static done => done));

    private IO<Unit> Latest(ChannelReader<int> requests, AnimationFrame frame, IO<Unit> present)
        => IO.liftVAsync(async scope => {
            using CancellationTokenSource waiting = new();
            using EnvIO drawing = scope.LocalCancel;

            async Task<bool> ReplacedAsync() {
                try {
                    bool queued = await requests.WaitToReadAsync(waiting.Token).ConfigureAwait(false);
                    await (queued ? drawing.Source.CancelAsync() : Task.CompletedTask).ConfigureAwait(false);
                    return queued;
                } catch (OperationCanceledException) when (waiting.IsCancellationRequested) {
                    return false;
                }
            }

            Task<bool> next = ReplacedAsync();
            Fin<Unit> drawn;
            bool replaced;
            try {
                drawn = drawing.Token.IsCancellationRequested ? Fin.Succ(unit) : await present.RunSafeAsync(drawing).ConfigureAwait(false);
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
                   Seek(Image(issued), (frame, graph, report) => IO.lift(report.Valid()).Bind(valid => present(frame, graph, valid)))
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

    // --- [CLEANUP]

    internal IO<Unit> Restore
        => when(IO.lift(() => _state.Value.Applied), _tracks.Map(static track => IO.lift(track.Restore).OnMainThread).RunEvery()
            .Ensuring(when(IO.lift(() => _mode is SolutionMode.Regular && SolutionServer.EnableSolutions
                && _graph.State is not (DocumentState.Closed or DocumentState.Closing) && !_graph.Animations.IsRunning).OnMainThread,
                DocumentSolutions.Solve(_graph, _mode, _model, frame: null, refresh: true).Map(unit)))).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Animations {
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
            : new(AnimationTimeline.Of(running).Sample((int)index), ActiveDocuments.InteractiveModel.Map(static model => model.RuntimeSerialNumber));
        s_native.AddOrUpdate(running, next);
        return next.Frame;
    }

    internal static void RestoreNative(Animation running) => _ = s_native.Remove(running);
}
