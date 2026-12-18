using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Darkroom.Queue;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Styles;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport.Output;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record KeyPlanCamera(Option<Guid> Entry, Vector2 Position, Seq<Vector2> Footprint, GradientShape Fade, CameraView Camera) {
    internal Option<double> HorizontalAngle => Camera.HorizontalFieldOfView;
}

internal sealed record KeyPlanSnapshot(Option<byte[]> Lines, Seq<KeyPlanCamera> Cameras, DocumentUnits Units) {
    internal Seq<Point3d> Motion { get; init; }
    internal Seq<Vector2> Track { get; init; }
    internal Option<double> ModelWidth { get; init; }
    internal bool NorthUp { get; init; }

    // --- [CAPTURE]

    private sealed class Cache {
        internal Atom<Option<(object Key, KeyPlanSnapshot Plan)>> Plan { get; } = Atom(Option<(object Key, KeyPlanSnapshot Plan)>.None);
        internal Atom<Option<(CameraView Camera, long Revision, byte[] Lines)>> Lines { get; } = Atom(Option<(CameraView Camera, long Revision, byte[] Lines)>.None);
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Cache> s_plans = [];
    private static readonly Lazy<DisplayModeDefinition> s_drawing = new(static () => new(nameof(PlanProjection), DisplayModeDescription.ShadedId) {
        InMenu = false,
        Steps = [
            ViewportAppearance.Background(Color.White),
            ViewportAppearance.SurfaceColor(Color.FromArgb(222, 222, 222)),
            ViewportAppearance.Edges(Color.Black, meshEdges: false),
            ViewportAppearance.Curves(Some((Color.Black, 1))),
            ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.None),
            ViewportAppearance.ShadowGround(visible: false),
            DisplayModes.Attributes(static attributes => {
                DisplayPipelineAttributes.ViewDisplayAttributes view = attributes.ViewSpecificAttributes;
                view.UseDocumentGrid = false;
                view.DrawGrid = view.DrawGridAxes = view.DrawZAxis = view.DrawWorldAxes = view.DrawTransparentGridPlane = false;
                attributes.ShowIsoCurves = attributes.ShowTangentEdges = attributes.ShowTangentSeams = false;
                attributes.ShowGrips = attributes.ShowLights = attributes.ShowText = attributes.ShowAnnotations = attributes.ShowClippingPlanes = false;
            }),
        ],
    });

    internal static Size Points { get; } = new(264, 196);
    internal static Size Pixels { get; } = new(Points.Width * 2, Points.Height * 2);
    internal static Factor Aspect { get; } = Factor.Clamped((float)Points.Width / Points.Height);

    private static float Reach => Points.Height / 7f;

    private static Option<CameraView> Current(DarkroomState room)
        => room.View.ShowViewport ? room.Picture.LiveCamera || room.Picture.Frame.Map(static frame => frame.Camera)
            : room.Picture.Frame.Map(static frame => frame.Camera) || room.Picture.LiveCamera;

    internal static object KeyOf(DarkroomState room)
        => room.View.CameraPlayback.Bind(_ => For(room.Document).Plan.Value.Map(static held => held.Key))
            .IfNone(() => (room.Picture.PlanRevision,
                room.Queue.Entries.Map(entry => (entry.Id, entry.View, entry.SourceId, entry.Series, entry.Framing, Size: FixedPixels(entry.Size),
                    Projection: entry.View is RenderView.Specific ? entry.SourceId.Bind(room.Picture.PlanPorts.Find) : None)).Strict(),
                room.Queue.Entries.IsEmpty ? Current(room)
                    : room.Queue.Entries.Exists(static entry => entry.View is RenderView.Active) ? room.Picture.LiveCamera : None,
                room.Chosen.Filter(entry => entry.Series.Exists(static series => series.Moves)).Map(static entry => entry.Id), room.View.CameraFrame));

    public static IO<KeyPlanSnapshot> Read(DarkroomState room) {
        Cache cache = For(room.Document);
        object key = KeyOf(room);
        return cache.Plan.ValueIO.Bind(prior => prior.Filter(held => Equals(held.Key, key)).Map(static held => IO.pure(held.Plan))
            .IfNone(() => Capture(room, cache).Bind(plan => cache.Plan.SwapIO(_ => Some((key, plan))).Map(_ => plan))));
    }

    internal static Option<KeyPlanSnapshot> Held(DarkroomState room)
        => For(room.Document).Plan.Value.Filter(held => Equals(held.Key, KeyOf(room))).Map(static held => held.Plan);

    private static Cache For(RhinoDoc doc) => s_plans.GetValue(doc, static _ => new());

    private static IO<KeyPlanSnapshot> Capture(DarkroomState room, Cache cache) {
        RhinoDoc doc = room.Document;
        return from cameras in room.Queue.Entries.MapM(entry => (ReadCamera(room, entry).Map(Some)
                   | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<(CameraView View, Seq<Point3d> Motion)>.None)))
                   .Map(found => found.Map(camera => (Entry: Some(entry.Id), Camera: camera)))).Map(static rows => rows.Somes().Strict())
               from units in DocumentUnits.Read(doc)
               let stations = cameras.Map(static row => (row.Entry, row.Camera.View))
               let located = (room.Queue.Entries.IsEmpty ? Current(room).Map(static camera => (Entry: Option<Guid>.None, View: camera)).ToSeq() : stations)
                   .Map(station => (station.Entry, Camera: In(station.View, units.Length))).Strict()
               let motion = cameras.Find(row => row.Entry == room.View.Entry).Map(row => row.Camera.Motion
                   .Map(point => point * Scale(row.Camera.View.Unit, units.Length)).Strict()).IfNone([])
               from anchor in EarthAnchor.Read(doc)
               let compass = anchor.Map(static site => site.Compass).Filter(static plane => plane.IsValid)
               from model in IO.lift(() => doc.Objects.BoundingBoxVisible).OnMainThread
               let box = BoundingBox.Union(model, new BoundingBox(located.Map(static row => row.Camera.Pose.Frame.Origin).Concat(motion)))
               from plan in IO.lift(() => box.IsValid
                   ? PlanProjection.Fit(compass.IfNone(Plane.WorldXY), box, Pixels, units.Length,
                       units.Tolerances.Absolute, 1d / (1d - 2d * Reach / Points.Height)).Map(Some)
                   : Fin.Succ(Option<PlanProjection>.None))
               from drawn in plan.Traverse(projection => (model.IsValid ? Lines(room, cache, projection.Camera) : IO.pure(Option<byte[]>.None))
                   .Map(lines => Placed(projection, located, motion, lines, units, compass.IsSome))).As()
               select drawn.IfNone(() => new KeyPlanSnapshot(None, [], units));
    }

    private static CameraView In(CameraView camera, LengthUnit unit)
        => camera.Unit == unit || LengthUnit.IsNone(camera.Unit) || LengthUnit.IsNone(unit) ? camera : camera.In(unit);

    private static double Scale(LengthUnit from, LengthUnit to)
        => from == to || LengthUnit.IsNone(from) || LengthUnit.IsNone(to) ? 1d : LengthUnit.Scale(from, to);

    private static Option<Size> FixedPixels(RenderSize size) => size is RenderSize.Fixed { Pixels: var pixels } ? Some(pixels) : None;

    private static IO<Option<byte[]>> Lines(DarkroomState room, Cache cache, CameraView camera)
        => cache.Lines.ValueIO.Bind(prior => prior.Filter(held => held.Revision == room.Picture.PlanRevision.Model && held.Camera.SameProjection(camera))
            .Map(static held => IO.pure(Some(held.Lines))).IfNone(() =>
                (Draw(room.Document, camera).Bind(lines => cache.Lines.SwapIO(_ => Some((camera, room.Picture.PlanRevision.Model, lines))).Map(_ => Some(lines)))
                 | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
                    static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<byte[]>.None))));

    private static IO<byte[]> Draw(RhinoDoc doc, CameraView camera)
        => ((from rows in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.Model, Details: false))
             from target in IO.lift(rows.Head.ToFin(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)))
             let capture = new ViewportCapture(new ViewportTarget.Id(target.Viewport.Id), camera, s_drawing.Value.Base)
             from ink in capture.Read(doc, s_drawing.Value, Coverage)
             select ink).Bracket().OnMainThread
            | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), _ =>
                FrameOverlay.Draw(doc, camera, DisplayModeDescription.WireframeId,
                    OverlayFeatures.Edges | OverlayFeatures.Curves | OverlayFeatures.SubDWires, new OverlayFormat.Coverage()).Map(static raster => {
                        byte[] flat = GC.AllocateUninitializedArray<byte>(checked(raster.Width * raster.Height));
                        raster.CopyTo(flat.AsMemory());
                        return flat;
                    })));

    private static byte[] Coverage(PixelView picture) {
        int width = picture.Extent.Width;
        int height = picture.Extent.Height;
        byte[] mask = GC.AllocateUninitializedArray<byte>(checked(width * height));
        for (int y = 0; y < height; y++) {
            ReadOnlySpan<byte> row = picture.Row(y);
            Span<byte> output = mask.AsSpan(y * width, width);
            int stride = row.Length / width;
            for (int x = 0; x < width; x++) {
                int at = x * stride;
                output[x] = (byte)(byte.MaxValue - (row[at] + row[at + 1] + row[at + 2]) / 3);
            }
        }
        return mask;
    }

    private static IO<(CameraView View, Seq<Point3d> Motion)> ReadCamera(DarkroomState room, QueuedRender entry)
        => from opening in entry.Camera(room.Document)
           from track in entry.Series.Filter(static series => series.Moves).Traverse(series => entry.Track(room.Document, series, opening)).As()
           let moment = room.View.CameraFrame.Filter(held => held.Entry == entry.Id).Map(static held => held.Frame).IfNone(0)
           from at in IO.lift(track.Map(found => found.Frame(int.Min(moment, found.Count - 1))).IfNone(() => Fin.Succ(opening)))
           from sized in IO.lift(entry.OutputCamera(at))
           let path = track.Filter(_ => room.View.Entry == Some(entry.Id)).Map(Track).IfNone([])
           select (sized, path);

    private static Seq<Point3d> Track(CameraTrack track) {
        int samples = int.Min(track.Count, Points.Width / 4);
        return samples < 2 ? [] : toSeq(Enumerable.Range(0, samples))
            .Traverse(index => track.At((double)index / (samples - 1)).Map(static frame => frame.Pose.Frame.Origin)).As().IfFail([]);
    }

    private static KeyPlanSnapshot Placed(PlanProjection plan, Seq<(Option<Guid> Entry, CameraView Camera)> views,
        Seq<Point3d> motion, Option<byte[]> lines, DocumentUnits units, bool northUp) {
        Vector2 At(Point3d point) => OnMap(plan.Project(point));
        return new(lines, views.Map(row => Projected(row.Entry, row.Camera)).Strict(), units) {
            Motion = motion, Track = motion.Map(At).Strict(), ModelWidth = Some(plan.Camera.Window.Width), NorthUp = northUp,
        };

        KeyPlanCamera Projected(Option<Guid> entry, CameraView camera) {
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
                .IfFail(() => new KeyPlanCamera(entry, origin, [], new GradientShape.Radial(UnitPoint.Center), camera));
        }
    }

    private static Vector2 OnMap(Point2d normalized)
        => new((float)(normalized.X * Points.Width), (float)(normalized.Y * Points.Height));

    private static GradientShape Faded(Seq<Vector2> outline, Vector2 near, Vector2 far) {
        if (outline.Count < 3)
            return new GradientShape.Radial(UnitPoint.Center);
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

