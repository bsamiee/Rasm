using System.Runtime.CompilerServices;
using Darkroom.Queue.Planning;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CameraPlayback(Guid Entry, CameraSequence Motion) {
    internal Atom<int> Presented { get; } = Atom(-1);

    internal Atom<Option<MotionHandle>> Moving { get; } = Atom(Option<MotionHandle>.None);

    internal Option<CameraView> Camera => Presented.Value is >= 0 and var frame ? Motion.Frame(frame).ToOption() : None;

    internal IO<Unit> Pace(double speed) => Moving.ValueIO.Bind(held => held.Traverse(motion => motion.Pace(speed)).As()).Map(static _ => unit);

    internal IO<Unit> Seek(int frame) => Moving.ValueIO.Bind(held => held.Traverse(motion => motion.Seek(Motion.Track.Length * Motion.Share(frame))).As()).Map(static _ => unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraNavigation {
    private sealed class Visit : IDisposable {
        internal CancellationTokenSource Cancelled { get; } = new();
        internal TaskCompletionSource Ended { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public void Dispose() => Cancelled.Dispose();
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Option<Visit>>> s_navigation = [];
    private static readonly Seq<double> s_speeds = [0.25d, 0.5d, 1d, 2d, 4d];
    private static readonly SliderStyle s_frames = new() { Caption = CaptionPlace.Trailing, Band = AxisRange.Validated(0.3f, 0.7f).ThrowIfFail() };

    internal static IO<Unit> Start(RhinoDoc doc, string message, IO<Unit> work)
        => IO.lift(() => ignore(Session.StartAsync(
            (work | @catch(static error => error.Is(Errors.Cancelled) || error.HasException<OperationCanceledException>(), static _ => unitIO)
                  | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => Notice.Toast(doc, error.Message))).Bracket(), Wording.Write(LocalText.Culture, message))));

    internal static Seq<View> Controls(Workspace workspace, QueuedRender entry, AnimationSeries series, Option<CameraPlayback> preview)
        => Seq(Frame(workspace, entry, series, preview), PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Speed"), workspace.View.CameraSpeed, s_speeds,
            static speed => Wording.Write(LocalText.Culture, "Camera.SpeedOf", ("speed", speed)),
            speed => Workspace.Write(workspace.Document, view => view with { CameraSpeed = speed })
                >> preview.Map(lease => lease.Pace(speed)).IfNone(unitIO))) + preview.Match(
            Some: lease => Seq<View>(new View.Flex(PhysicalAxis.Horizontal,
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Camera.Pause"), Some(Navigate(workspace.Document,
                    lease.Presented.ValueIO.Bind(frame => when(frame >= 0, Sought(workspace.Document, entry, frame)).As())))),
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Camera.Stop"), Some(Stop(workspace.Document)))) { Gap = Gap.Inner }),
            None: () => Seq(
                PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Playback"), workspace.View.CameraLoop, toSeq(Enum.GetValues<CameraLoop>()), LoopName,
                    loop => Workspace.Write(workspace.Document, view => view with { CameraLoop = loop })),
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Camera.Play"), Some(Play(workspace, entry, series)))));

    private static View.Flex Frame(Workspace workspace, QueuedRender entry, AnimationSeries series, Option<CameraPlayback> preview) {
        bool playing = preview.IsSome;
        int frames = int.Max(1, series.Count);
        int at = (preview.Map(static lease => lease.Presented.Value).Filter(static frame => frame >= 0)
            || workspace.View.CameraFrame.Filter(held => held.Entry == entry.Id).Map(static held => held.Frame))
            .Map(frame => int.Clamp(frame, 0, frames - 1) + 1).IfNone(1);
        string caption = Wording.Write(LocalText.Culture, "Camera.FrameOf", ("frame", at), ("frames", frames));
        Key key = new Key.Named("Camera.Frame").Under(PanelInterface.KeyOf(entry.Id));
        string name = Wording.Write(LocalText.Culture, "Camera.Frame");
        Bound<int> bound = (frames < 2 ? Bound.ReadOnly(key, name, at)
            : Bound.OnCommit(key, name, at, frame => preview.Map(lease => lease.Seek(frame - 1)).IfNone(() => Seek(workspace.Document, entry, frame - 1))))
            .Within(1d, int.Max(2, frames));
        View head = series.Sequence.Kind is AnimationKind.Keyframes keys
            ? new View.Flex(PhysicalAxis.Vertical, PanelLayout.Line(caption, new Slider<int>(bound) { Kind = ControlKind.Text }), KeyTimeline(workspace, entry, keys, frames, bound, playing)) {
                Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal)
            : PanelLayout.Line(caption, new Slider<int>(bound) { Ends = true }.Styled(s_frames).Stretched(PhysicalAxis.Horizontal));
        return new View.Flex(PhysicalAxis.Vertical,
            head,
            new View.Flex(PhysicalAxis.Horizontal,
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Camera.PreviousFrame"), Conversions.Present(!playing && at > 1, Seek(workspace.Document, entry, at - 2))),
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Camera.NextFrame"), Conversions.Present(!playing && at < frames, Seek(workspace.Document, entry, at)))) { Gap = Gap.Inner }) { Gap = Gap.Inner };
    }

    private static Timeline<(CameraCue Cue, int Frame)> KeyTimeline(Workspace workspace, QueuedRender entry, AnimationKind.Keyframes keys,
        int frames, Bound<int> playhead, bool playing) {
        Key key = new Key.Named(nameof(KeyTimeline)).Under(PanelInterface.KeyOf(entry.Id));
        int origin = playhead.Value.IfNone(1);
        AxisRange range = AxisRange.Validated(1 - origin, int.Max(2, frames) - origin).ThrowIfFail();
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(range));
        Seq<(CameraCue Cue, int Frame)> cues = keys.Schedule(frames).ToOption().IfNone([]);
        Seq<int> cuts = KeyPlanSnapshot.Held(workspace).Map(plan => plan.Cuts(entry.Id)).IfNone([]);
        Func<Guid, int, string> label = CameraMotion.CueLabels(workspace, entry, "Camera.VisitCue");
        Key Identity((CameraCue Cue, int Frame) cue) => PanelInterface.KeyOf(cue.Cue.Occurrence).Under(key);
        float Local(int frame) => frame - origin;
        int Exact(float at) => int.Clamp(int.CreateSaturating(double.Round((double)at + origin, MidpointRounding.AwayFromZero)), 1, frames);
        Seq<Lane<(CameraCue Cue, int Frame)>> lanes = [new Lane<(CameraCue, int)>(key, playhead.Name, cues) { Locked = playing }];
        Bound<Seq<Lane<(CameraCue Cue, int Frame)>>> edits = playing
            ? Bound.ReadOnly(key, playhead.Name, lanes)
            : Bound.OnCommit(key, playhead.Name, lanes, next => next.Head.Map(lane => {
                HashMap<Guid, int> at = toHashMap(lane.Items.Map(item => (item.Cue.Occurrence, item.Frame)));
                Seq<CameraCue> changed = cues.Map((item, index) => at.Find(item.Cue.Occurrence).Filter(frame => frame != item.Frame)
                    .Map(frame => item.Cue with {
                        Station = Some((double)int.Clamp(frame, index > 0 ? cues[index - 1].Frame + 1 : 0,
                            index + 1 < cues.Count ? cues[index + 1].Frame - 1 : frames - 1) / (frames - 1)),
                    }).IfNone(item.Cue)).Strict();
                return changed == keys.Cues ? unitIO : CameraMotion.ChangedKind(workspace, entry, keys with { Cues = changed });
            }).IfNone(unitIO));
        Lens<(CameraCue Cue, int Frame), Cue> timed = Lens<(CameraCue Cue, int Frame), Cue>.New(
            cue => new Cue.Point(Local(cue.Frame + 1)) { Role = cuts.Exists(cut => cut == cue.Frame) ? StyleRole.Accent : StyleRole.Mark },
            next => cue => next is Cue.Point point ? (cue.Cue, Exact(point.At) - 1) : cue);
        return new Timeline<(CameraCue Cue, int Frame)>(plane, edits, Identity, timed) {
            Playhead = Some(playhead.Focused(frame => Some(Local(frame)), (_, next) => Exact(next))),
            Guides = [new Guide(PhysicalAxis.Horizontal) {
                Format = Some<Func<float, string>>(at => Exact(at).ToString("N0", LocalText.Culture)),
            }],
            Face = Some<Func<(CameraCue Cue, int Frame), View>>(cue => {
                string name = label(cue.Cue.View, cue.Frame);
                return PanelLayout.Button(name, Conversions.Present(!playing, Seek(workspace.Document, entry, cue.Cue.Occurrence)), Some(name)) with {
                    Key = Identity(cue),
                    Views = [],
                    BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength(8f)), new Sizing.Fixed(new StyleLength(12f))),
                    Style = StyleRole.Flex,
                };
            }),
            TrackHeight = Some(new StyleLength(18f)),
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
        };
    }

    private static IO<QueuedRender> ReadEntry(RhinoDoc doc, Guid entry)
        => RenderQueue.Of(doc).Read.Bind(queue => IO.lift(queue.Head.Bind(held => held.Entries.Find(found => found.Id == entry))
            .ToFin(Fault.Of(RhinoReason.Missing, entry))));

    private static IO<Unit> Sought(RhinoDoc doc, QueuedRender entry, int frame)
        => from current in ReadEntry(doc, entry.Id)
           from same in IO.lift(Fault.Unless(current.Series == entry.Series, RhinoReason.Mismatched, entry.Id))
           from presented in Presented(doc, current, frame, showViewport: true)
           select presented;

    private static IO<Unit> Presented(RhinoDoc doc, QueuedRender entry, int frame, bool showViewport, bool record = true)
        => from shown in when(showViewport, entry.Camera(doc, frame).Bind(camera =>
               camera.Write(doc, new ViewportTarget.Active(), record: record).Map(unit))).As()
           from selected in Workspace.Write(doc, view => view with {
               Entry = Some(entry.Id),
               Moment = frame,
               CameraFrame = Some((entry.Id, frame)),
               ShowViewport = showViewport,
               PinnedPrints = view.Entry == Some(entry.Id) ? view.PinnedPrints : [],
               PinnedGrade = view.PinnedGrade.Filter(_ => view.Entry == Some(entry.Id)),
           })
           select unit;

    internal static Seq<(CameraCue Cue, int Frame)> Schedule(Option<AnimationSeries> series)
        => series.Bind(static value => value.Sequence.Kind is AnimationKind.Keyframes keys ? keys.Schedule(value.Count).ToOption() : None).IfNone([]);

    internal static IO<Unit> Retimed(RhinoDoc doc, QueuedRender before, AnimationSeries after)
        => when(before.Series.ForAll(prior => prior.Sequence != after.Sequence || prior.Opening != after.Opening),
            Navigate(doc, Workspace.ViewOf(doc).Read.Bind(current => current.Head.Bind(view => view.CameraFrame.Filter(frame => frame.Entry == before.Id && view.Entry == Some(before.Id))
                              .Map(held => {
                                  int next = Schedule(before.Series).Find(cue => cue.Frame == held.Frame)
                                      .Bind(prior => Schedule(Some(after)).Find(cue => cue.Cue.Occurrence == prior.Cue.Occurrence))
                                      .Map(static cue => cue.Frame).IfNone(() => int.Clamp(held.Frame, 0, after.Count - 1));
                                  return Presented(doc, before with { Series = Some(after) }, next, view.ShowViewport, record: false);
                              })).IfNone(unitIO)), background: false)).As();

    internal static IO<Unit> Seek(RhinoDoc doc, QueuedRender entry, int frame)
        => Navigate(doc, Sought(doc, entry, frame));

    internal static IO<Unit> Seek(RhinoDoc doc, QueuedRender entry, Guid occurrence)
        => Navigate(doc, from current in ReadEntry(doc, entry.Id)
                         from frame in IO.lift(Schedule(current.Series).Find(cue => cue.Cue.Occurrence == occurrence)
                             .ToFin(Fault.Of(RhinoReason.Missing, occurrence)))
                         from shown in Presented(doc, current, frame.Frame, showViewport: true)
                         select shown);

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

    private static string LoopName(CameraLoop loop) => Wording.Write(LocalText.Culture, loop switch {
        CameraLoop.Once => "Camera.PlayOnce",
        CameraLoop.Repeat => "Camera.PlayRepeat",
        CameraLoop.PingPong => "Camera.PlayPingPong",
    });

    internal static IO<Unit> Play(Workspace workspace, QueuedRender entry, AnimationSeries series)
        => Navigate(workspace.Document, Playing(workspace, entry, series).OnMainThread);

    private static IO<Unit> Playing(Workspace workspace, QueuedRender entry, AnimationSeries series) {
        RhinoDoc doc = workspace.Document;
        StateSource<WorkspaceView> view = Workspace.ViewOf(doc);
        return (from allowed in IO.lift(Fault.Unless(workspace.CanRender, RhinoReason.Declined, entry.Id))
                from camera in entry.Camera(doc)
                from motion in entry.Motion(doc, series, camera)
                let lease = new CameraPlayback(entry.Id, motion.Map(entry.OutputCamera))
                let start = workspace.View.CameraFrame.Filter(frame => frame.Entry == entry.Id && frame.Frame < lease.Motion.Count - 1)
                    .Map(held => lease.Motion.Track.Length * lease.Motion.Share(held.Frame))
                from acquired in Scopes.Acquired(view.Write(new Commit<WorkspaceView>("", state =>
                    Fault.Unless(state.Entry == Some(lease.Entry), RhinoReason.Mismatched, lease.Entry)
                        .Map(_ => state with { CameraPlayback = Some(lease), ShowViewport = true }))).Map(_ => lease),
                    held => Workspace.Write(doc, state => state.CameraPlayback == Some(held) ? state with { CameraPlayback = None } : state))
                from playing in new CameraMove(new ViewportTarget.Active(), _ => lease.Motion.Track) {
                    Clock = DarkroomPlugIn.Clock,
                    FrameRate = series.Rate,
                    Speed = workspace.View.CameraSpeed,
                    Start = start,
                    Loop = workspace.View.CameraLoop,
                    Rejoin = new CameraRejoin(PanelInterface.Move.Length) { Easing = PanelInterface.Move.Easing },
                    Returns = true,
                    Shown = time => acquired.Presented.SwapIO(_ => lease.Motion.Index(time / lease.Motion.Track.Length)).Map(unit),
                }.Drive(doc)
                from moving in acquired.Moving.SwapIO(_ => Some(playing))
                from ended in playing.Completed
                select ended).Bracket();
    }
}
