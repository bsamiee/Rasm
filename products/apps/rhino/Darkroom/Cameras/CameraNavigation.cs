using System.ComponentModel;
using System.Runtime.CompilerServices;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rhino;

namespace Darkroom.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CameraPlayback(Guid Entry, CameraSequence Motion) {
    internal Atom<int> Presented { get; } = Atom(-1);

    internal Atom<Option<MotionHandle>> Moving { get; } = Atom(Option<MotionHandle>.None);

    internal Option<CameraView> Camera => Presented.Value is >= 0 and var frame ? Motion.Frame(frame).ToOption() : None;

    internal IO<Unit> Held(Func<MotionHandle, IO<Unit>> change) => Moving.ValueIO.Bind(held => held.Traverse(motion => change(motion)).As()).Map(static _ => unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraNavigation {
    private static readonly ConditionalWeakTable<RhinoDoc, LatestWork> s_moves = [];
    private static readonly SliderStyle s_frames = new() { Caption = CaptionPlace.Trailing, Band = AxisRange.Validated(0.3f, 0.7f).ThrowIfFail() };

    internal static IO<Unit> Start(RhinoDoc doc, string message, IO<Unit> work)
        => IO.lift(() => ignore(Session.StartAsync(
            (work | @catch(static error => error.Is(Errors.Cancelled) || error.HasException<OperationCanceledException>(), static _ => unitIO)
                  | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => Notice.Toast(doc, error.Message))).Bracket(), Wording.Write(LocalText.Culture, message))));

    // --- [SETTINGS]

    private static readonly Property<WorkspaceView> s_speed = Row.Of<WorkspaceView, double>("Speed", static view => Some(view.CameraSpeed), static (view, speed) => view with { CameraSpeed = speed },
        static _ => new Domain<double>.Measured(new Scale(new Notation.Number { Suffix = "×" }).Within(0.25d, 4d) with {
            Detents = Seq(0.25d, 0.5d, 1d, 2d, 4d).Map(static at => new Detent(at, Wording.Write(LocalText.Culture, "Camera.SpeedOf", ("speed", at)))),
        })).Member;

    [Description("What a person sets on a preview. The panel, the command and a macro read it here")]
    internal static Seq<Property<WorkspaceView>> Settings { get; } = [
        s_speed, Row.Of<WorkspaceView, CameraLoop>("Loop", static view => Some(view.CameraLoop), static (view, loop) => view with { CameraLoop = loop }).Member,
    ];

    [Description("Writes a setting of the preview, and paces the one that runs")]
    internal static IO<Unit> Set(RhinoDoc doc, Func<WorkspaceView, Fin<WorkspaceView>> change)
        => from written in Workspace.ViewOf(doc).Write(new Commit<WorkspaceView>("", change))
           from views in Workspace.ViewOf(doc).Read
           from paced in views.Head.Bind(static view => view.CameraPlayback.Map(playback => playback.Held(motion => motion.Pace(view.CameraSpeed)))).IfNone(unitIO)
           select paced;

    // --- [ROWS]

    internal static Seq<View> Controls(Workspace workspace, QueuedRender entry, AnimationSeries series) {
        Option<CameraPlayback> preview = workspace.View.CameraPlayback.Filter(play => play.Entry == entry.Id);
        return [
            Frame(workspace, entry, series, preview),
            .. PanelLayout.Settings(workspace.View, preview.IsSome ? [s_speed] : Settings, PanelInterface.KeyOf(entry.Id), CameraRows.Words, RhinoQuantities.Of(workspace.Document),
                Some<Func<string, Func<WorkspaceView, Fin<WorkspaceView>>, IO<Unit>>>((_, change) => Set(workspace.Document, change))),
            preview.Match<View>(
                Some: lease => new View.Flex(PhysicalAxis.Horizontal,
                    CameraRows.Button("Camera.Pause", Navigate(workspace.Document, lease.Presented.ValueIO.Bind(frame => when(frame >= 0, Sought(workspace.Document, entry, frame)).As()))),
                    CameraRows.Button("Camera.Stop", Stop(workspace.Document))) { Gap = Gap.Inner },
                None: () => CameraRows.Button("Camera.Play", Play(workspace, entry, series))),
        ];
    }

    [Description("Frame a person stands at, counted from 1. While the move is previewed, a write jumps within it")]
    internal static Bound<int> Standing(Workspace workspace, QueuedRender entry, AnimationSeries series, Option<CameraPlayback> preview = default) {
        int frame = (preview.Map(static lease => lease.Presented.Value).Filter(static at => at >= 0)
            || workspace.View.CameraFrame.Filter(held => held.Entry == entry.Id).Map(static held => held.Frame)).IfNone(0);
        return Bound.OnCommit(new Key.Named("Camera.Frame").Under(PanelInterface.KeyOf(entry.Id)), Wording.Write(LocalText.Culture, "Camera.Frame"), int.Clamp(frame, 0, series.Count - 1) + 1,
            next => preview.Map(lease => lease.Held(motion => motion.Seek(lease.Motion.Track.Length * lease.Motion.Share(next - 1))))
                .IfNone(() => Seek(workspace.Document, entry, next - 1))) with {
            Domain = new Domain<int>.Measured(Scale.Count.Within(1d, int.Max(2, series.Count))),
        };
    }

    private static View.Flex Frame(Workspace workspace, QueuedRender entry, AnimationSeries series, Option<CameraPlayback> preview) {
        Bound<int> standing = Standing(workspace, entry, series, preview);
        int at = standing.Value.IfNone(1);
        string caption = Wording.Write(LocalText.Culture, "Camera.FrameOf", ("frame", at), ("frames", series.Count));
        return new View.Flex(PhysicalAxis.Vertical,
            series.Sequence.Kind is AnimationKind.Keyframes keys
                ? new View.Flex(PhysicalAxis.Vertical, PanelLayout.Line(caption, new Slider<int>(standing) { Kind = ControlKind.Text }), KeyTimeline(workspace, entry, keys, series.Count, standing, preview.IsSome)) {
                    Gap = Gap.Inner,
                }.Stretched(PhysicalAxis.Horizontal)
                : PanelLayout.Line(caption, new Slider<int>(standing) { Ends = true }.Styled(s_frames).Stretched(PhysicalAxis.Horizontal)),
            new View.Flex(PhysicalAxis.Horizontal,
                Step("Camera.PreviousFrame", Conversions.Present(at > 1, at - 2), "Refusal.First"),
                Step("Camera.NextFrame", Conversions.Present(at < series.Count, at), "Refusal.Last")) { Gap = Gap.Inner }) { Gap = Gap.Inner };

        View Step(string key, Option<int> frame, string end)
            => PanelLayout.Button(Wording.Write(LocalText.Culture, key),
                from still in guard<Error>(preview.IsNone, static () => Wording.Reason(LocalText.Culture, "Refusal.Camera.Playing")).ToFin()
                from next in frame.ToFin(Wording.Reason(LocalText.Culture, end))
                select Seek(workspace.Document, entry, next));
    }

    private static Timeline<ScheduledCue> KeyTimeline(Workspace workspace, QueuedRender entry, AnimationKind.Keyframes keys, int frames, Bound<int> playhead, bool playing) {
        Key key = new Key.Named(nameof(KeyTimeline)).Under(PanelInterface.KeyOf(entry.Id));
        SequenceDomain.Sampled domain = SequenceDomain.Sampled.Validated(int.Max(2, frames), first: 1).ThrowIfFail();
        SequenceCoordinates<int> numbers = domain.Indices<int>();
        Seq<int> cuts = KeyPlanSnapshot.Cuts(workspace, entry.Id);
        Seq<Lane<ScheduledCue>> lanes = [new Lane<ScheduledCue>(key, playhead.Name, Schedule(entry.Series)) { Locked = playing }];
        Key Identity(ScheduledCue cue) => PanelInterface.KeyOf(cue.Cue.Occurrence).Under(key);
        return new(domain.Track().ThrowIfFail(), playing
            ? Bound.ReadOnly(key, playhead.Name, lanes)
            : Bound.OnCommit(key, playhead.Name, lanes, next => next.Head.Map(lane => CameraMotion.Placed(workspace, entry, keys, lane.Items)).IfNone(unitIO)),
            Identity, numbers.Points(
                Lens<ScheduledCue, int>.New(static cue => cue.Frame + 1, static number => cue => cue with { Frame = number - 1 }),
                Some<Func<ScheduledCue, StyleRole>>(cue => cuts.Exists(cut => cut == cue.Frame) ? StyleRole.Accent : StyleRole.Mark))) {
            Domain = domain,
            Playhead = numbers.Playhead(playhead),
            SnapToCues = true,
            Face = Some<Func<ScheduledCue, View>>(cue => {
                IO<Unit> visit = Seek(workspace.Document, entry, cue.Cue.Occurrence);
                return Buttons.Pressable([], Conversions.Present<Interaction>(!playing, new Interaction.Press(_ => visit)),
                    new AccessibilityProperties { Label = CameraRows.CueLabel(workspace, entry, cue, "Camera.VisitCue") }, role: StyleRole.Flex) with {
                    Key = Identity(cue),
                    Width = new Sizing.Fixed(new StyleLength(8f)),
                    Height = new Sizing.Fixed(new StyleLength(12f)),
                };
            }),
            TrackHeight = Some(new StyleLength(18f)),
            Width = Sizing.Fill,
        };
    }

    // --- [STANDING]

    internal static Seq<ScheduledCue> Schedule(Option<AnimationSeries> series)
        => series.Bind(static value => value.Sequence.Kind is AnimationKind.Keyframes keys ? keys.Schedule(value.Count).ToOption() : None).IfNone([]);

    private static IO<QueuedRender> ReadEntry(RhinoDoc doc, Guid entry)
        => ViewList.Of(doc).Read.Bind(queue => IO.lift(queue.Head.Bind(held => held.Entries.Find(found => found.Id == entry))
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

    // --- [MOVING]

    internal static IO<Unit> Navigate(RhinoDoc doc, IO<Unit> move, bool background = true) {
        IO<Unit> run = s_moves.GetOrCreateValue(doc).Run(move);
        return (background ? Start(doc, "Camera.Frame", run) : run).OnMainThread;
    }

    internal static IO<Unit> Stop(RhinoDoc doc) => s_moves.GetOrCreateValue(doc).Stop();

    internal static IO<Unit> Play(Workspace workspace, QueuedRender entry, AnimationSeries series)
        => Navigate(workspace.Document, Playing(workspace, entry, series).OnMainThread);

    private static IO<Unit> Playing(Workspace workspace, QueuedRender entry, AnimationSeries series) {
        RhinoDoc doc = workspace.Document;
        return (from allowed in IO.lift(Fault.Unless(workspace.CanRender, RhinoReason.Declined, entry.Id))
                from camera in entry.Camera(doc)
                from motion in entry.Motion(doc, series, camera)
                let lease = new CameraPlayback(entry.Id, motion.Map(entry.OutputCamera))
                let start = workspace.View.CameraFrame.Filter(frame => frame.Entry == entry.Id && frame.Frame < lease.Motion.Count - 1)
                    .Map(held => lease.Motion.Track.Length * lease.Motion.Share(held.Frame))
                from acquired in Scopes.Acquired(Workspace.ViewOf(doc).Write(new Commit<WorkspaceView>("", state =>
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
