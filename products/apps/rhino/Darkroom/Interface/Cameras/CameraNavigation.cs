using System.Runtime.CompilerServices;
using Darkroom.Queue.Planning;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Sequences;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Interface.Cameras;

internal sealed record CameraPlayback(Guid Entry, CameraTrack Track) {
    internal Atom<int> Presented { get; } = Atom(-1);

    internal Option<CameraView> Camera => Presented.Value is >= 0 and var frame ? Track.Frame(frame).ToOption() : None;
}

internal static class CameraNavigation {
    private sealed class Visit : IDisposable {
        internal CancellationTokenSource Cancelled { get; } = new();
        internal TaskCompletionSource Ended { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public void Dispose() => Cancelled.Dispose();
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Option<Visit>>> s_navigation = [];

    internal static IO<Unit> Start(RhinoDoc doc, string message, IO<Unit> work)
        => IO.lift(() => ignore(Session.StartAsync(
            (work | @catch(static error => error.Is(Errors.Cancelled) || error.HasException<OperationCanceledException>(), static _ => unitIO)
                  | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => new Notice.Toast(doc,
                      new ViewportSet.One(new ViewportTarget.Active()), error.Message).Show().Map(unit))).Bracket(), DarkroomWords.Write(message))));

    internal static Seq<View> Controls(DarkroomState room, QueuedRender entry, AnimationSeries series, Option<CameraPlayback> preview) =>
        ((View)Frame(room, entry, series, preview)).Cons(preview.Match(
            Some: lease => Seq<View>(new View.Flex(PhysicalAxis.Horizontal,
                PanelLayout.Button(DarkroomWords.Write("Camera.Pause"), Some(Navigate(room.Document,
                    lease.Presented.ValueIO.Bind(frame => when(frame >= 0, Sought(room.Document, entry, frame)).As())))),
                PanelLayout.Button(DarkroomWords.Write("Camera.Stop"), Some(Stop(room.Document)))) { Gap = Gap.Inner }),
            None: () => Seq<View>(
                PanelLayout.Setting(DarkroomWords.Write("Camera.Playback"), room.View.CameraLoop, toSeq(Enum.GetValues<CameraLoop>()), LoopName,
                    loop => DarkroomState.Write(room.Document, view => view with { CameraLoop = loop })),
                PanelLayout.Button(DarkroomWords.Write("Camera.Play"), Some(Play(room, entry, series))))));

    private static View.Flex Frame(DarkroomState room, QueuedRender entry, AnimationSeries series, Option<CameraPlayback> preview) {
        bool playing = preview.IsSome;
        int frames = int.Max(1, series.Count);
        int at = (preview.Map(static lease => lease.Presented.Value).Filter(static frame => frame >= 0)
            || room.View.CameraFrame.Filter(held => held.Entry == entry.Id).Map(static held => held.Frame))
            .Map(frame => int.Clamp(frame, 0, frames - 1) + 1).IfNone(1);
        string caption = DarkroomWords.Write(LocalText.Culture, "Camera.FrameOf", ("frame", at), ("frames", frames));
        Key key = new Key.Named("Camera.Frame").Under(DarkroomInterface.KeyOf(entry.Id));
        string name = DarkroomWords.Write("Camera.Frame");
        Bound<int> bound = (playing || frames < 2 ? Bound.ReadOnly(key, name, at)
            : Bound.OnCommit(key, name, at, frame => Seek(room.Document, entry, frame - 1)))
            .Within(1d, int.Max(2, frames));
        View head = series.Sequence.Kind is AnimationKind.Keyframes keys
            ? new View.Flex(PhysicalAxis.Vertical, new View.Text(caption) { Role = TypeRole.Note }, KeyTimeline(room, entry, keys, frames, bound, playing)) {
                Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal)
            : PanelLayout.Line(caption, new Bar<int>(bound) { Filled = false, Ends = true }.Stretched(PhysicalAxis.Horizontal));
        return new View.Flex(PhysicalAxis.Vertical,
            head,
            new View.Flex(PhysicalAxis.Horizontal,
                PanelLayout.Button(DarkroomWords.Write("Camera.PreviousFrame"), Conversions.Present(!playing && at > 1, Seek(room.Document, entry, at - 2))),
                PanelLayout.Button(DarkroomWords.Write("Camera.NextFrame"), Conversions.Present(!playing && at < frames, Seek(room.Document, entry, at)))) { Gap = Gap.Inner }) { Gap = Gap.Inner };
    }

    private static Timeline<(Guid View, int Frame)> KeyTimeline(DarkroomState room, QueuedRender entry, AnimationKind.Keyframes keys,
        int frames, Bound<int> playhead, bool playing) {
        Key key = new Key.Named(nameof(KeyTimeline)).Under(DarkroomInterface.KeyOf(entry.Id));
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(AxisRange.Validated(1f, int.Max(2, frames)).ThrowIfFail()));
        Seq<(Guid View, int Frame)> cues = CameraTrack.Schedule(keys.Cues().Map(static cue => cue.Station), frames).ToOption()
            .Map(schedule => keys.Views.Zip(schedule).Map(static cue => (cue.First, cue.Second)).Strict()).IfNone([]);
        Func<Guid, int, string> label = CameraMotion.CueLabels(room, entry, "Camera.VisitCue");
        Key Identity((Guid View, int Frame) cue) => new Key.Ordinal((uint)cue.Frame).Under(key);
        return Timeline.ReadOnly(key, playhead.Name, plane, cues, Identity,
            static cue => new Cue.Point(cue.Frame + 1f) { Role = StyleRole.Mark }) with {
            Playhead = Some(playhead.Focused(static frame => Some((float)frame), (_, next) =>
                int.Clamp(int.CreateSaturating(float.Round(next, MidpointRounding.AwayFromZero)), 1, frames))),
            Face = Some<Func<(Guid View, int Frame), View>>(cue => {
                string name = label(cue.View, cue.Frame);
                return PanelLayout.Button(name, Conversions.Present(!playing, Seek(room.Document, entry, cue.Frame)), Some(name)) with {
                    Key = Identity(cue),
                    Views = [],
                    BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(8f)), new Sizing.Fixed(new Metric.Points(12f))),
                    Style = new(StyleRole.Flex),
                };
            }),
            TrackHeight = Some<Metric>(new Metric.Points(18f)),
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
        };
    }

    private static IO<Unit> Sought(RhinoDoc doc, QueuedRender entry, int frame)
        => from queue in RenderQueue.Of(doc).Read
           from current in IO.lift(queue.Head.Bind(held => held.Entries.Find(found => found.Id == entry.Id && found.Series == entry.Series))
               .ToFin(Fault.Of(RhinoReason.Mismatched, entry.Id)))
           from camera in current.Camera(doc, frame)
           from shown in CameraPlayer.Show(doc, new ViewportTarget.Active(), camera)
           from selected in DarkroomState.Write(doc, view => view with {
               Entry = Some(entry.Id),
               Moment = frame,
               CameraFrame = Some((entry.Id, frame)),
               ShowViewport = true,
               PinnedPrints = view.Entry == Some(entry.Id) ? view.PinnedPrints : [],
               PinnedGrade = view.PinnedGrade.Filter(_ => view.Entry == Some(entry.Id)),
           })
           select unit;

    internal static IO<Unit> Seek(RhinoDoc doc, QueuedRender entry, int frame)
        => Navigate(doc, Sought(doc, entry, frame));

    internal static IO<Unit> Navigate(RhinoDoc doc, IO<Unit> move, bool background = true)
        => IO.lift(() => {
            Atom<Option<Visit>> state = s_navigation.GetValue(doc, static _ => Atom(Option<Visit>.None));
            Option<Visit> prior = state.Value;
            Visit next = new();
            _ = state.Swap(_ => Some(next));
            prior.Iter(static visit => visit.Cancelled.Cancel());
            IO<Unit> run = (from idle in Wait(prior)
                            from caller in IO.env
                            from linked in use(() => CancellationTokenSource.CreateLinkedTokenSource(caller.Token, next.Cancelled.Token))
                            from scope in use(() => EnvIO.New(token: linked.Token, syncContext: caller.SyncContext))
                            from moved in (IO.lift(linked.Token.ThrowIfCancellationRequested) >> move).Scoped(Some(scope))
                            select moved).Bracket();
            IO<Unit> finish = IO.lift(() => {
                _ = state.Swap(pending => pending.Filter(visit => !ReferenceEquals(visit, next)));
                next.Dispose();
                return ignore(next.Ended.TrySetResult());
            }).OnMainThread.Uninterrupted;
            return run.Ensuring(finish);
        }).Bind(run => background ? Start(doc, "Camera.Frame", run) : run).OnMainThread;

    private static IO<Unit> Wait(Option<Visit> visit)
        => visit.Map(held => Session.Waited(token => held.Ended.Task.WaitAsync(token).ToUnit())).IfNone(unitIO);

    internal static IO<Unit> Stop(RhinoDoc doc)
        => IO.lift(() => s_navigation.TryGetValue(doc, out Atom<Option<Visit>>? state)
            ? state.Value.Map(visit => { visit.Cancelled.Cancel(); return visit; }) : None).OnMainThread.Bind(Wait);

    private static string LoopName(CameraLoop loop) => DarkroomWords.Write(loop switch {
        CameraLoop.Once => "Camera.PlayOnce",
        CameraLoop.Repeat => "Camera.PlayRepeat",
        CameraLoop.PingPong => "Camera.PlayPingPong",
    });

    private static IO<Unit> Play(DarkroomState room, QueuedRender entry, AnimationSeries series)
        => Navigate(room.Document, Playing(room, entry, series).OnMainThread);

    private static IO<Unit> Playing(DarkroomState room, QueuedRender entry, AnimationSeries series) {
        RhinoDoc doc = room.Document;
        StateSource<DarkroomView> view = DarkroomState.ViewOf(doc);
        return (from allowed in IO.lift(Fault.Unless(room.CanRender, RhinoReason.Declined, entry.Id))
                from camera in entry.Camera(doc)
                from track in entry.Track(doc, series, camera)
                let lease = new CameraPlayback(entry.Id, track.Map(entry.OutputCamera))
                let start = room.View.CameraFrame.Filter(frame => frame.Entry == entry.Id && frame.Frame < lease.Track.Count - 1)
                    .Map(static held => held.Frame).IfNone(0)
                from acquired in Scopes.Acquired(view.Write(new Commit<DarkroomView>("", state =>
                    Fault.Unless(state.Entry == Some(lease.Entry), RhinoReason.Mismatched, lease.Entry)
                        .Map(_ => state with { CameraPlayback = Some(lease), ShowViewport = true }))).Map(_ => lease),
                    held => DarkroomState.Write(doc, state => state.CameraPlayback == Some(held) ? state with { CameraPlayback = None } : state))
                from ended in CameraPlayer.Preview(doc, new ViewportTarget.Active(), lease.Track,
                    new CameraPlaybackOptions(series.Rate) { Clock = DarkroomPlugIn.Clock, StartFrame = start, Loop = room.View.CameraLoop },
                    index => acquired.Presented.SwapIO(_ => index).Map(unit))
                select ended).Bracket();
    }
}
