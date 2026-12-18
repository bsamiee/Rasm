using System.Drawing;
using System.Runtime.InteropServices;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrustumWindow(double Left, double Right, double Bottom, double Top, double Near, double Far) {
    public double Aspect
        => (Top - Bottom) switch {
            0d => 0d,
            var height => (Right - Left) / height,
        };

    internal static Fin<FrustumWindow> Read(ViewportInfo camera)
        => camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far)
            ? new FrustumWindow(left, right, bottom, top, near, far)
            : Fault.Of(RhinoReason.Invalid, camera.FrustumAspect);

    internal Fin<Unit> Write(ViewportInfo camera) => Fault.Unless(camera.SetFrustum(Left, Right, Bottom, Top, Near, Far), RhinoReason.Declined, this);
}

public sealed record FocalBlur(ViewInfoFocalBlurModes Mode, double Distance, double Aperture, double Jitter, uint Samples) {
    internal static FocalBlur Of(ViewInfo view) => new(view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount);
}

public sealed record CameraView(CameraPose Pose, FrustumWindow Window, Size Pixels, LengthUnit Unit) {
    public Option<FocalBlur> Blur { get; init; }

    public bool SameProjection(CameraView other)
        => SameFraming(other) && Near(Window.Near, other.Window.Near) && Near(Window.Far, other.Window.Far);

    public bool SameFraming(CameraView other)
        => Pixels == other.Pixels && Unit == other.Unit && Blur == other.Blur
        && Pose.Frame.EpsilonEquals(other.Pose.Frame, RhinoMath.ZeroTolerance)
        && Pose.Target.EpsilonEquals(other.Pose.Target, RhinoMath.ZeroTolerance)
        && Pose.Lens.Paired(other.Pose.Lens,
            parallel: static (a, b) => Near(a.Extent, b.Extent),
            perspective: static (a, b) => Near(a.Radians, b.Radians),
            twoPoint: static (a, b) => Near(a.Radians, b.Radians) && a.Up.EpsilonEquals(b.Up, RhinoMath.ZeroTolerance)).IfNone(noneValue: false)
        && SameWindow(WindowAt(1d), other.WindowAt(1d));

    private static bool SameWindow((Interval X, Interval Y) left, (Interval X, Interval Y) right)
        => left.X.IsIncreasing && left.Y.IsIncreasing && right.X.IsIncreasing && right.Y.IsIncreasing
        && Near(left.X.T0, right.X.T0) && Near(left.X.T1, right.X.T1)
        && Near(left.Y.T0, right.Y.T0) && Near(left.Y.T1, right.Y.T1);

    private static bool Near(double left, double right)
        => RhinoMath.EpsilonEquals(left, right, RhinoMath.ZeroTolerance * double.Max(1d, double.Max(double.Abs(left), double.Abs(right))));

    // --- [TRANSFORMS]

    public Fin<Transform> Map(CoordinateSystem source, CoordinateSystem destination)
        => Projection().Bind(camera => {
            using (camera)
                return camera.GetXform(source, destination) switch {
                    { IsValid: true } transform => Fin.Succ(transform),
                    _ => Fault.Of(RhinoReason.Declined, (source, destination)),
                };
        });

    public double TargetDepth => -Pose.Frame.DistanceTo(Pose.Target);

    public Rectangle3d Sheet => SheetAt(TargetDepth);

    public Option<UnitRect> VisibleWindow(CameraView viewer, Tolerances tolerances) {
        CameraView current = viewer.Unit == Unit ? viewer : viewer.In(Unit);
        (Interval x, Interval y) = WindowAt(1d);
        (Interval across, Interval up) = current.WindowAt(1d);
        return (Pose == current.Pose || Pose.Matches(current.Pose, tolerances)) && x.IsIncreasing && y.IsIncreasing && across.IsIncreasing && up.IsIncreasing
            ? from low in Point(across.Min, up.Max)
              from high in Point(across.Max, up.Min)
              where low.X < high.X && low.Y < high.Y
              select new UnitRect(low, high)
            : None;

        Option<UnitPoint> Point(double u, double v) {
            double horizontal = x.NormalizedParameterAt(u);
            double vertical = y.NormalizedParameterAt(v);
            return RhinoMath.IsValidDouble(horizontal) && RhinoMath.IsValidDouble(vertical)
                ? Some(new UnitPoint(Fraction.Clamped((float)horizontal), Fraction.Clamped((float)(1d - vertical))))
                : None;
        }
    }

    public Fin<Seq<Point2d>> Footprint(Plane plane, Interval depths)
        => Fault.Unless(plane.IsValid && Pose.Frame.IsValid
            && depths is { IsIncreasing: true, T0: >= 0d, T1: < double.PositiveInfinity },
            RhinoReason.Invalid, (plane, depths)).Bind(_ => {
                Transform local = Transform.PlaneToPlane(plane, Plane.WorldXY);
                return Hull([.. (Corners(depths.T0) + Corners(depths.T1))
                    .Map(point => local * point).Map(static point => new Point2d(point.X, point.Y))]);
            });

    private Seq<Point3d> Corners(double depth) {
        Rectangle3d sheet = SheetAt(depth);
        return depth is 0d && Pose.Lens is not CameraLens.Parallel ? Seq(Pose.Frame.Origin)
            : Seq(sheet.Corner(0), sheet.Corner(1), sheet.Corner(2), sheet.Corner(3));
    }

    private static Fin<Seq<Point2d>> Hull(Point2d[] vertices)
        => Fault.Unless(System.Array.TrueForAll(vertices, static point => point.IsValid), RhinoReason.Invalid, vertices).Bind(_ => {
            using PolylineCurve? curve = PolylineCurve.CreateConvexHull2d(vertices, out int[] indices);
            return Optional(curve).ToFin(Fault.Of(RhinoReason.Invalid, vertices))
                .Map(_ => toSeq(indices.Take(indices.Length - 1).Select(index => vertices[index])).Strict());
        });

    private Rectangle3d SheetAt(double distance) {
        (Interval x, Interval y) = WindowAt(distance);
        return new Rectangle3d(Pose.Frame with { Origin = Pose.Frame.Origin - distance * Pose.Frame.ZAxis }, x, y);
    }

    private (Interval X, Interval Y) WindowAt(double distance) {
        double scale = Pose.Lens switch {
            CameraLens.Parallel => 1d,
            CameraLens.Perspective or CameraLens.TwoPoint => distance / Window.Near,
        };
        return (new Interval(Window.Left * scale, Window.Right * scale), new Interval(Window.Bottom * scale, Window.Top * scale));
    }

    // --- [CONVERSIONS]

    public CameraView In(LengthUnit unit) {
        double scale = LengthUnit.Scale(Unit, in unit);
        return new CameraView(
            new CameraPose(Pose.Frame with { Origin = Pose.Frame.Origin * scale }, Pose.Target * scale, Pose.Lens switch {
                CameraLens.Parallel parallel => parallel with { Extent = parallel.Extent * scale },
                CameraLens.Perspective or CameraLens.TwoPoint => Pose.Lens,
            }),
            new FrustumWindow(Window.Left * scale, Window.Right * scale, Window.Bottom * scale, Window.Top * scale, Window.Near * scale, Window.Far * scale),
            Pixels,
            unit) { Blur = Blur.Map(blur => blur with { Distance = blur.Distance * scale }) };
    }

    public Fin<CameraView> Sized(Size pixels)
        => Fault.Unless(pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, pixels).Bind(_ => {
            using ViewportInfo camera = ViewportInfo.DefaultTop;
            return from unlocked in Try.lift(camera.UnlockFrustumSymmetry).Run()
                   from framed in Window.Write(camera)
                   from scaled in Try.lift(() => { camera.FrustumAspect = (double)pixels.Width / pixels.Height; }).Run()
                   from window in FrustumWindow.Read(camera)
                   select this with { Pixels = pixels, Window = window };
        });

    public Fin<(CameraView Padded, Rectangle DataWindow)> Overscanned(double share)
        => from valid in Fault.Unless(Pixels is { Width: > 0, Height: > 0 } && share is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (Pixels, share))
           let horizontal = double.Round(Pixels.Width * share, MidpointRounding.AwayFromZero)
           let vertical = double.Round(Pixels.Height * share, MidpointRounding.AwayFromZero)
           from fits in Fault.Unless(horizontal <= (int.MaxValue - Pixels.Width) / 2 && vertical <= (int.MaxValue - Pixels.Height) / 2,
               RhinoReason.OutOfRange, (Pixels, share))
           let across = horizontal * (Window.Right - Window.Left) / Pixels.Width
           let down = vertical * (Window.Top - Window.Bottom) / Pixels.Height
           let size = new Size(Pixels.Width + 2 * (int)horizontal, Pixels.Height + 2 * (int)vertical)
           let padded = Window with { Left = Window.Left - across, Right = Window.Right + across, Bottom = Window.Bottom - down, Top = Window.Top + down }
           select (this with { Pixels = size, Window = padded }, new Rectangle((int)horizontal, (int)vertical, Pixels.Width, Pixels.Height));

    public Fin<ViewportInfo> Projection() => Owned(static () => new ViewportInfo(), Projected);

    public Fin<ViewInfo> Info()
        => Owned(static () => new ViewInfo(), view => Projected(view.Viewport).Map(_ => Blur.Iter(blur =>
            (view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount)
                = (blur.Mode, blur.Distance, blur.Aperture, blur.Jitter, blur.Samples))));

    public Fin<Camera> Imaging {
        get {
            CameraView metric = In(LengthUnit.Meters);
            System.Numerics.Vector2 center = new((float)((metric.Window.Left + metric.Window.Right) / 2d), (float)((metric.Window.Bottom + metric.Window.Top) / 2d));
            System.Numerics.Vector2 size = new((float)(metric.Window.Right - metric.Window.Left), (float)(metric.Window.Top - metric.Window.Bottom));
            return from toWorld in metric.Map(CoordinateSystem.Camera, CoordinateSystem.World)
                   from extent in PixelExtent.Validated(metric.Pixels.Width, metric.Pixels.Height)
                   from lens in metric.Pose.Lens switch {
                       CameraLens.Parallel => ViewWindow.Validated(center, size)
                           .Map(window => (Projection)new Projection.Orthographic(extent, window)),
                       CameraLens.Perspective or CameraLens.TwoPoint => ViewWindow.Validated(center / (float)metric.Window.Near, size / (float)metric.Window.Near)
                           .Map(window => (Projection)new Projection.Rectilinear(extent, window)),
                   }
                   from focus in metric.Blur.Filter(static blur => blur.Mode is not ViewInfoFocalBlurModes.None)
                       .Traverse(blur => metric.Pose.Lens.Focal(metric.Window.Aspect)
                           .Bind(focal => focal.Traverse(length => LensFocus.Validated(length, UnitsNet.Length.FromMeters(blur.Distance), blur.Aperture)).As()))
                       .As().Map(static found => found.Bind(static value => value))
                   select new Camera(MemoryMarshal.Cast<float, System.Numerics.Matrix4x4>(toWorld.ToFloatArray(rowDominant: false))[0], lens, focus);
        }
    }

    private Fin<Unit> Projected(ViewportInfo camera)
        => from sized in Fault.Unless(Pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, Pixels)
           from posed in Pose.Write(camera)
           from unlocked in Try.lift(camera.UnlockFrustumSymmetry).Run()
           from framed in Window.Write(camera)
           from placed in Fault.Unless(camera.SetScreenPort(new Rectangle(System.Drawing.Point.Empty, Pixels)), RhinoReason.Declined, Pixels)
           select placed;

    private static Fin<T> Owned<T>(Func<T> acquire, Func<T, Fin<Unit>> fill) where T : IDisposable
        => Try.lift(acquire).Run().Bind(held => Try.lift(() => fill(held)).Run().Map(_ => held).MapFail(error => {
            held.Dispose();
            return error;
        }));

    // --- [VIEWPORTS]

    public IO<T> Within<T>(RhinoDoc doc, ViewportTarget target, IO<T> body) => IO.env.Bind(scope => Viewports.With(doc, target, row => Within(row, Projected, body.Scoped(scope))));

    internal static IO<T> Within<T>(ViewportRef row, Func<ViewportInfo, Fin<Unit>> project, IO<T> body)
        => (from held in use(IO.lift(() => new ViewportInfo(row.Viewport)).OnMainThread)
            from projection in use(() => new ViewportInfo(held))
            from applied in IO.lift(() => project(projection).Bind(_ => CameraPose.Applied(row.Viewport, projection))).OnMainThread
            from value in (row.Commit.OnMainThread >> body)
                .Ensuring((IO.lift(() => CameraPose.Applied(row.Viewport, held)) >> row.Commit).OnMainThread)
            select value).Bracket();
}
