using Darkroom.Interface.Views;
using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using Darkroom.Queue.Planning;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rasm.Traversals;
using Rhino.Display;
using Rhino;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;

namespace Darkroom.Interface.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record KeyPlanCamera(Option<Guid> Entry, Vector2 Position, Vector2 Direction, Seq<Vector2> Field, GradientShape Fade, CameraView Camera) {
    internal Option<double> HorizontalAngle => Camera.HorizontalFieldOfView;
}

internal sealed record KeyPlanCue(CameraCue Cue, int Frame, Point3d Eye, Vector2 Position);
internal sealed record KeyPlanTrace(bool Aim, Seq<Point3d> World, Seq<Vector2> Plan);

internal sealed record KeyPlanSnapshot(Option<ReadOnlyMemory<byte>> Lines, Seq<KeyPlanCamera> Cameras, DocumentUnits Units) {
    internal Seq<KeyPlanTrace> Tracks { get; init; }
    internal Seq<KeyPlanCue> Cues { get; init; }
    internal Option<double> ModelWidth { get; init; }
    internal bool NorthUp { get; init; }
    private Option<PlanProjection> Projection { get; init; }
    private Option<(Guid Entry, CameraTrack Track)> Selection { get; init; }

    internal Seq<int> Cuts(Guid entry) => Selection.Filter(held => held.Entry == entry).Map(static held => held.Track.CutFrames).IfNone([]);

    internal Seq<KeyPlanCamera> Displayed(DarkroomView view) {
        Option<KeyPlanCamera> current =
            from frame in view.CameraPlayback.Bind(live => live.Camera.Map(camera => (live.Entry, Camera: camera)))
                || (from held in Selection
                    from moment in view.CameraFrame.Filter(frame => frame.Entry == held.Entry)
                    from camera in held.Track.Frame(moment.Frame).ToOption()
                    select (held.Entry, Camera: camera))
            from plan in Projection
            select Projected(plan, Some(frame.Entry), In(frame.Camera, Units.Length));
        return current.Fold(Cameras, static (cameras, now) =>
            cameras.Map(station => station.Entry == now.Entry ? now : station).Strict());
    }

    // --- [CAPTURE]

    private sealed record Site(long Revision, DocumentUnits Units, Option<Rhino.Geometry.Plane> Compass, BoundingBox Model);
    internal sealed record Request((long Model, long Cameras) Revision, Seq<Source> Sources, Option<CameraView> Live, Option<Guid> Moving);
    internal sealed record Source(Guid Entry, RenderView View, Option<Guid> Id, Option<AnimationSeries> Motion, Option<CameraFraming> Framing, Option<Size> Pixels, Option<long> Projection);

    private sealed record Travel(Seq<(bool Aim, Seq<Point3d> Points)> Paths, Seq<(CameraCue Cue, int Frame, Point3d Eye)> Cues) {
        internal Travel Scaled(double scale) => scale is 1d ? this : new(
            Paths.Map(path => (path.Aim, path.Points.Map(point => point * scale).Strict())).Strict(),
            Cues.Map(cue => (cue.Cue, cue.Frame, cue.Eye * scale)).Strict());

        internal Seq<Point3d> Extents => Paths.Bind(static path => path.Points) + Cues.Map(static cue => cue.Eye);
    }

    private sealed class Cache {
        internal Atom<(long Generation, Option<(Request Key, KeyPlanSnapshot Plan)> Ready)> Plan { get; } = Atom(
            (Generation: 0L, Ready: Option<(Request Key, KeyPlanSnapshot Plan)>.None));
        internal Atom<Option<Site>> Site { get; } = Atom(Option<Site>.None);
        internal Atom<Option<(CameraView Camera, long Revision, ReadOnlyMemory<byte> Lines)>> Lines { get; } = Atom(Option<(CameraView Camera, long Revision, ReadOnlyMemory<byte> Lines)>.None);
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Cache> s_plans = [];
    internal static Size Points { get; } = new(276, 184);
    internal static Size Pixels { get; } = new(Points.Width * 2, Points.Height * 2);
    internal static Factor Aspect { get; } = Factor.Clamped((float)Points.Width / Points.Height);

    private static float Reach => Points.Height / 8f;

    internal static Request KeyOf(DarkroomState room)
        => room.View.CameraPlayback.Bind(_ => For(room.Document).Plan.Value.Ready.Map(static held => held.Key))
            .IfNone(() => new Request(room.Picture.PlanRevision, room.Queue.Entries.Map(entry => new Source(
                entry.Id, entry.View, entry.SourceId, entry.Series.Filter(static series => series.Moves), entry.Framing,
                entry.Size is RenderSize.Fixed { Pixels: var pixels } ? Some(pixels) : None,
                entry.Opening.IsNone && entry.View is RenderView.Specific ? entry.SourceId.Bind(room.Picture.PlanPorts.Find) : None)).Strict(),
                room.Queue.Entries.IsEmpty ? room.View.ShowViewport ? room.Picture.LiveCamera || room.Picture.Frame.Map(static frame => frame.Camera)
                    : room.Picture.Frame.Map(static frame => frame.Camera) || room.Picture.LiveCamera
                    : room.Queue.Entries.Exists(static entry => entry.Opening.IsNone && entry.View is RenderView.Active) ? room.Picture.LiveCamera : None,
                room.Chosen.Filter(entry => entry.Series.Exists(static series => series.Moves)).Map(static entry => entry.Id)));

    internal static IO<KeyPlanSnapshot> Read(DarkroomState room, Request key) {
        Cache cache = For(room.Document);
        return cache.Plan.ValueIO.Bind(prior => prior.Ready.Filter(held => held.Key == key).Map(static held => IO.pure(held.Plan))
            .IfNone(() => from started in cache.Plan.SwapIO(static state => (state.Generation + 1L, state.Ready))
                          from plan in Capture(room, cache, key)
                          from published in cache.Plan.SwapIO(state => state.Generation == started.Generation ? (state.Generation, Some((key, plan))) : state)
                          select plan));
    }

    internal static Option<KeyPlanSnapshot> Held(DarkroomState room) => Held(room.Document, KeyOf(room));

    internal static Option<KeyPlanSnapshot> Held(RhinoDoc doc, Request key)
        => For(doc).Plan.Value.Ready.Filter(held => held.Key == key).Map(static held => held.Plan);

    private static Cache For(RhinoDoc doc) => s_plans.GetValue(doc, static _ => new());

    private static IO<KeyPlanSnapshot> Capture(DarkroomState room, Cache cache, Request key) {
        RhinoDoc doc = room.Document;
        long revision = key.Revision.Model;
        IO<Site> survey = cache.Site.ValueIO.Bind(found => found.Filter(site => site.Revision == revision)
            .Map(IO.pure).IfNone(() => ReadSite(doc, revision).Bind(site => cache.Site.SwapIO(prior =>
                prior.Exists(held => held.Revision > site.Revision) ? prior : Some(site)).Map(_ => site))));
        return from cameras in room.Queue.Entries.MapM(entry => Available(ReadCamera(doc, entry))
                   .Map(found => found.Map(camera => (Entry: Some(entry.Id), camera.View, camera.Track)))).Map(static rows => rows.Somes().Strict())
               from site in survey
               let units = site.Units
               let stations = cameras.Map(static row => (row.Entry, row.View))
               let located = (key.Sources.IsEmpty ? key.Live.Map(static camera => (Entry: Option<Guid>.None, View: camera)).ToSeq() : stations)
                   .Map(station => (station.Entry, Camera: In(station.View, units.Length))).Strict()
               let selected = from row in cameras.Find(row => row.Entry == key.Moving)
                              from track in row.Track
                              from entry in room.Chosen
                              select (entry.Id, Track: track.Map(entry.OutputCamera),
                                  Aim: entry.Series.Exists(static series => series.Sequence.Kind is AnimationKind.CameraAndTarget),
                                  row.View.Unit)
               let motion = selected.Map(held => Trace(held.Track, held.Aim).Scaled(Scale(held.Unit, units.Length))).IfNone(static () => new Travel([], []))
               let bounds = BoundingBox.Union(site.Model, new BoundingBox(located.Map(static row => row.Camera.Pose.Frame.Origin) + motion.Extents))
               from plan in IO.lift<Option<PlanProjection>>(() => bounds.IsValid
                   ? PlanProjection.Fit(site.Compass.IfNone(Rhino.Geometry.Plane.WorldXY), bounds, Pixels, units.Length,
                       units.Tolerances.Absolute, 1d / (1d - 2d * Reach / Points.Height)).Map(Some)
                   : Option<PlanProjection>.None)
               from drawn in plan.Traverse(projection => (site.Model.IsValid ? Available(DrawLines(doc, cache, projection.Camera, revision), report: true)
                   : IO.pure(Option<ReadOnlyMemory<byte>>.None)).Map(lines => Placed(projection, located, motion, site, lines) with { Selection = selected.Map(held => (held.Id, held.Track)) })).As()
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

    private static double Scale(LengthUnit from, LengthUnit to)
        => from == to || LengthUnit.IsNone(in from) || LengthUnit.IsNone(in to) ? 1d : LengthUnit.Scale(in from, in to);

    private static IO<ReadOnlyMemory<byte>> DrawLines(RhinoDoc doc, Cache cache, CameraView camera, long revision)
        => cache.Lines.ValueIO.Bind(prior => prior.Filter(held => held.Revision == revision && held.Camera.SameProjection(camera))
            .Map(static held => IO.pure(held.Lines)).IfNone(() =>
                from raster in FrameOverlay.Draw(doc, camera, DisplayModeDescription.ShadedId,
                    OverlayFeatures.Edges | OverlayFeatures.Curves | OverlayFeatures.SubDWires, new OverlayFormat.Coverage())
                from lines in IO.lift(raster.TryGetMemory(out Memory<byte> coverage)
                    ? Fin.Succ((ReadOnlyMemory<byte>)coverage) : Fault.Of(RhinoReason.Mismatched, camera.Pixels))
                from cached in cache.Lines.SwapIO(prior => prior.Exists(held => held.Revision > revision) ? prior : Some((camera, revision, lines)))
                select lines));

    private static IO<(CameraView View, Option<CameraTrack> Track)> ReadCamera(RhinoDoc doc, QueuedRender entry)
        => from opening in entry.Camera(doc)
           from track in entry.Series.Filter(static series => series.Moves).Map(series => Available(entry.Track(doc, series, opening)))
               .IfNone(static () => IO.pure(Option<CameraTrack>.None))
           from sized in IO.lift(entry.OutputCamera(track.Bind(static found => found.Frame(0).ToOption()).IfNone(opening)))
           select (sized, track);

    private static Travel Trace(CameraTrack track, bool aim) {
        int samples = int.Min(track.Count, Points.Width / 4);
        double end = int.Max(1, track.Count - 1);
        double[] cuts = [.. track.CutFrames.Map(frame => frame / end)];
        Seq<(CameraCue Cue, int Frame, CameraView Camera)> cues = track.Cues.Choose(cue => track.Frame(cue.Frame).ToOption()
            .Map(view => (cue.Cue, cue.Frame, view))).Strict();
        IEnumerable<(double At, Option<CameraView> Camera)> positions = cues.Map(cue => (cue.Frame / end, Some(cue.Camera)))
            .Concat(track.CutFrames.Bind(frame => Seq(frame - 1, frame)).Map(frame => (frame / end, track.Frame(frame).ToOption())))
            .Concat(Enumerable.Range(0, samples).Select(index => ((double)index / int.Max(1, samples - 1), Option<CameraView>.None)));
        Seq<(bool Aim, Seq<Point3d> Points)> paths = toSeq(positions.DistinctBy(static sample => sample.At).OrderBy(static sample => sample.At).GroupBy(Part))
            .Choose(group => toSeq(group).Traverse(sample => sample.Camera.Map<Fin<CameraView>>(static camera => camera).IfNone(() => track.At(sample.At))).As().ToOption())
            .Filter(static path => path.Count > 1)
            .Bind(path => Seq((Aim: false, Points: path.Map(static camera => camera.Pose.Frame.Origin).Strict()))
                + Conversions.Present(aim, (Aim: true, Points: path.Map(static camera => camera.Pose.Target).Strict())).ToSeq()).Strict();
        return new Travel(paths, cues.Map(static cue => (cue.Cue, cue.Frame, cue.Camera.Pose.Frame.Origin)).Strict());

        int Part((double At, Option<CameraView> Camera) sample)
            => System.Array.BinarySearch(cuts, sample.At) switch { < 0 and var missing => ~missing, var cut => cut + 1 };
    }

    private static KeyPlanSnapshot Placed(PlanProjection plan, Seq<(Option<Guid> Entry, CameraView Camera)> views, Travel motion,
        Site site, Option<ReadOnlyMemory<byte>> lines)
        => new(lines, views.Map(row => Projected(plan, row.Entry, row.Camera)).Strict(), site.Units) {
            Tracks = motion.Paths.Map(path => new KeyPlanTrace(path.Aim, path.Points,
                path.Points.Map(point => OnMap(plan.Project(point))).Strict())).Strict(),
            Cues = motion.Cues.Map(cue => new KeyPlanCue(cue.Cue, cue.Frame, cue.Eye, OnMap(plan.Project(cue.Eye)))).Strict(),
            ModelWidth = Some(plan.Camera.Window.Width), NorthUp = site.Compass.IsSome, Projection = Some(plan),
        };

    private static KeyPlanCamera Projected(PlanProjection plan, Option<Guid> entry, CameraView camera) {
        Vector2 origin = OnMap(plan.Project(camera.Pose.Frame.Origin));
        Vector2 direction = OnMap(plan.Project(camera.Pose.Target)) - origin;
        return (from frustum in camera.Frustum(new Interval(0d, camera.TargetDepth))
                from field in plan.Project(frustum)
                let outline = field.Outline.Map(OnMap).Strict()
                let near = OnMap(field.Near)
                let far = OnMap(field.Far)
                select new KeyPlanCamera(entry, origin, direction, outline, Faded(outline, near, far), camera))
            .IfFail(_ => new KeyPlanCamera(entry, origin, direction, [], new GradientShape.Radial(UnitPoint.Center), camera));
    }

    private static Vector2 OnMap(Point2d normalized)
        => new((float)(normalized.X * Points.Width), (float)(normalized.Y * Points.Height));

    private static GradientShape Faded(Seq<Vector2> outline, Vector2 near, Vector2 far) {
        Vector2 low = new(outline.Min(static at => at.X), outline.Min(static at => at.Y));
        Vector2 high = new(outline.Max(static at => at.X), outline.Max(static at => at.Y));
        Vector2 size = high - low;
        UnitPoint Point(Vector2 at) => UnitPoint.Clamped(new(size.X is > 0f ? (at.X - low.X) / size.X : 0.5f,
            size.Y is > 0f ? (at.Y - low.Y) / size.Y : 0.5f));
        UnitPoint from = Point(near);
        UnitPoint to = Point(far);
        return outline.Count < 3 || from == to || Vector2.DistanceSquared(near, far) < 1f
            ? new GradientShape.Radial(from) : new GradientShape.Axial(new UnitLine(from, to));
    }
}

// --- [PRESENTATION]

internal sealed record CameraPlan(DarkroomState Room) : View.Component {
    internal Option<Key> Hover { get; init; }
    internal static Sizing Width { get; } = new Sizing.Fixed(new Metric.Controls(2.5f));

    private static readonly PlotPlane s_plane = new PlotPlane.Cartesian(
        new Axis.Linear(AxisRange.Validated(0f, KeyPlanSnapshot.Points.Width).ThrowIfFail()),
        new Axis.Linear(AxisRange.Validated(KeyPlanSnapshot.Points.Height, 0f).ThrowIfFail()));
    private static readonly StyleRole s_coverage = new();
    private static readonly StyleRole s_station = new();
    private static readonly StyleRole s_cue = new();
    private static readonly StyleRole s_track = new();
    private static readonly Key s_liveStation = new Key.Named(nameof(KeyPlanCamera));
    private static readonly Marker s_ring = StationMarker(3.5f, static (path, set, center) => {
        path.AddCircle(center, center, center, SKPathDirection.Clockwise);
        path.AddCircle(center, center, center - 2f * set.Stem, SKPathDirection.CounterClockwise);
    });
    private static readonly Marker s_diamond = StationMarker(5f, static (path, set, center) =>
        path.AddPoly([new(center, 0f), new(set.Grid, center), new(center, set.Grid), new(0f, center)], close: true));
    private static readonly Seq<PathEffect> s_aimDash = [PathEffect.Dash.Validated([3f, 3f]).ThrowIfFail()];
    private const float StationReach = 8f;
    private static readonly ColorValue s_gray = new ColorValue.Relative(new ColorValue.Ink(Ink.Strong), ColourSpace.Oklab) {
        Scale = Vector256.Create(1d, 0d, 0d, 1d),
    };

    private static ColorValue Gray(float alpha) => s_gray with { Alpha = Fraction.Clamped(alpha) };

    public override View Drawn(Context context) {
        KeyPlanSnapshot.Request key = KeyPlanSnapshot.KeyOf(Room);
        (double light, _, _) = context.Theme.Over(Tier.Panel, None).Inked(Ink.Soft).GetRepresentation(ColourSpace.Oklab);
        return new LivePicture(new ItemPicture.Live((key, light), size => KeyPlanSnapshot.Read(Room, key)
            .Bind(snapshot => IO.lift(() => Painted(size, snapshot, light))))) {
            Presentation = Some<Func<Content<ImageSource>, View>>(content => content.Drawn(image =>
                KeyPlanSnapshot.Held(Room.Document, key).Map(snapshot => Drawn(image, snapshot, context.Theme.Timing.Tone)).IfNone(() => Backing(image)))),
            BoxSizing = BoxSizing == BoxSizing.Content
                ? new BoxSizing(Width, Sizing.Content) { Aspect = Some(KeyPlanSnapshot.Aspect) }
                : BoxSizing,
        };
    }

    private bool Chosen(KeyPlanCamera camera)
        => camera.Entry.IsNone || Room.View.Entry == camera.Entry;

    private View Drawn(ImageSource image, KeyPlanSnapshot snapshot, TimingCurve timing) {
        HashMap<Guid, QueuedRender> entries = toHashMap(Room.Queue.Entries.Map(static entry => (entry.Id, entry)));
        bool interactive = Behavior.Part.IsNone;
        Seq<KeyPlanCamera> all = snapshot.Displayed(Room.View);
        Seq<KeyPlanCamera> cameras = interactive ? all : (all.Find(Chosen) || all.Head).ToSeq();
        bool measured = Room.View.CameraFields && interactive;
        Seq<Pinned> coverage = measured
            ? Grouped(cameras.Filter(static camera => camera.Field.Count >= 2), static camera => (camera.Position, camera.Field),
                (camera, group) => Inked(camera, new Figure.Path(camera.Field) { Closed = camera.Field.Count >= 3 },
                    new Key.Named(nameof(Covered)).Under(KeyOf(camera)), s_coverage, Covered(camera, timing), BehaviorFor(camera, group, station: false)))
            : cameras.Bind(Direction);
        ViewStyle station = Station(timing);
        Seq<Pinned> stations = Grouped(cameras, static camera => Vector2.Round(camera.Position / 2f),
            (camera, group) => Inked(camera, new Figure.Points([camera.Position]) { Marker = Some(s_ring) },
                KeyOf(camera), s_station, station, BehaviorFor(camera, group, station: true)));
        Seq<Pinned> motion = interactive ? snapshot.Tracks.Map(path => Linework(path.Plan, path.Aim ? 0.42f : 0.76f,
            path.Aim ? s_aimDash : [])) : [];
        Seq<Pinned> cues = interactive && !snapshot.Cues.IsEmpty ? Room.Chosen.Map(entry => {
            Func<Guid, int, string> labels = CameraMotion.CueLabels(Room, entry);
            return snapshot.Cues.Map(cue => Cue(entry, cue, timing, labels(cue.Cue.View, cue.Frame),
                snapshot.Cues.Filter(peer => Vector2.DistanceSquared(peer.Position, cue.Position) <= StationReach * StationReach), labels));
        }).IfNone([]) : [];
        Seq<Pinned> legend = interactive ? Legend(snapshot, measured) : [];
        return new Layers(Backing(image), new Plotted(s_plane, coverage + motion + cues + stations + legend) {
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        }).Grown();

        Seq<Pinned> Grouped<T>(Seq<KeyPlanCamera> cameras, Func<KeyPlanCamera, T> key, Func<KeyPlanCamera, Seq<KeyPlanCamera>, Pinned> draw)
            => toSeq(from grouped in cameras.GroupBy(key)
                     let peers = toSeq(grouped).Strict()
                     let front = (peers.Find(Pointed) || peers.Find(Chosen)).IfNone(() => peers[0])
                     orderby Pointed(front) ? 2 : Chosen(front) ? 1 : 0
                     select draw(front, peers)).Strict();

        (Behavior Behavior, Accessible Spoken) BehaviorFor(KeyPlanCamera camera, Seq<KeyPlanCamera> group, bool station) {
            Option<QueuedRender> entry = camera.Entry.Bind(entries.Find);
            Seq<KeyPlanCamera> nearby = station ? cameras.Filter(other => Vector2.DistanceSquared(other.Position, camera.Position)
                <= StationReach * StationReach) : group;
            return interactive ? Inspection(camera, entry, nearby.Choose(other => other.Entry.Bind(entries.Find)
                .Map(queued => (Entry: queued, Camera: other))), snapshot.Units, station)
                : (Behavior.None, Accessible.Derived);
        }
    }

    private Seq<Pinned> Direction(KeyPlanCamera camera) {
        float length = camera.Direction.Length();
        return length > 0f && float.IsFinite(length) ? Lines(camera.Direction / length) : [];

        Seq<Pinned> Lines(Vector2 direction) {
            Vector2 across = new(-direction.Y, direction.X);
            float reach = KeyPlanSnapshot.Points.Height / 8f;
            Vector2 eye = camera.Position;
            Vector2 tip = eye + direction * reach;
            float alpha = Chosen(camera) || Pointed(camera) ? 0.76f : 0.42f;
            Seq<Pinned> sides = camera.HorizontalAngle.Match(
                Some: angle => {
                    (float sine, float cosine) = float.SinCos((float)angle / 2f);
                    Vector2 center = eye + direction * (reach * cosine);
                    Vector2 side = across * (reach * sine);
                    return Seq(Linework([center - side, eye, center + side], alpha));
                },
                None: () => {
                    Vector2 side = across * (reach / 4f);
                    return Seq(Linework([eye - side, tip - side], alpha), Linework([eye + side, tip + side], alpha));
                });
            Vector2 tick = direction * (reach / 5f);
            return sides.Add(Linework([tip - tick, tip], alpha));
        }
    }

    private Pinned Cue(QueuedRender entry, KeyPlanCue cue, TimingCurve timing, string caption,
        Seq<KeyPlanCue> nearby, Func<Guid, int, string> label) {
        bool active = Room.View.CameraFrame.Exists(frame => frame.Entry == entry.Id && frame.Frame == cue.Frame);
        Key key = CameraGuides.CueKey(entry, cue);
        return new(s_plane.Center, new Mark(new Figure.Points([cue.Position]) { Marker = Some(s_diamond) }) {
            Key = Some(key),
            Inspect = false,
            Style = MarkStyle(s_cue, Station(timing) with { Fills = Seq<Material>(new Material.Solid(Gray(0.58f))) }, active, Hover.Exists(held => held.Within(key))),
            Behavior = Behavior.None with {
                Part = Some<Part>(new Part.Press(_ => CameraGuides.Visit(Room, entry, cue, nearby, label))),
                Help = new Adaptive(_ => Note(caption)),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = caption },
        });
    }

    private static View Backing(ImageSource image)
        => new Image(image).Grown();

    private bool Pointed(KeyPlanCamera camera)
        => Hover.Exists(held => held.Within(KeyOf(camera)));

    private static Key KeyOf(KeyPlanCamera camera) => camera.Entry.Map(DarkroomInterface.KeyOf).IfNone(s_liveStation);

    private Pinned Inked(KeyPlanCamera camera, Figure figure, Key key, StyleRole role, ViewStyle style, (Behavior Behavior, Accessible Spoken) details)
        => new(s_plane.Center, new Mark(figure) {
            Key = Conversions.Present(Behavior.Part.IsNone, key),
            Inspect = false,
            Style = MarkStyle(role, style, Chosen(camera), Pointed(camera)),
            Behavior = details.Behavior,
            Spoken = details.Spoken,
        });

    private static Look MarkStyle(StyleRole role, ViewStyle style, bool chosen = false, bool hovered = false)
        => new(role) {
            States = toHashSet(Seq(Conversions.Present(chosen, StyleState.Chosen), Conversions.Present(hovered, StyleState.Hovered)).Somes()),
            Rules = new([(role, style)]),
        };

    private static ViewStyle Covered(KeyPlanCamera camera, TimingCurve timing) {
        ViewStyle Emphasis(float fill, float edge, float width)
            => new() {
                Fills = camera.Field.Count < 3 ? [] : Seq<Material>(new Material.Gradient(new ColorRamp.Smooth([
                    new Stop(Gray(fill), Fraction.MinValue),
                    new Stop(Gray(fill * 0.42f), Fraction.Half),
                    new Stop(Gray(0f), Fraction.MaxValue),
                ]), camera.Fade)),
                Strokes = Seq(new Stroke(new ColorValue.Relative(new ColorValue.Mixed(new ColorValue.Fill(), s_gray, Fraction.Clamped(edge)), ColourSpace.Oklab) {
                    Scale = Vector256.Create(1d, 0d, 0d, 0d), Offset = Vector256.Create(0d, 0d, 0d, 1d),
                })),
                Lengths = [(StyleLength.Stroke, new Metric.Stems(width))],
            };
        ViewStyle pointed = Emphasis(0.31f, 0.92f, 1.1f);
        return Emphasis(0.075f, 0.22f, 0.5f) with {
            States = [(StyleState.Chosen, Emphasis(0.2f, 0.68f, 0.85f)),
                (StyleState.Hovered, pointed), (StyleState.Focused, pointed)],
            Transition = timing,
        };
    }

    private static ViewStyle Station(TimingCurve timing) {
        static ViewStyle Ink(float alpha) => new() { Strokes = Seq(new Stroke(Gray(alpha))) };
        ViewStyle pointed = Ink(1f);
        return Ink(0.68f) with {
            Fills = Seq<Material>(),
            Lengths = [(StyleLength.Reach, new Metric.Points(StationReach))],
            States = [(StyleState.Chosen, Ink(0.87f)),
                (StyleState.Hovered, pointed), (StyleState.Focused, pointed)],
            Transition = timing,
        };
    }

    private static Marker StationMarker(float size, Action<SKPathBuilder, IconSet, float> shape) {
        IconSet set = IconSet.Lucide;
        using SKPathBuilder path = new();
        shape(path, set, set.Grid / 2f);
        using SKPath outline = path.Detach();
        return new(new Rasm.Skia.Media.Icon.Outlined(new Shape.Icon(set, Shape.Outlined.Validated(outline.ToSvgPathData()).ThrowIfFail())), size);
    }

    private static Pinned Linework(Seq<Vector2> points, float alpha, Seq<PathEffect> patterns = default)
        => new(s_plane.Center, new Mark(new Figure.Path(points)) {
            Inspect = false,
            Style = MarkStyle(s_track, ViewStyle.Unpainted with {
                Strokes = Seq(new Stroke(Gray(alpha)) { Patterns = patterns.IsEmpty ? [] : [patterns] }),
                Lengths = [(StyleLength.Stroke, new Metric.Stems(0.8f))],
            }),
        });

    private Seq<Pinned> Legend(KeyPlanSnapshot snapshot, bool measured) {
        const float Inset = 10f;
        const float Tick = 3f;
        float baseline = KeyPlanSnapshot.Points.Height - Inset;
        Seq<Pinned> compass = snapshot.NorthUp
            ? [new(new Vector2(Inset, Inset / 2f), Note(DarkroomWords.Write(LocalText.Culture, "Views.North"))) { Align = UnitPoint.Top },
                Linework([new(Inset - Tick, Inset * 2.5f), new(Inset, Inset * 2f), new(Inset + Tick, Inset * 2.5f)], 0.65f),
                Linework([new(Inset, Inset * 2f), new(Inset, Inset * 3f)], 0.65f)]
            : [];
        Pinned mode = new(new Vector2(KeyPlanSnapshot.Points.Width - Inset, baseline), PanelLayout.Button(
            DarkroomWords.Write(LocalText.Culture, measured ? "Views.CameraFields" : "Views.CameraDirections"),
            Some(DarkroomState.Write(Room.Document, static view => view with { CameraFields = !view.CameraFields })),
            Some(DarkroomWords.Write(LocalText.Culture, measured ? "Views.ShowCameraDirections" : "Views.ShowCameraFields")))) { Align = UnitPoint.BottomTrailing };
        return compass + Conversions.Present(!snapshot.Cameras.IsEmpty, mode).ToSeq() + (from width in snapshot.ModelWidth
                                                                                         where !LengthUnit.IsNone(snapshot.Units.Length)
                                                                                         from domain in AxisRange.Validated(0f, (float)width).ToOption()
                                                                                         from length in new Axis.Linear(domain).Ticks(0.18f).Find(static item => item.Major && item.Value > 0f)
                                                                                         let end = Inset + (float)(length.Value / width * KeyPlanSnapshot.Points.Width)
                                                                                         select Seq<Pinned>(
                                                                                             Linework([new(Inset, baseline - Tick), new(Inset, baseline), new(end, baseline), new(end, baseline - Tick)], 0.65f),
                                                                                             new(new Vector2(Inset, baseline - Tick * 2f), Note(snapshot.Units.Format(length.Value))) { Align = UnitPoint.BottomLeading }))
            .IfNone([]);
    }

    private (Behavior, Accessible) Inspection(KeyPlanCamera camera, Option<QueuedRender> entry,
        Seq<(QueuedRender Entry, KeyPlanCamera Camera)> group, DocumentUnits units, bool station) {
        string caption = DarkroomPanes.CameraName(Room, entry);
        IO<Unit> Visit(QueuedRender queued) => ViewRows.Stand(Room, queued,
            Room.View.CameraFrame.Filter(frame => frame.Entry == queued.Id).Map(static frame => frame.Frame), showViewport: true);
        Seq<(QueuedRender Entry, string Caption)> choices = group.Count < 2 ? [] : group.Map(choice => (choice.Entry, Caption(choice.Entry, choice.Camera))).Strict();
        System.Collections.Generic.HashSet<string> duplicates = choices.Map(static choice => choice.Caption).Duplicates(StringComparer.Ordinal).ToHashSet(StringComparer.Ordinal);
        Seq<(QueuedRender Entry, string Name)> names = toSeq(choices.IndexBy(static choice => choice.Caption, StringComparer.Ordinal))
            .Map(row => (row.item.Entry, Name: duplicates.Contains(row.item.Caption)
                ? string.Create(LocalText.Culture, $"{row.item.Caption} ({row.index + 1})") : row.item.Caption)).Strict();
        Seq<Command<Unit>> options = names.Map(choice => (Command<Unit>)Row.Run<Unit>(choice.Name, _ => Visit(choice.Entry)) with {
            Key = DarkroomInterface.KeyOf(choice.Entry.Id),
        }).Strict();
        string label = !choices.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Views.OverlappingCameras",
            ("count", choices.Count)) : caption;
        IO<Unit> Open(QueuedRender queued) => !choices.IsEmpty
            ? ViewRows.Chosen(Room, "Views.ChooseCamera", queued, group.Map(static choice => choice.Entry),
                candidate => new Item<QueuedRender>(names.Find(choice => choice.Entry.Id == candidate.Id).Map(static found => found.Name)
                    .IfNone(() => DarkroomPanes.CameraName(Room, Some(candidate)))) {
                    Note = group.Find(choice => choice.Entry.Id == candidate.Id).Map(choice => string.Join(" · ",
                        Details(choice.Camera, units, new QuantityFormat(LocalText.Culture)))),
                }, Visit)
            : Visit(queued);
        return (Behavior.None with {
            Part = entry.Map<Part>(queued => new Part.Press(_ => Open(queued))),
            Menu = options,
            Help = new Adaptive(context => new Flex(PhysicalAxis.Vertical, [
                new Text(label) { Role = TypeRole.Label }, .. Details(camera, units, context.Format).Map<View>(Note),
                .. options.Choose(static option => option.Name).Map<View>(Note),
            ]) { Gap = Gap.Inner }),
        }, station ? Accessible.Derived with { Role = entry.IsSome ? AccessRole.Button : AccessRole.Image, Label = label } : Accessible.Derived);

        string Caption(QueuedRender queued, KeyPlanCamera station) => string.Join(" · ", Seq(DarkroomWords.Write(LocalText.Culture, "Views.CameraEntry",
            ("view", DarkroomPanes.CameraName(Room, Some(queued))), ("size", ViewRows.SizeOf(queued.Size, Some(station.Camera)))))
            + queued.LookName(Room.Looks, Room.ActiveLook, Room.Stack).ToSeq());
    }

    private static Seq<string> Details(KeyPlanCamera located, DocumentUnits units, QuantityFormat format) {
        CameraView camera = located.Camera;
        double distance = camera.Pose.Frame.Origin.DistanceTo(camera.Pose.Target);
        string lens = located.HorizontalAngle.Map(angle => {
            (string figure, Option<string> unit) = format.Parts(new Notation.Angle { Places = Some(1) }, angle);
            return DarkroomWords.Write(format.Culture, "Views.CameraAngle", ("angle", unit.Fold(figure, static (text, symbol) => text + symbol)));
        }).IfNone(() => DarkroomWords.Write(format.Culture, "Views.CameraWidth", ("width", units.Format(camera.HorizontalWidth))));
        return [CameraRows.Projection(camera), lens,
            .. camera.EquivalentFocalLength.Map(focal => DarkroomWords.Write(format.Culture, "Views.CameraFocal",
                ("lens", format.Write(new Notation.Physical(UnitsNet.UnitKey.ForUnit(UnitsNet.Units.LengthUnit.Millimeter)) { Places = Some(1) }, focal.Meters.ToDouble())))).ToSeq(),
            DarkroomWords.Write(format.Culture, "Views.CameraTarget", ("distance", units.Format(distance)))];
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
