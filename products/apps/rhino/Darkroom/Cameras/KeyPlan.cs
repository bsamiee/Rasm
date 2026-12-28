using System.Drawing;
using System.Runtime.CompilerServices;
using Darkroom.Queue;
using Darkroom.Queue.Planning;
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
using SuperLinq;
using Wacton.Unicolour;

namespace Darkroom.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record KeyPlanCamera(Option<Guid> Entry, PlanCamera Placed) {
    internal CameraView Camera => Placed.Camera;
}

internal sealed record KeyPlanCue(CameraCue Cue, int Frame, Point3d Eye);

internal sealed record KeyPlanSnapshot(Option<ReadOnlyMemory<byte>> Lines, Seq<KeyPlanCamera> Cameras, DocumentUnits Units) {
    private sealed record Site(long Revision, DocumentUnits Units, Option<Rhino.Geometry.Plane> Compass, BoundingBox Model);

    internal sealed record Request((long Model, long Cameras) Revision, Seq<Source> Sources, Option<CameraView> Live, Option<Guid> Moving) {
        internal bool Steady { get; init; }
    }

    internal sealed record Source(Guid Entry, RenderView View, Option<Guid> Id, Option<AnimationSeries> Motion, Option<CameraFraming> Framing, Option<UnitRect> Subject, Option<Size> Pixels, Option<long> Projection);

    private sealed record Travel(Seq<PlanTrace> Paths, Seq<KeyPlanCue> Cues) {
        internal Seq<Point3d> Extents => Paths.Bind(static path => path.Points) + Cues.Map(static cue => cue.Eye);
    }

    private sealed class Cache {
        internal Atom<(long Generation, Option<(Request Key, KeyPlanSnapshot Plan)> Ready)> Plan { get; } = Atom(
            (Generation: 0L, Ready: Option<(Request Key, KeyPlanSnapshot Plan)>.None));
        internal Atom<Option<Site>> Site { get; } = Atom(Option<Site>.None);
        internal Atom<Option<(CameraView Camera, long Revision, ReadOnlyMemory<byte> Lines)>> Lines { get; } = Atom(Option<(CameraView Camera, long Revision, ReadOnlyMemory<byte> Lines)>.None);
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Cache> s_plans = [];
    private static readonly Key s_live = new Key.Named(nameof(KeyPlanCamera));
    internal static Size Points { get; } = new(276, 184);
    internal static Size Pixels { get; } = new(Points.Width * 2, Points.Height * 2);
    internal static Factor Aspect { get; } = Factor.Clamped((float)Points.Width / Points.Height);

    internal Seq<PlanTrace> Tracks { get; init; }
    internal Seq<KeyPlanCue> Cues { get; init; }
    internal bool NorthUp { get; init; }
    internal Option<PlanProjection> Projection { get; init; }
    private Option<(Guid Entry, CameraSequence Motion)> Selection { get; init; }

    internal Seq<int> Cuts(Guid entry) => Selection.Filter(held => held.Entry == entry).Map(static held => held.Motion.Cuts).IfNone([]);

    internal Seq<KeyPlanCamera> Displayed(WorkspaceView view) {
        Option<KeyPlanCamera> current =
            from frame in view.CameraPlayback.Bind(live => live.Camera.Map(camera => (live.Entry, Camera: camera)))
                || (from held in Selection
                    from moment in view.CameraFrame.Filter(frame => frame.Entry == held.Entry)
                    from camera in held.Motion.Frame(moment.Frame).ToOption()
                    select (held.Entry, Camera: camera))
            from plan in Projection
            select Projected(plan, Some(frame.Entry), In(frame.Camera, Units.Length));
        return current.Fold(Cameras, static (cameras, now) =>
            cameras.Map(station => station.Entry == now.Entry ? now : station).Strict());
    }

    private static float Reach => Points.Height / 8f;

    internal static Request KeyOf(Workspace workspace)
        => workspace.View.CameraPlayback.Bind(_ => For(workspace.Document).Plan.Value.Ready.Map(static held => held.Key))
            .IfNone(() => new Request(workspace.Picture.PlanRevision, workspace.Queue.Entries.Map(entry => new Source(
                entry.Id, entry.View, entry.SourceId, entry.Series.Filter(static series => series.Moves), entry.Framing, entry.Subject,
                entry.Size is RenderSize.Fixed { Pixels: var pixels } ? Some(pixels) : None,
                entry.Opening.IsNone && entry.View is RenderView.Specific ? entry.SourceId.Bind(workspace.Picture.PlanPorts.Find) : None)).Strict(),
                workspace.Queue.Entries.IsEmpty ? workspace.View.ShowViewport ? workspace.Picture.LiveCamera || workspace.Picture.Frame.Map(static frame => frame.Camera)
                    : workspace.Picture.Frame.Map(static frame => frame.Camera) || workspace.Picture.LiveCamera
                    : workspace.Queue.Entries.Exists(static entry => entry.Opening.IsNone && entry.View is RenderView.Active) ? workspace.Picture.LiveCamera : None,
                workspace.Chosen.Filter(entry => entry.Series.Exists(static series => series.Moves)).Map(static entry => entry.Id)) {
                Steady = workspace.View.PlanPath.Exists(held => workspace.View.Entry == Some(held.Entry)),
            });

    internal static IO<KeyPlanSnapshot> Read(Workspace workspace, Request key) {
        Cache cache = For(workspace.Document);
        return cache.Plan.ValueIO.Bind(prior => prior.Ready.Filter(held => held.Key == key).Map(static held => IO.pure(held.Plan))
            .IfNone(() => from started in cache.Plan.SwapIO(static state => (state.Generation + 1L, state.Ready))
                          from plan in Capture(workspace, cache, key)
                          from published in cache.Plan.SwapIO(state => state.Generation == started.Generation ? (state.Generation, Some((key, plan))) : state)
                          select plan));
    }

    internal static Option<KeyPlanSnapshot> Held(Workspace workspace) => Held(workspace.Document, KeyOf(workspace));

    internal static Option<KeyPlanSnapshot> Held(RhinoDoc doc, Request key)
        => For(doc).Plan.Value.Ready.Filter(held => held.Key == key || (key.Steady && held.Key.Steady)).Map(static held => held.Plan);

    private static Cache For(RhinoDoc doc) => s_plans.GetValue(doc, static _ => new());

    private static IO<KeyPlanSnapshot> Capture(Workspace workspace, Cache cache, Request key) {
        RhinoDoc doc = workspace.Document;
        long revision = key.Revision.Model;
        IO<Site> survey = cache.Site.ValueIO.Bind(found => found.Filter(site => site.Revision == revision)
            .Map(IO.pure).IfNone(() => ReadSite(doc, revision).Bind(site => cache.Site.SwapIO(prior =>
                prior.Exists(held => held.Revision > site.Revision) ? prior : Some(site)).Map(_ => site))));
        return from cameras in workspace.Queue.Entries.MapM(entry => Available(ReadCamera(doc, entry))
                   .Map(found => found.Map(camera => (Entry: Some(entry.Id), camera.View, camera.Motion)))).Map(static rows => rows.Somes().Strict())
               from site in survey
               let units = site.Units
               let stations = cameras.Map(static row => (row.Entry, row.View))
               let located = (key.Sources.IsEmpty ? key.Live.Map(static camera => (Entry: Option<Guid>.None, View: camera)).ToSeq() : stations)
                   .Map(station => (station.Entry, Camera: In(station.View, units.Length))).Strict()
               let selected = from row in cameras.Find(row => row.Entry == key.Moving)
                              from motion in row.Motion
                              from entry in workspace.Chosen
                              select (Entry: entry, Motion: motion.Map(entry.OutputCamera))
               let travel = selected.Map(held => Trace(held.Entry, held.Motion.Map(view => In(view, units.Length)))).IfNone(static () => new Travel([], []))
               let bounds = BoundingBox.Union(site.Model, new BoundingBox(located.Map(static row => row.Camera.Pose.Frame.Origin) + travel.Extents))
               from prior in cache.Plan.ValueIO
               let steady = prior.Ready.Filter(_ => key.Steady).Bind(static held => held.Plan.Projection).Filter(held => held.Camera.Unit == units.Length)
               from plan in steady.IsSome ? IO.pure(steady) : IO.lift(() => bounds.IsValid
                   ? PlanProjection.Fit(site.Compass.IfNone(Rhino.Geometry.Plane.WorldXY), bounds, Pixels, units.Length,
                       units.Tolerances.Absolute, 1d / (1d - 2d * Reach / Points.Height)).Map(Some)
                   : Option<PlanProjection>.None)
               from drawn in plan.Traverse(projection => (site.Model.IsValid ? Available(DrawLines(doc, cache, projection.Camera, revision), report: true)
                   : IO.pure(Option<ReadOnlyMemory<byte>>.None)).Map(lines => new KeyPlanSnapshot(lines, located.Map(row => Projected(projection, row.Entry, row.Camera)).Strict(), units) {
                       Tracks = travel.Paths,
                       Cues = travel.Cues,
                       NorthUp = site.Compass.IsSome,
                       Projection = Some(projection),
                       Selection = selected.Map(static held => (held.Entry.Id, held.Motion)),
                   })).As()
               select drawn.IfNone(() => new KeyPlanSnapshot(None, [], units));
    }

    private static IO<Option<T>> Available<T>(IO<T> read, bool report = false) where T : notnull
        => read.Map(Some) | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
            error => report ? IO.lift(() => Session.Failed(error)).Map(static _ => Option<T>.None) : IO.pure(Option<T>.None));

    private static IO<Site> ReadSite(RhinoDoc doc, long revision)
        => (from units in DocumentUnits.Read(doc)
            from anchor in EarthAnchor.Read(doc)
            from bounds in IO.lift(() => doc.Objects.BoundingBoxVisible)
            select new Site(revision, units, anchor.Map(static site => site.Compass).Filter(static plane => plane.IsValid), bounds)).OnMainThread;

    private static CameraView In(CameraView camera, LengthUnit unit) {
        LengthUnit source = camera.Unit;
        return source == unit || LengthUnit.IsNone(in source) || LengthUnit.IsNone(in unit) ? camera : camera.In(unit);
    }

    private static IO<ReadOnlyMemory<byte>> DrawLines(RhinoDoc doc, Cache cache, CameraView camera, long revision)
        => cache.Lines.ValueIO.Bind(prior => prior.Filter(held => held.Revision == revision && held.Camera.SameProjection(camera))
            .Map(static held => IO.pure(held.Lines)).IfNone(() =>
                from raster in LineWork.Coverage(doc, camera, DisplayModeDescription.ShadedId, OverlayFeatures.Edges | OverlayFeatures.Curves | OverlayFeatures.SubDWires)
                from lines in IO.lift(raster.TryGetMemory(out Memory<byte> coverage)
                    ? Fin.Succ((ReadOnlyMemory<byte>)coverage) : Fault.Of(RhinoReason.Mismatched, camera.Pixels))
                from cached in cache.Lines.SwapIO(prior => prior.Exists(held => held.Revision > revision) ? prior : Some((camera, revision, lines)))
                select lines));

    private static IO<(CameraView View, Option<CameraSequence> Motion)> ReadCamera(RhinoDoc doc, QueuedRender entry)
        => from opening in entry.Camera(doc)
           from motion in entry.Series.Filter(static series => series.Moves).Map(series => Available(entry.Motion(doc, series, opening)))
               .IfNone(static () => IO.pure(Option<CameraSequence>.None))
           from sized in IO.lift(entry.OutputCamera(motion.Bind(static found => found.Frame(0).ToOption()).IfNone(opening)))
           select (sized, motion);

    private static Travel Trace(QueuedRender entry, CameraSequence motion) {
        Seq<Seq<CameraView>> runs = motion.Track.Runs(int.Min(motion.Count, Points.Width / 4));
        return new Travel(Traced(static pose => pose.Frame.Origin, aim: false)
                + (entry.Series.Exists(static series => series.Sequence.Kind is AnimationKind.CameraAndTarget) ? Traced(static pose => pose.Target, aim: true) : []),
            CameraNavigation.Schedule(entry.Series).Choose(cue => motion.Frame(cue.Frame).ToOption()
                .Map(view => new KeyPlanCue(cue.Cue, cue.Frame, view.Pose.Frame.Origin))).Strict());

        Seq<PlanTrace> Traced(Func<CameraPose, Point3d> point, bool aim)
            => runs.Map(run => new PlanTrace(run.Map(view => point(view.Pose)).Strict(), aim)).Strict();
    }

    private static KeyPlanCamera Projected(PlanProjection plan, Option<Guid> entry, CameraView camera)
        => new(entry, plan.Place(entry.Map(PanelInterface.KeyOf).IfNone(s_live), camera, Points));
}

internal sealed record KeyPlan(Workspace Room) : View.Component {
    internal Option<Key> Hover { get; init; }
    internal Option<Bound<Seq<Point3d>>> Stations { get; init; }
    internal static Sizing Width { get; } = new Sizing.Fixed(new StyleLength { Controls = 2.5f });

    public override View Build(BuildContext context) {
        KeyPlanSnapshot.Request key = KeyPlanSnapshot.KeyOf(Room);
        (double light, _, _) = context.Theme.Over(Tier.Panel, None).Inked(Ink.Soft).GetRepresentation(ColourSpace.Oklab);
        return new LivePicture(new ItemPicture.Live((key, light), size => KeyPlanSnapshot.Read(Room, key)
            .Bind(snapshot => IO.lift(() => Painted(size, snapshot, light))))) {
            Presentation = Some<Func<Content<ImageSource>, View>>(content => content.Drawn(image =>
                (from snapshot in KeyPlanSnapshot.Held(Room.Document, key)
                 from projection in snapshot.Projection
                 select Drawn(image, snapshot, projection)).IfNone(() => new Image(image).Grown()))),
            BoxSizing = BoxSizing == BoxSizing.Content
                ? new BoxSizing(Width, Sizing.Content) { Aspect = Some(KeyPlanSnapshot.Aspect) }
                : BoxSizing,
        };
    }

    private View Drawn(ImageSource image, KeyPlanSnapshot snapshot, PlanProjection projection) {
        bool interactive = Behavior.Interaction.IsNone;
        Seq<KeyPlanCamera> all = snapshot.Displayed(Room.View);
        Seq<KeyPlanCamera> cameras = interactive ? all : (all.Find(IsChosen) || all.Head).ToSeq();
        HashMap<Key, KeyPlanCamera> located = toHashMap(cameras.Map(static camera => (camera.Placed.Key, camera)));
        HashMap<Key, KeyPlanCue> cues = interactive ? toHashMap(Room.Chosen.ToSeq().Bind(entry => snapshot.Cues.Map(cue => (CameraGuides.CueKey(entry, cue), cue)))) : [];
        return new CameraPlan(projection, KeyPlanSnapshot.Points, cameras.Map(static camera => camera.Placed).Strict()) {
            Model = Some(image),
            Traces = interactive ? snapshot.Tracks : [],
            Marks = toSeq(cues).Map(static row => new PlanMark(row.Key, row.Value.Eye)).Strict(),
            Stations = Stations,
            Fields = Room.View.CameraFields && interactive,
            Interactive = interactive,
            Hovered = Hover,
            Chosen = toHashSet(cameras.Filter(IsChosen).Map(static camera => camera.Placed.Key)
                + toSeq(cues).Filter(row => Room.View.CameraFrame.Exists(frame => Room.View.Entry == Some(frame.Entry) && frame.Frame == row.Value.Frame)).Map(static row => row.Key)),
            Described = (key, nearby) => (cues.Find(key).Bind(cue => Room.Chosen.Map(entry => Cue(entry, cue, nearby.Choose(peer => cues.Find(peer)).Strict())))
                || located.Find(key).Map(camera => Inspection(camera, nearby.Choose(peer => located.Find(peer)).Strict(), snapshot.Units)))
                .IfNone((Behavior.None, AccessibilityProperties.Empty)),
            North = Conversions.Present(interactive && snapshot.NorthUp, Wording.Write(LocalText.Culture, "Views.North")),
            Units = Conversions.Present(interactive, snapshot.Units),
            Corner = Conversions.Present(interactive && !snapshot.Cameras.IsEmpty, PanelLayout.Button(
                Wording.Write(LocalText.Culture, Room.View.CameraFields ? "Views.CameraFields" : "Views.CameraDirections"),
                Workspace.Write(Room.Document, static view => view with { CameraFields = !view.CameraFields }),
                Wording.Write(LocalText.Culture, Room.View.CameraFields ? "Views.ShowCameraDirections" : "Views.ShowCameraFields"))),
        };
    }

    private bool IsChosen(KeyPlanCamera camera) => camera.Entry.IsNone || Room.View.Entry == camera.Entry;

    private (Behavior, AccessibilityProperties) Cue(QueuedRender entry, KeyPlanCue cue, Seq<KeyPlanCue> nearby) {
        Func<Guid, int, string> label = CameraMotion.CueLabels(Room, entry);
        string caption = label(cue.Cue.View, cue.Frame);
        return (Behavior.None with {
            Interaction = Some<Interaction>(new Interaction.Press(_ => CameraGuides.Visit(Room, entry, cue, nearby, label))),
            Help = new Adaptive(_ => Note(caption)),
        }, new AccessibilityProperties { Role = AccessibilityRole.Button, Label = caption });
    }

    private (Behavior, AccessibilityProperties) Inspection(KeyPlanCamera camera, Seq<KeyPlanCamera> nearby, DocumentUnits units) {
        Option<QueuedRender> entry = Queued(camera);
        Seq<(QueuedRender Entry, KeyPlanCamera Camera)> group = nearby.Choose(other => Queued(other).Map(queued => (Entry: queued, Camera: other))).Strict();
        string caption = Overlays.CameraName(Room, entry);
        IO<Unit> Visit(QueuedRender queued) => ViewRows.Stand(Room, queued,
            Room.View.CameraFrame.Filter(frame => frame.Entry == queued.Id).Map(static frame => frame.Frame), showViewport: true);
        Seq<(QueuedRender Entry, string Caption)> choices = group.Count < 2 ? [] : group.Map(choice => (choice.Entry, Caption(choice.Entry, choice.Camera))).Strict();
        System.Collections.Generic.HashSet<string> duplicates = choices.Map(static choice => choice.Caption).Duplicates(StringComparer.Ordinal).ToHashSet(StringComparer.Ordinal);
        Seq<(QueuedRender Entry, string Name)> names = toSeq(choices.IndexBy(static choice => choice.Caption, StringComparer.Ordinal))
            .Map(row => (row.item.Entry, Name: duplicates.Contains(row.item.Caption)
                ? string.Create(LocalText.Culture, $"{row.item.Caption} ({row.index + 1})") : row.item.Caption)).Strict();
        Seq<Command<Unit>> options = names.Map(choice => (Command<Unit>)Row.Run<Unit>(choice.Name, _ => Visit(choice.Entry)) with {
            Key = PanelInterface.KeyOf(choice.Entry.Id),
        }).Strict();
        string label = !choices.IsEmpty ? Wording.Write(LocalText.Culture, "Views.OverlappingCameras",
            ("count", choices.Count)) : caption;
        IO<Unit> Open(QueuedRender queued) => !choices.IsEmpty
            ? ViewRows.Chosen(Room, "Views.ChooseCamera", queued, group.Map(static choice => choice.Entry),
                candidate => new Item<QueuedRender>(names.Find(choice => choice.Entry.Id == candidate.Id).Map(static found => found.Name)
                    .IfNone(() => Overlays.CameraName(Room, Some(candidate)))) {
                    Note = group.Find(choice => choice.Entry.Id == candidate.Id).Map(choice => string.Join(" · ",
                        Details(choice.Camera, units, new QuantityFormat(LocalText.Culture)))),
                }, Visit)
            : Visit(queued);
        return (Behavior.None with {
            Interaction = entry.Map<Interaction>(queued => new Interaction.Press(_ => Open(queued))),
            Menu = options,
            Help = new Adaptive(context => new Flex(PhysicalAxis.Vertical, [
                new Text(label) { Role = TypeRole.Label }, .. Details(camera, units, context.Format).Map<View>(Note),
                .. options.Choose(static option => option.Name).Map<View>(Note),
            ]) { Gap = Gap.Inner }),
        }, new AccessibilityProperties { Role = entry.IsSome ? AccessibilityRole.Button : AccessibilityRole.Image, Label = label });

        Option<QueuedRender> Queued(KeyPlanCamera located) => located.Entry.Bind(id => Room.Queue.Entries.Find(queued => queued.Id == id));

        string Caption(QueuedRender queued, KeyPlanCamera station) => string.Join(" · ", Seq(Wording.Write(LocalText.Culture, "Views.CameraEntry",
            ("view", Overlays.CameraName(Room, Some(queued))), ("size", ViewRows.SizeOf(queued.Size, Some(station.Camera)))))
            + queued.LookName(Room.Looks, Room.ActiveLook, Room.Stack).ToSeq());
    }

    private static Seq<string> Details(KeyPlanCamera located, DocumentUnits units, QuantityFormat format) {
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

    private static Text Note(string text) => new(text) { Role = TypeRole.Note };
}
