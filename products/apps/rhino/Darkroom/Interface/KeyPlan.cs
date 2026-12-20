using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Darkroom.Queue;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Media;
using Rhino;
using Rhino.Display;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record KeyPlanCamera(Option<Guid> Entry, Vector2 Position, Seq<Vector2> Footprint, GradientShape Fade, CameraView Camera) {
    internal Option<double> HorizontalAngle => Camera.HorizontalFieldOfView;
}

internal sealed record KeyPlanCue(Guid View, int Frame, Point3d Eye, Vector2 Position);
internal sealed record KeyPlanTrace(bool Aim, Seq<Point3d> World, Seq<Vector2> Plan);

internal sealed record KeyPlanSnapshot(Option<ReadOnlyMemory<byte>> Lines, Seq<KeyPlanCamera> Cameras, DocumentUnits Units) {
    internal Seq<KeyPlanTrace> Tracks { get; init; }
    internal Seq<KeyPlanCue> Cues { get; init; }
    internal Option<double> ModelWidth { get; init; }
    internal bool NorthUp { get; init; }
    private Option<PlanProjection> Projection { get; init; }
    private Option<(Guid Entry, CameraTrack Track)> Selection { get; init; }

    internal Seq<KeyPlanCamera> Displayed(DarkroomView view)
        => (from frame in view.CameraPlayback.Bind(live => live.Camera.Map(camera => (live.Entry, Camera: camera)))
                || (from held in Selection
                    from moment in view.CameraFrame.Filter(frame => frame.Entry == held.Entry)
                    from camera in held.Track.Frame(moment.Frame).ToOption()
                    select (held.Entry, Camera: camera))
            from plan in Projection
            let now = Projected(plan, Some(frame.Entry), In(frame.Camera, Units.Length))
            select Cameras.Map(station => station.Entry == now.Entry ? now : station).Strict()).IfNone(Cameras);

    // --- [CAPTURE]

    private sealed record Site(long Revision, DocumentUnits Units, Option<Rhino.Geometry.Plane> Compass, BoundingBox Model);
    private sealed record Travel(Seq<(bool Aim, Seq<Point3d> Points)> Paths, Seq<(Guid View, int Frame, Point3d Eye)> Cues);
    private sealed record Station(CameraView View, Option<(CameraTrack Track, Travel Motion)> Travel);
    private sealed record PlanReading(long Generation, Option<(object Key, KeyPlanSnapshot Plan)> Ready);

    private sealed class Cache {
        internal Atom<PlanReading> Plan { get; } = Atom(new PlanReading(0L, None));
        internal Atom<Option<Site>> Site { get; } = Atom(Option<Site>.None);
        internal Atom<Option<(CameraView Camera, long Revision, ReadOnlyMemory<byte> Lines)>> Lines { get; } = Atom(Option<(CameraView Camera, long Revision, ReadOnlyMemory<byte> Lines)>.None);
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Cache> s_plans = [];
    internal static Size Points { get; } = new(276, 184);
    internal static Size Pixels { get; } = new(Points.Width * 2, Points.Height * 2);
    internal static Factor Aspect { get; } = Factor.Clamped((float)Points.Width / Points.Height);

    private static float Reach => Points.Height / 8f;

    private static Option<CameraView> Current(DarkroomState room)
        => room.View.ShowViewport ? room.Picture.LiveCamera || room.Picture.Frame.Map(static frame => frame.Camera)
            : room.Picture.Frame.Map(static frame => frame.Camera) || room.Picture.LiveCamera;

    internal static object KeyOf(DarkroomState room)
        => room.View.CameraPlayback.Bind(_ => For(room.Document).Plan.Value.Ready.Map(static held => held.Key))
            .IfNone(() => (room.Picture.PlanRevision,
                room.Queue.Entries.Map(entry => (entry.Id, entry.View, entry.SourceId, entry.Series, entry.Framing, Size: FixedPixels(entry.Size),
                    Projection: entry.Opening.IsNone && entry.View is RenderView.Specific ? entry.SourceId.Bind(room.Picture.PlanPorts.Find) : None)).Strict(),
                room.Queue.Entries.IsEmpty ? Current(room)
                    : room.Queue.Entries.Exists(static entry => entry.Opening.IsNone && entry.View is RenderView.Active) ? room.Picture.LiveCamera : None,
                room.Chosen.Filter(entry => entry.Series.Exists(static series => series.Moves)).Map(static entry => entry.Id)));

    internal static IO<KeyPlanSnapshot> Read(DarkroomState room, object key) {
        Cache cache = For(room.Document);
        return cache.Plan.ValueIO.Bind(prior => prior.Ready.Filter(held => Equals(held.Key, key)).Map(static held => IO.pure(held.Plan))
            .IfNone(() => from started in cache.Plan.SwapIO(state => state with { Generation = state.Generation + 1L })
                          from plan in Capture(room, cache)
                          from published in cache.Plan.SwapIO(state => state.Generation == started.Generation
                              ? state with { Ready = Some((key, plan)) } : state)
                          select plan));
    }

    internal static Option<KeyPlanSnapshot> Held(DarkroomState room) => Held(room.Document, KeyOf(room));

    internal static Option<KeyPlanSnapshot> Held(RhinoDoc doc, object key)
        => For(doc).Plan.Value.Ready.Filter(held => Equals(held.Key, key)).Map(static held => held.Plan);

    private static Cache For(RhinoDoc doc) => s_plans.GetValue(doc, static _ => new());

    private static IO<KeyPlanSnapshot> Capture(DarkroomState room, Cache cache) {
        long revision = room.Picture.PlanRevision.Model;
        return from cameras in room.Queue.Entries.MapM(entry => (ReadCamera(room, entry).Map(Some)
                   | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<Station>.None)))
                   .Map(found => found.Map(camera => (Entry: Some(entry.Id), Camera: camera)))).Map(static rows => rows.Somes().Strict())
               from site in cache.Site.ValueIO.Bind(found => found.Filter(site => site.Revision == revision)
                   .Map(IO.pure).IfNone(() => ReadSite(room.Document, revision)
                       .Bind((Site site) => cache.Site.SwapIO((Option<Site> _) => Some(site)).Map((Option<Site> _) => site))))
               let units = site.Units
               let stations = cameras.Map(static row => (row.Entry, row.Camera.View))
               let located = (room.Queue.Entries.IsEmpty ? Current(room).Map(static camera => (Entry: Option<Guid>.None, View: camera)).ToSeq() : stations)
                   .Map(station => (station.Entry, Camera: In(station.View, units.Length))).Strict()
               let selected = cameras.Find(row => row.Entry == room.View.Entry).Bind(row => row.Camera.Travel.Map(travel => (row.Camera.View.Unit, travel.Track, travel.Motion)))
               let motion = selected.Map(held => {
                   double scale = Scale(held.Unit, units.Length);
                   return new Travel(held.Motion.Paths.Map(path => (path.Aim, path.Points.Map(point => point * scale).Strict())).Strict(),
                       held.Motion.Cues.Map(cue => (cue.View, cue.Frame, cue.Eye * scale)).Strict());
               }).IfNone(static () => new Travel([], []))
               let box = BoundingBox.Union(site.Model, new BoundingBox(located.Map(static row => row.Camera.Pose.Frame.Origin)
                   + motion.Paths.Bind(static path => path.Points) + motion.Cues.Map(static cue => cue.Eye)))
               from plan in IO.lift<Option<PlanProjection>>(() => box.IsValid
                   ? PlanProjection.Fit(site.Compass.IfNone(Rhino.Geometry.Plane.WorldXY), box, Pixels, units.Length,
                       units.Tolerances.Absolute, 1d / (1d - 2d * Reach / Points.Height)).Map(Some)
                   : Option<PlanProjection>.None)
               from drawn in plan.Traverse(projection => (site.Model.IsValid ? DrawLines(room, cache, projection.Camera) : IO.pure(Option<ReadOnlyMemory<byte>>.None))
                   .Map(lines => Placed(projection, located, motion, lines, units, site.Compass.IsSome) with {
                       Selection = room.View.Entry.Bind(id => selected.Map(held => (id, held.Track))),
                   })).As()
               select drawn.IfNone(() => new KeyPlanSnapshot(None, [], units));
    }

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

    private static Option<Size> FixedPixels(RenderSize size) => size is RenderSize.Fixed { Pixels: var pixels } ? Some(pixels) : None;

    private static IO<Option<ReadOnlyMemory<byte>>> DrawLines(DarkroomState room, Cache cache, CameraView camera)
        => cache.Lines.ValueIO.Bind(prior => prior.Filter(held => held.Revision == room.Picture.PlanRevision.Model && held.Camera.SameProjection(camera))
            .Map(static held => IO.pure(Some(held.Lines))).IfNone(() =>
                FrameOverlay.Draw(room.Document, camera, DisplayModeDescription.ShadedId,
                        OverlayFeatures.Edges | OverlayFeatures.Curves | OverlayFeatures.SubDWires, new OverlayFormat.Coverage())
                    .Bind(raster => IO.lift(raster.TryGetMemory(out Memory<byte> lines)
                        ? Fin.Succ((ReadOnlyMemory<byte>)lines) : Fault.Of(RhinoReason.Mismatched, camera.Pixels)))
                    .Bind(lines => cache.Lines.SwapIO(_ => Some((camera, room.Picture.PlanRevision.Model, lines))).Map(_ => Some(lines)))
                 | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
                    static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<ReadOnlyMemory<byte>>.None))));

    private static IO<Station> ReadCamera(DarkroomState room, QueuedRender entry)
        => from opening in entry.Camera(room.Document)
           let selected = room.View.Entry == Some(entry.Id)
           from track in entry.Series.Filter(static series => series.Moves).Traverse(series => entry.Track(room.Document, series, opening)).As()
               | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<CameraTrack>.None))
           let at = track.Bind(static found => found.Frame(0).ToOption()).IfNone(opening)
           from sized in IO.lift(entry.OutputCamera(at))
           let path = track.Filter(_ => selected).Map(found => (found.Map(entry.OutputCamera),
               Trace(found, entry.Series.Map(static series => series.Sequence.Kind))))
           select new Station(sized, path);

    private static Travel Trace(CameraTrack track, Option<AnimationKind> kind) {
        int samples = int.Min(track.Count, Points.Width / 4);
        double end = int.Max(1, track.Count - 1);
        Seq<double> times = toSeq(Enumerable.Range(0, samples)).Map(index => (double)index / int.Max(1, samples - 1));
        Seq<(Guid View, int Frame, CameraView Camera)> cues = kind.Bind(static held => Optional(held as AnimationKind.Keyframes))
            .Map(keys => keys.Views.Zip(track.CueFrames).Choose(cue => track.Frame(cue.Second).ToOption()
                .Map(view => (View: cue.First, Frame: cue.Second, Camera: view))).Strict()).IfNone([]);
        HashMap<double, CameraView> exact = toHashMap(cues.Map(cue => (cue.Frame / end, cue.Camera)));
        double[] cuts = [.. track.CutFrames.Map(frame => frame / end)];
        Seq<double> samplesAndCues = times + cues.Map(cue => cue.Frame / end) + track.CutFrames.Map(frame => (frame - 1d) / end);
        bool aim = kind.Exists(static held => held is AnimationKind.CameraAndTarget);
        Seq<(bool Aim, Seq<Point3d> Points)> paths = toSeq(samplesAndCues.Distinct().Order().GroupBy(Part))
            .Choose(group => toSeq(group).Traverse(share => exact.Find(share).Map<Fin<CameraView>>(static frame => frame)
                .IfNone(() => track.At(share))).As().ToOption()).Filter(static path => path.Count > 1)
            .Bind(path => Seq((Aim: false, Points: path.Map(static camera => camera.Pose.Frame.Origin).Strict()))
                + Conversions.Present(aim, (Aim: true, Points: path.Map(static camera => camera.Pose.Target).Strict())).ToSeq()).Strict();
        return new Travel(paths, cues.Map(static cue => (cue.View, cue.Frame, cue.Camera.Pose.Frame.Origin)).Strict());

        int Part(double share) => System.Array.BinarySearch(cuts, share) switch { < 0 and var missing => ~missing, var cut => cut + 1 };
    }

    private static KeyPlanSnapshot Placed(PlanProjection plan, Seq<(Option<Guid> Entry, CameraView Camera)> views,
        Travel motion, Option<ReadOnlyMemory<byte>> lines, DocumentUnits units, bool northUp)
        => new(lines, views.Map(row => Projected(plan, row.Entry, row.Camera)).Strict(), units) {
            Tracks = motion.Paths.Map(path => new KeyPlanTrace(path.Aim, path.Points,
                path.Points.Map(point => OnMap(plan.Project(point))).Strict())).Strict(),
            Cues = motion.Cues.Map(cue => new KeyPlanCue(cue.View, cue.Frame, cue.Eye, OnMap(plan.Project(cue.Eye)))).Strict(),
            ModelWidth = Some(plan.Camera.Window.Width), NorthUp = northUp, Projection = Some(plan),
        };

    private static KeyPlanCamera Projected(PlanProjection plan, Option<Guid> entry, CameraView camera) {
        Point2d eye = plan.Project(camera.Pose.Frame.Origin);
        Vector2 origin = OnMap(eye);
        Point2d Offset(Point2d point) => new((point.X - eye.X) * Points.Width, (point.Y - eye.Y) * Points.Height);
        Vector2 Place(Point2d point, double scale) {
            Point2d delta = Offset(point);
            return origin + new Vector2((float)(delta.X * scale), (float)(delta.Y * scale));
        }

        return (from frustum in camera.Frustum(new Interval(0d, camera.TargetDepth))
                from field in plan.Project(frustum)
                let radius = field.Outline.Map(Offset).Map(static point => double.Hypot(point.X, point.Y)).Max(0d)
                from finite in Fault.Unless(double.IsFinite(radius), RhinoReason.Invalid, radius)
                let scale = radius > 0d ? double.Clamp(radius, Reach / 3d, Reach) / radius : 1d
                let outline = field.Outline.Map(point => Place(point, scale)).Strict()
                let near = Place(field.Near, scale)
                let far = Place(field.Far, scale)
                select new KeyPlanCamera(entry, origin, outline, Faded(outline, near, far), camera))
            .IfFail(_ => new KeyPlanCamera(entry, origin, [], new GradientShape.Radial(UnitPoint.Center), camera));
    }

    private static Vector2 OnMap(Point2d normalized)
        => new((float)(normalized.X * Points.Width), (float)(normalized.Y * Points.Height));

    private static GradientShape Faded(Seq<Vector2> outline, Vector2 near, Vector2 far)
        => outline.Count < 3 ? new GradientShape.Radial(UnitPoint.Center) : GradientAcross(outline, near, far);

    private static GradientShape GradientAcross(Seq<Vector2> outline, Vector2 near, Vector2 far) {
        Vector2 low = new(outline.Min(static at => at.X), outline.Min(static at => at.Y));
        Vector2 high = new(outline.Max(static at => at.X), outline.Max(static at => at.Y));
        Vector2 size = high - low;
        UnitPoint Point(Vector2 at) => UnitPoint.Clamped(new(size.X is > 0f ? (at.X - low.X) / size.X : 0.5f,
            size.Y is > 0f ? (at.Y - low.Y) / size.Y : 0.5f));
        UnitPoint from = Point(near);
        UnitPoint to = Point(far);
        return from == to || Vector2.DistanceSquared(near, far) < 1f ? new GradientShape.Radial(from) : new GradientShape.Axial(new UnitLine(from, to));
    }
}

