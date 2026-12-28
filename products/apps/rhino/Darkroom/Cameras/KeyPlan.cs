using System.Drawing;
using System.Runtime.CompilerServices;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record KeyPlanCue(ScheduledCue Stop, Point3d Eye) {
    internal Key KeyIn(QueuedRender entry) => PanelInterface.KeyOf(Stop.Cue.Occurrence).Under(new Key.Named(nameof(KeyPlanCue)).Under(PanelInterface.KeyOf(entry.Id)));

    internal IO<Unit> Visit(Workspace workspace, QueuedRender entry, Seq<KeyPlanCue> nearby) {
        IO<Unit> Seek(KeyPlanCue cue) => CameraNavigation.Seek(workspace.Document, entry, cue.Stop.Cue.Occurrence);
        return nearby.Count > 1
            ? ViewRows.Chosen(workspace, "Camera.ChooseCue", this, nearby, choice => new Item<KeyPlanCue>(CameraRows.CueLabel(workspace, entry, choice.Stop)), Seek)
            : Seek(this);
    }
}

internal sealed record KeyPlanSnapshot(KeyPlanSnapshot.Site Model, Option<PlanProjection> Projection, Seq<PlanCamera> Cameras) {
    internal sealed record Site(DocumentUnits Units, Option<Rhino.Geometry.Plane> Compass, BoundingBox Bounds);

    internal sealed record Request((long Model, long Cameras) Revision, Seq<(QueuedRender View, Option<long> Port)> Views, Option<CameraView> Live, Option<Guid> Moving) {
        internal bool Steady { get; init; }
    }

    private sealed record Plans(long Asked, Option<(long Order, Request Key, KeyPlanSnapshot Plan)> Ready);

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Plans>> s_plans = [];
    private static readonly Key s_live = new Key.Named(nameof(PlanCamera));
    internal static Size Points { get; } = new(276, 184);
    internal static Size Pixels { get; } = new(Points.Width * 2, Points.Height * 2);
    internal static Factor Aspect { get; } = Factor.Clamped((float)Points.Width / Points.Height);

    internal Option<ReadOnlyMemory<byte>> Lines { get; init; }
    internal Seq<PlanTrace> Tracks { get; init; }
    internal Seq<KeyPlanCue> Cues { get; init; }
    private Option<(QueuedRender Entry, CameraSequence Motion)> Selection { get; init; }

    // --- [READINGS]

    internal static Key KeyOf(Option<Guid> entry) => entry.Map(PanelInterface.KeyOf).IfNone(s_live);

    internal static Seq<int> Cuts(Workspace workspace, Guid entry)
        => Held(workspace).Bind(static plan => plan.Selection).Filter(held => held.Entry.Id == entry).Map(static held => held.Motion.Cuts).IfNone([]);

    internal Seq<PlanCamera> Displayed(WorkspaceView view)
        => (from frame in view.CameraPlayback.Bind(static live => live.Camera.Map(camera => (live.Entry, Camera: camera)))
                || (from held in Selection
                    from moment in view.CameraFrame.Filter(frame => frame.Entry == held.Entry.Id)
                    from camera in held.Motion.Frame(moment.Frame).ToOption()
                    select (Entry: held.Entry.Id, Camera: camera))
            from plan in Projection
            select Placed(plan, KeyOf(frame.Entry), frame.Camera))
            .Fold(Cameras, static (cameras, now) => cameras.Map(camera => camera.Key == now.Key ? now : camera).Strict());

    internal static Request RequestOf(Workspace workspace)
        => workspace.View.CameraPlayback.Bind(_ => PlansOf(workspace.Document).Value.Ready.Map(static held => held.Key))
            .IfNone(() => new Request(workspace.Picture.PlanRevision, workspace.Queue.Entries.Map(entry => (
                View: new QueuedRender(entry.Id, entry.View) {
                    SourceId = entry.SourceId, Series = entry.Series.Filter(static series => series.Moves), Framing = entry.Framing, Subject = entry.Subject, Size = entry.Size,
                },
                Port: entry.Opening.IsNone && entry.View is RenderView.Specific ? entry.SourceId.Bind(workspace.Picture.PlanPorts.Find) : None)).Strict(),
                workspace.Queue.Entries.IsEmpty ? workspace.View.ShowViewport ? workspace.Picture.LiveCamera || workspace.Picture.Frame.Map(static frame => frame.Camera)
                    : workspace.Picture.Frame.Map(static frame => frame.Camera) || workspace.Picture.LiveCamera
                    : workspace.Queue.Entries.Exists(static entry => entry.Opening.IsNone && entry.View is RenderView.Active) ? workspace.Picture.LiveCamera : None,
                workspace.Chosen.Filter(entry => entry.Series.Exists(static series => series.Moves)).Map(static entry => entry.Id)) {
                Steady = workspace.View.PlanPath.Exists(held => workspace.View.Entry == Some(held.Entry)),
            });

    internal static Option<KeyPlanSnapshot> Held(Workspace workspace) => Held(workspace.Document, RequestOf(workspace));

    internal static Option<KeyPlanSnapshot> Held(RhinoDoc doc, Request key)
        => PlansOf(doc).Value.Ready.Filter(held => held.Key == key || (key.Steady && held.Key.Steady)).Map(static held => held.Plan);

    internal static IO<KeyPlanSnapshot> Read(Workspace workspace, Request key) {
        Atom<Plans> plans = PlansOf(workspace.Document);
        return plans.ValueIO.Bind(held => held.Ready.Filter(ready => ready.Key == key).Map(static ready => IO.pure(ready.Plan))
            .IfNone(() => from asked in plans.SwapIO(static state => state with { Asked = state.Asked + 1L })
                          from plan in Captured(workspace, key, asked.Ready.Map(static ready => (ready.Key, ready.Plan)))
                          from published in plans.SwapIO(state => state.Ready.Exists(ready => ready.Order > asked.Asked) ? state : state with { Ready = Some((asked.Asked, key, plan)) })
                          select plan));
    }

    private static Atom<Plans> PlansOf(RhinoDoc doc) => s_plans.GetValue(doc, static _ => Atom(new Plans(0L, None)));

    // --- [CAPTURE]

    private static IO<KeyPlanSnapshot> Captured(Workspace workspace, Request key, Option<(Request Key, KeyPlanSnapshot Plan)> prior) {
        RhinoDoc doc = workspace.Document;
        Option<KeyPlanSnapshot> kept = prior.Filter(held => held.Key.Revision.Model == key.Revision.Model).Map(static held => held.Plan);
        return from cameras in workspace.Queue.Entries.MapM(entry => Available(ReadCamera(doc, entry))).Map(static rows => rows.Somes().Strict())
               from site in kept.Match(Some: static plan => IO.pure(plan.Model), None: () => ReadSite(doc))
               let units = site.Units.Length
               let located = (key.Views.IsEmpty ? key.Live.Map(static camera => (Key: s_live, View: camera)).ToSeq()
                   : cameras.Map(static row => (Key: PanelInterface.KeyOf(row.Entry.Id), row.View))).Map(camera => (camera.Key, View: camera.View.In(units))).Strict()
               let selected = from row in cameras.Find(row => key.Moving == Some(row.Entry.Id))
                              from motion in row.Motion
                              select (row.Entry, Motion: motion.Map(view => row.Entry.OutputCamera(view).Map(sized => sized.In(units))))
               let tracks = selected.Map(static held => Tracked(held.Entry, held.Motion)).IfNone([])
               let cues = selected.Map(static held => CameraNavigation.Schedule(held.Entry.Series).Choose(cue => held.Motion.Frame(cue.Frame).ToOption()
                   .Map(view => new KeyPlanCue(cue, view.Pose.Frame.Origin))).Strict()).IfNone([])
               let bounds = BoundingBox.Union(site.Bounds, new BoundingBox(located.Map(static row => row.View.Pose.Frame.Origin)
                   + tracks.Bind(static track => track.Points) + cues.Map(static cue => cue.Eye)))
               let steady = prior.Filter(_ => key.Steady).Bind(static held => held.Plan.Projection).Filter(held => held.Camera.Unit == units)
               from plan in steady.IsSome ? IO.pure(steady) : IO.lift(() => bounds.IsValid
                   ? PlanProjection.Fit(site.Compass.IfNone(Rhino.Geometry.Plane.WorldXY), bounds, Pixels, units, site.Units.Tolerances.Absolute).Map(Some)
                   : Option<PlanProjection>.None)
               from lines in plan.Filter(_ => site.Bounds.IsValid).Map(projection => DrawnLines(doc, projection.Camera, kept))
                   .IfNone(static () => IO.pure(Option<ReadOnlyMemory<byte>>.None))
               select new KeyPlanSnapshot(site, plan, plan.ToSeq().Bind(projection => located.Map(row => Placed(projection, row.Key, row.View))).Strict()) {
                   Lines = lines, Tracks = tracks, Cues = cues, Selection = selected,
               };
    }

    private static IO<Option<T>> Available<T>(IO<T> read, bool report = false) where T : notnull
        => read.Map(Some) | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
            error => report ? IO.lift(() => Session.Failed(error)).Map(static _ => Option<T>.None) : IO.pure(Option<T>.None));

    private static IO<Site> ReadSite(RhinoDoc doc)
        => (from units in DocumentUnits.Read(doc)
            from anchor in EarthAnchor.Read(doc)
            from bounds in IO.lift(() => doc.Objects.BoundingBoxVisible)
            select new Site(units, anchor.Map(static site => site.Compass).Filter(static plane => plane.IsValid), bounds)).OnMainThread;

    private static IO<Option<ReadOnlyMemory<byte>>> DrawnLines(RhinoDoc doc, CameraView camera, Option<KeyPlanSnapshot> kept)
        => kept.Filter(held => held.Projection.Exists(shown => shown.Camera.SameProjection(camera))).Bind(static held => held.Lines).Match(
            Some: static drawn => IO.pure(Some(drawn)),
            None: () => Available(LineWork.Read(doc, camera, DisplayModeDescription.ShadedId, OverlayFeatures.Edges | OverlayFeatures.Curves | OverlayFeatures.SubDWires, static lines => lines.Alpha())
                .Bind(raster => IO.lift(raster.TryGetMemory(out Memory<byte> coverage)
                    ? Fin.Succ((ReadOnlyMemory<byte>)coverage) : Fault.Of(RhinoReason.Mismatched, camera.Pixels))), report: true));

    private static IO<(QueuedRender Entry, CameraView View, Option<CameraSequence> Motion)> ReadCamera(RhinoDoc doc, QueuedRender entry)
        => from opening in entry.Camera(doc)
           from motion in entry.Series.Filter(static series => series.Moves).Map(series => Available(entry.Motion(doc, series, opening)))
               .IfNone(static () => IO.pure(Option<CameraSequence>.None))
           from sized in IO.lift(entry.OutputCamera(motion.Bind(static found => found.Frame(0).ToOption()).IfNone(opening)))
           select (entry, sized, motion);

    private static Seq<PlanTrace> Tracked(QueuedRender entry, CameraSequence motion) {
        Seq<Seq<CameraView>> runs = motion.Track.Runs(int.Min(motion.Count, Points.Width / 4));
        return Traced(static pose => pose.Frame.Origin, aim: false)
            + (entry.Series.Exists(static series => series.Sequence.Kind is AnimationKind.CameraAndTarget) ? Traced(static pose => pose.Target, aim: true) : []);

        Seq<PlanTrace> Traced(Func<CameraPose, Point3d> point, bool aim)
            => runs.Map(run => new PlanTrace(run.Map(view => point(view.Pose)).Strict(), aim)).Strict();
    }

    private static PlanCamera Placed(PlanProjection plan, Key key, CameraView camera) => plan.Place(key, camera.In(plan.Camera.Unit), Points);
}

internal sealed record KeyPlan(Workspace Room) : View.Component {
    internal Option<Key> Hover { get; init; }
    internal Option<Bound<Seq<Point3d>>> Stations { get; init; }

    public override View Build(BuildContext context) {
        KeyPlanSnapshot.Request key = KeyPlanSnapshot.RequestOf(Room);
        (double light, _, _) = context.Theme.Over(Tier.Panel, None).Inked(Ink.Soft).GetRepresentation(ColourSpace.Oklab);
        return new LivePicture(new ItemPicture.Live((key, light), size => KeyPlanSnapshot.Read(Room, key)
            .Bind(snapshot => IO.lift(() => Painted(size, snapshot, light))))) {
            Presentation = Some<Func<Content<ImageSource>, View>>(content => content.Drawn(image =>
                (from snapshot in KeyPlanSnapshot.Held(Room.Document, key)
                 from projection in snapshot.Projection
                 select Drawn(image, snapshot, projection)).IfNone(() => new Image(image).Grown()))),
            BoxSizing = BoxSizing == BoxSizing.Content
                ? new BoxSizing(new Sizing.Fixed(new StyleLength { Controls = 2.5f }), Sizing.Content) { Aspect = Some(KeyPlanSnapshot.Aspect) }
                : BoxSizing,
        };
    }

    private View Drawn(ImageSource image, KeyPlanSnapshot snapshot, PlanProjection projection) {
        bool interactive = Behavior.Interaction.IsNone;
        DocumentUnits units = snapshot.Model.Units;
        Key chosen = KeyPlanSnapshot.KeyOf(Room.Chosen.Map(static entry => entry.Id));
        Seq<PlanCamera> all = snapshot.Displayed(Room.View);
        Seq<PlanCamera> cameras = interactive ? all : (all.Find(camera => camera.Key == chosen) || all.Head).ToSeq();
        HashMap<Key, PlanCamera> located = toHashMap(cameras.Map(static camera => (camera.Key, camera)));
        HashMap<Key, (QueuedRender Entry, KeyPlanCue Cue)> cues = interactive
            ? toHashMap(Room.Chosen.ToSeq().Bind(entry => snapshot.Cues.Map(cue => (cue.KeyIn(entry), (Entry: entry, Cue: cue))))) : [];
        return new CameraPlan(projection, KeyPlanSnapshot.Points, cameras) {
            Model = Some(image),
            Traces = interactive ? snapshot.Tracks : [],
            Marks = toSeq(cues).Map(static row => new PlanMark(row.Key, row.Value.Cue.Eye)).Strict(),
            Stations = Stations,
            Fields = Room.View.CameraFields && interactive,
            Interactive = interactive,
            Hovered = Hover,
            Chosen = toHashSet(chosen.Cons(toSeq(cues).Filter(row => Room.View.CameraFrame == Some((row.Value.Entry.Id, row.Value.Cue.Stop.Frame))).Map(static row => row.Key))),
            Described = (key, nearby) => (cues.Find(key).Map(held => Cue(held.Entry, held.Cue, nearby.Choose(cues.Find).Map(static peer => peer.Cue).Strict()))
                || located.Find(key).Map(camera => Inspection(camera, nearby.Choose(located.Find).Strict(), units))).IfNone((Behavior.None, AccessibilityProperties.Empty)),
            North = Conversions.Present(interactive && snapshot.Model.Compass.IsSome, Wording.Write(LocalText.Culture, "Views.North")),
            Units = Conversions.Present(interactive, units),
            Corner = Conversions.Present(interactive && !snapshot.Cameras.IsEmpty, PanelLayout.Button(
                Wording.Write(LocalText.Culture, Room.View.CameraFields ? "Views.CameraFields" : "Views.CameraDirections"),
                Workspace.Write(Room.Document, static view => view with { CameraFields = !view.CameraFields }),
                Wording.Write(LocalText.Culture, Room.View.CameraFields ? "Views.ShowCameraDirections" : "Views.ShowCameraFields"))),
        };
    }

    private (Behavior, AccessibilityProperties) Cue(QueuedRender entry, KeyPlanCue cue, Seq<KeyPlanCue> nearby) {
        string caption = CameraRows.CueLabel(Room, entry, cue.Stop);
        return (Behavior.None with {
            Interaction = Some<Interaction>(new Interaction.Press(_ => cue.Visit(Room, entry, nearby))),
            Help = PanelLayout.Note(caption),
        }, new AccessibilityProperties { Role = AccessibilityRole.Button, Label = caption });
    }

    private (Behavior, AccessibilityProperties) Inspection(PlanCamera camera, Seq<PlanCamera> nearby, DocumentUnits units) {
        Option<QueuedRender> entry = Queued(camera);
        Seq<(QueuedRender Entry, PlanCamera Camera, string Name)> group = nearby.Choose(peer => Queued(peer).Map(queued => (Entry: queued, Camera: peer, Name: Caption(queued, peer)))).Strict();
        Seq<(QueuedRender Entry, PlanCamera Camera, string Name)> choices = group.Count < 2 ? [] : group.Map((choice, index) =>
            group.Count(peer => string.Equals(peer.Name, choice.Name, StringComparison.Ordinal)) > 1
                ? choice with { Name = string.Create(LocalText.Culture, $"{choice.Name} ({index + 1})") } : choice).Strict();
        string label = choices.IsEmpty ? Overlays.CameraName(Room, entry) : Wording.Write(LocalText.Culture, "Views.OverlappingCameras", ("count", choices.Count));
        return (Behavior.None with {
            Interaction = entry.Map<Interaction>(queued => new Interaction.Press(_ => choices.Find(choice => choice.Entry.Id == queued.Id).Match(
                Some: first => ViewRows.Chosen(Room, "Views.ChooseCamera", first, choices, choice => new Item<(QueuedRender Entry, PlanCamera Camera, string Name)>(choice.Name) {
                    Note = string.Join(" · ", Details(choice.Camera, units, new QuantityFormat(LocalText.Culture))),
                }, choice => Visit(choice.Entry)),
                None: () => Visit(queued)))),
            Menu = choices.Map(choice => (Command<Unit>)Row.Run<Unit>(choice.Name, _ => Visit(choice.Entry)) with { Key = choice.Camera.Key }).Strict(),
            Help = new Adaptive(context => new Flex(PhysicalAxis.Vertical, [
                new Text(label) { Role = TypeRole.Label },
                .. (Details(camera, units, context.Format) + choices.Map(static choice => choice.Name)).Map<View>(PanelLayout.Note),
            ]) { Gap = Gap.Inner }),
        }, new AccessibilityProperties { Role = entry.IsSome ? AccessibilityRole.Button : AccessibilityRole.Image, Label = label });

        Option<QueuedRender> Queued(PlanCamera located) => Room.Queue.Entries.Find(queued => KeyPlanSnapshot.KeyOf(queued.Id) == located.Key);

        string Caption(QueuedRender queued, PlanCamera station) => string.Join(" · ", Seq(Wording.Write(LocalText.Culture, "Views.CameraEntry",
            ("view", Overlays.CameraName(Room, Some(queued))), ("size", ViewSettings.Named(queued.Size, Some(station.Camera)))))
            + queued.LookName(Room.Looks, Room.ActiveLook, Room.Stack).ToSeq());

        IO<Unit> Visit(QueuedRender queued) => ViewRows.Stand(Room, queued,
            Room.View.CameraFrame.Filter(frame => frame.Entry == queued.Id).Map(static frame => frame.Frame), showViewport: true);
    }

    private static Seq<string> Details(PlanCamera located, DocumentUnits units, QuantityFormat format) {
        CameraView camera = located.Camera;
        double distance = camera.Pose.Frame.Origin.DistanceTo(camera.Pose.Target);
        string lens = camera.HorizontalFieldOfView.Map(angle => {
            (string figure, Option<string> unit) = format.Parts(new Notation.Angle { Places = Some(1) }, angle);
            return Wording.Write(format.Culture, "Views.CameraAngle", ("angle", unit.Fold(figure, static (text, symbol) => text + symbol)));
        }).IfNone(() => Wording.Write(format.Culture, "Views.CameraWidth", ("width", units.Format(camera.HorizontalWidth))));
        return [CameraRows.Projection(camera), lens,
            .. camera.EquivalentFocalLength.Map(focal => Wording.Write(format.Culture, "Views.CameraFocal",
                ("lens", format.Write(new Notation.Physical(UnitsNet.UnitKey.ForUnit(UnitsNet.Units.LengthUnit.Millimeter)) { Places = Some(1) }, focal.Meters.ToDouble())))).ToSeq(),
            Wording.Write(format.Culture, "Views.CameraTarget", ("distance", units.Format(distance)))];
    }

    private static Fin<ImageSource> Painted(SKSizeI size, KeyPlanSnapshot snapshot, double light) {
        Rgb line = new Unicolour(ColourSpace.Oklab, light, 0d, 0d).Rgb;
        SKImageInfo info = new(size.Width, size.Height, SKColorType.Rgba8888, SKAlphaType.Premul);
        using SKSurface? surface = SKSurface.Create(info);
        surface?.Canvas.Clear(SKColors.Transparent);
        return from canvas in Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, info))
               from drawn in snapshot.Lines.Traverse(coverage => PaintLines(canvas.Canvas, size, coverage, line)).As()
               from image in Optional(canvas.Snapshot()).ToFin(Fault.Of(SkiaReason.Refused, info))
               select (ImageSource)new ImageSource.Still(image);
    }

    private static Fin<Unit> PaintLines(SKCanvas canvas, SKSizeI size, ReadOnlyMemory<byte> coverage, Rgb tone) {
        SKImageInfo mask = new(KeyPlanSnapshot.Pixels.Width, KeyPlanSnapshot.Pixels.Height, SKColorType.Alpha8, SKAlphaType.Premul);
        using SKImage? lines = SKImage.FromPixelCopy(mask, coverage.Span);
        using SKPaint paint = new() { IsAntialias = true, ColorF = new SKColorF((float)tone.R, (float)tone.G, (float)tone.B, 0.55f) };
        return Optional(lines).ToFin(Fault.Of(SkiaReason.Refused, mask)).Map(image => {
            canvas.DrawImage(image, SKRect.Create(size.Width, size.Height), new SKSamplingOptions(SKFilterMode.Linear), paint);
            return unit;
        });
    }
}
