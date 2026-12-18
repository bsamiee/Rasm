using System.Drawing;
using System.Runtime.InteropServices;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrustumWindow(double Left, double Right, double Bottom, double Top, double Near, double Far) {
    public double Width => Right - Left;

    public double Height => Top - Bottom;

    public double Aspect
        => Height switch {
            0d => 0d,
            var height => Width / height,
        };

    internal bool IsValid
        => Width is > 0d and < double.PositiveInfinity && Height is > 0d and < double.PositiveInfinity
        && RhinoMath.IsValidDouble(Near) && RhinoMath.IsValidDouble(Far) && Far > Near;

    internal FrustumWindow Sized(double width, double height) => this with {
        Left = CenterX - width / 2d,
        Right = CenterX + width / 2d,
        Bottom = CenterY - height / 2d,
        Top = CenterY + height / 2d,
    };

    internal FrustumWindow Expanded(double scale) => Sized(Width * scale, Height * scale);

    internal FrustumWindow Scaled(double scale) => this with {
        Left = Left * scale,
        Right = Right * scale,
        Bottom = Bottom * scale,
        Top = Top * scale,
    };

    internal FrustumWindow Between(FrustumWindow end, double share, bool perspective) {
        double near = double.Lerp(Near, end.Near, share);
        double from = perspective ? near / Near : 1d;
        double to = perspective ? near / end.Near : 1d;
        double x = double.Lerp(CenterX * from, end.CenterX * to, share);
        double y = double.Lerp(CenterY * from, end.CenterY * to, share);
        double width = Blend(Width * from, end.Width * to) / 2d;
        double height = Blend(Height * from, end.Height * to) / 2d;
        return new(x - width, x + width, y - height, y + height, near, double.Lerp(Far, end.Far, share));

        double Blend(double first, double last) => double.Exp(double.Lerp(double.Log(first), double.Log(last), share));
    }

    internal double HorizontalRadius => double.Max(Right, -Left);

    internal double VerticalRadius => double.Max(Top, -Bottom);

    internal double Radius => double.Min(HorizontalRadius, VerticalRadius);

    internal double CenterX => double.Lerp(Left, Right, 0.5d);

    internal double CenterY => double.Lerp(Bottom, Top, 0.5d);

    internal static Fin<FrustumWindow> Read(ViewportInfo camera)
        => camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far)
            ? new FrustumWindow(left, right, bottom, top, near, far)
            : Fault.Of(RhinoReason.Invalid, camera.FrustumAspect);

    internal Fin<Unit> Write(ViewportInfo camera) => Fault.Unless(camera.SetFrustum(Left, Right, Bottom, Top, Near, Far), RhinoReason.Declined, this);
}

public sealed record FocalBlur(ViewInfoFocalBlurModes Mode, double Distance, double Aperture, double Jitter, uint Samples) {
    internal static FocalBlur Of(ViewInfo view) => new(view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount);

    internal void Write(ViewInfo view) => (view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount)
        = (Mode, Distance, Aperture, Jitter, Samples);

    internal FocalBlur Toward(FocalBlur end, double share)
        => (Mode, end.Mode) is (ViewInfoFocalBlurModes.Manual, ViewInfoFocalBlurModes.Manual) ? this with {
            Distance = double.Lerp(Distance, end.Distance, share),
            Aperture = double.Lerp(Aperture, end.Aperture, share),
            Jitter = double.Lerp(Jitter, end.Jitter, share),
        } : this;
}

public sealed record CameraFrustum {
    internal CameraFrustum(Rectangle3d near, Rectangle3d far, bool apex) => (Near, Far, HasApex) = (near, far, apex);

    public Rectangle3d Near { get; }
    public Rectangle3d Far { get; }
    public bool HasApex { get; }

    public Seq<Line> Edges
        => Rim(Far) + (HasApex ? [] : Rim(Near)) + Indices.Map(index => new Line(HasApex ? Near.Center : Near.Corner(index), Far.Corner(index)));

    public Fin<Seq<Point2d>> Footprint(Plane plane)
        => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane).Bind(_ => {
            Seq<Point3d> near = HasApex ? [Near.Center] : Indices.Map(Near.Corner);
            return Hull([.. (near + Indices.Map(Far.Corner)).Map(point => Placement(plane, point))]);
        });

    private static Seq<int> Indices { get; } = [0, 1, 2, 3];

    private static Seq<Line> Rim(Rectangle3d plane)
        => Indices.Map(index => new Line(plane.Corner(index), plane.Corner((index + 1) % Indices.Count)));

    private static Point2d Placement(Plane plane, Point3d point) {
        Vector3d delta = point - plane.Origin;
        return new(delta * plane.XAxis, delta * plane.YAxis);
    }

    private static Fin<Seq<Point2d>> Hull(Point2d[] vertices)
        => Fault.Unless(System.Array.TrueForAll(vertices, static point => point.IsValid), RhinoReason.Invalid, vertices).Map(_ => {
            using PolylineCurve? curve = PolylineCurve.CreateConvexHull2d(vertices, out int[] indices);
            return curve is null
                ? Seq(vertices.MinBy(static point => (point.X, point.Y)), vertices.MaxBy(static point => (point.X, point.Y))).Distinct().Strict()
                : toSeq(indices.Take(indices.Length - 1).Select(index => vertices[index])).Strict();
        });
}

public sealed record CameraView(CameraPose Pose, FrustumWindow Window, Size Pixels, LengthUnit Unit) {
    private const double HalfFilmHeightMillimeters = 12d;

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
        && Near(Window.Near, other.Window.Near) && Near(Window.Far, other.Window.Far)
        && SameWindow(WindowAt(1d), other.WindowAt(1d));

    public bool Matches(CameraView other, Tolerances tolerances)
        => other.Conformed(this).ToOption().Exists(view => tolerances.Matches(Pose.Frame, view.Pose.Frame)
            && Pose.Target.DistanceTo(view.Pose.Target) <= tolerances.Absolute
            && Pose.Lens.Paired(view.Pose.Lens, static (_, _) => true, static (_, _) => true,
                (left, right) => left.Up.IsParallelTo(right.Up, tolerances.Angle) is 1).IfNone(noneValue: false)
            && Blur == view.Blur && MatchingWindow(view, tolerances));

    private bool MatchingWindow(CameraView other, Tolerances tolerances) {
        (Interval x, Interval y) = WindowAt(1d);
        (Interval otherX, Interval otherY) = other.WindowAt(1d);
        return x.IsIncreasing && y.IsIncreasing && otherX.IsIncreasing && otherY.IsIncreasing
            && Close(x.T0, otherX.T0) && Close(x.T1, otherX.T1) && Close(y.T0, otherY.T0) && Close(y.T1, otherY.T1);

        bool Close(double from, double to) => Pose.Lens is CameraLens.Parallel
            ? double.Abs(from - to) <= tolerances.Absolute
            : double.Abs(double.Atan(from) - double.Atan(to)) <= tolerances.Angle;
    }

    private static bool SameWindow((Interval X, Interval Y) left, (Interval X, Interval Y) right)
        => left.X.IsIncreasing && left.Y.IsIncreasing && right.X.IsIncreasing && right.Y.IsIncreasing
        && Near(left.X.T0, right.X.T0) && Near(left.X.T1, right.X.T1)
        && Near(left.Y.T0, right.Y.T0) && Near(left.Y.T1, right.Y.T1);

    private static bool Near(double left, double right)
        => RhinoMath.EpsilonEquals(left, right, RhinoMath.ZeroTolerance * double.Max(1d, double.Max(double.Abs(left), double.Abs(right))));

    // --- [TRANSFORMS]

    public Fin<Transform> Map(CoordinateSystem source, CoordinateSystem destination)
        => (source, destination) switch {
            (CoordinateSystem.Camera, CoordinateSystem.World) when Pose.Frame.IsValid
                => Transform.PlaneToPlane(Plane.WorldXY, Pose.Frame),
            (CoordinateSystem.World, CoordinateSystem.Camera) when Pose.Frame.IsValid
                => Transform.PlaneToPlane(Pose.Frame, Plane.WorldXY),
            _ => Projection().Bind(camera => {
                using (camera)
                    return camera.GetXform(source, destination) switch {
                        { IsValid: true } transform => Fin.Succ(transform),
                        _ => Fault.Of(RhinoReason.Declined, (source, destination)),
                    };
            }),
        };

    public double TargetDepth => -Pose.Frame.DistanceTo(Pose.Target);

    public Rectangle3d Sheet => SheetAt(TargetDepth);

    public Option<double> HorizontalFieldOfView
        => Conversions.Present(Pose.Lens is not CameraLens.Parallel && Window.IsValid && Window.Near > 0d,
            double.Atan2(Window.Right, Window.Near) - double.Atan2(Window.Left, Window.Near));

    public double HorizontalWidth => Sheet.Width;

    public Option<UnitsNet.Length> EquivalentFocalLength
        => from radius in FocalRadius
           let millimeters = HalfFilmHeightMillimeters * (Window.Near / radius)
           where millimeters is > 0d and < double.PositiveInfinity
           select UnitsNet.Length.FromMillimeters(millimeters);

    public Fin<CameraView> WithEquivalentFocalLength(UnitsNet.Length focalLength)
        => from radius in FocalRadius.ToFin(Fault.Of(RhinoReason.Unsupported, Pose.Lens))
           let millimeters = focalLength.Millimeters.ToDouble()
           from positive in Fault.Unless(millimeters is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, focalLength)
           let scale = HalfFilmHeightMillimeters / millimeters * (Window.Near / radius)
           from framed in Reframed(Window.Scaled(scale))
           select framed;

    private Option<double> FocalRadius
        => (Pose.Lens, Window.IsValid, Window.Near) switch {
            (CameraLens.Perspective, true, > 0d) => Window.Radius,
            (CameraLens.TwoPoint, true, > 0d) => Window.HorizontalRadius,
            (CameraLens.Parallel, _, _) or (CameraLens.Perspective or CameraLens.TwoPoint, _, _) => None,
        };

    public Fin<CameraView> WithHorizontalFieldOfView(double radians)
        => from available in Fault.Unless(Pose.Lens is not CameraLens.Parallel, RhinoReason.Unsupported, Pose.Lens)
           from window in Fault.Unless(Window.IsValid && Window.Near > 0d, RhinoReason.Invalid, Window)
           from valid in Fault.Unless(radians is > 0d and < double.Pi, RhinoReason.OutOfRange, radians)
           let center = Window.CenterX / Window.Near
           let trig = double.SinCos(radians)
           let diagonal = double.Hypot(1d, center * trig.Sin)
           let radius = trig.Cos >= 0d
               ? (1d + center * center) * trig.Sin / (diagonal + trig.Cos)
               : (diagonal - trig.Cos) / trig.Sin
           from framed in Reframed(Window.Expanded(2d * radius * Window.Near / Window.Width))
           select framed;

    public Fin<CameraView> WithHorizontalWidth(double width)
        => from available in Fault.Unless(Pose.Lens is CameraLens.Parallel, RhinoReason.Unsupported, Pose.Lens)
           from window in Fault.Unless(Window.IsValid, RhinoReason.Invalid, Window)
           from valid in Fault.Unless(width is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, width)
           from framed in Reframed(Window.Expanded(width / Window.Width))
           select framed;

    private Fin<CameraView> Reframed(FrustumWindow window)
        => from framed in Fault.Unless(window.IsValid, RhinoReason.OutOfRange, window)
           let lens = Pose.Lens.Framing(window)
           from valid in lens.Valid
           select this with { Window = window, Pose = Pose with { Lens = lens } };

    public Fin<CameraView> Aimed(Point3d location, Point3d target)
        => Pose.Lens switch {
            CameraLens.TwoPoint { Up: var up } => Leveled(location, target, up),
            CameraLens.Parallel or CameraLens.Perspective => Pose.Aimed(location, target, Pose.Frame.YAxis).Map(pose => this with { Pose = pose }),
        };

    internal Fin<CameraView> Swung(Point3d location, Point3d target)
        => Pose.Lens switch {
            CameraLens.TwoPoint => Aimed(location, target),
            CameraLens.Parallel or CameraLens.Perspective =>
                from valid in Fault.Unless(location.IsValid && target.IsValid && !(target - location).IsTiny(), RhinoReason.Invalid, (location, target))
                let turn = Transform.Rotation(Pose.Target - Pose.Frame.Origin, target - location, Point3d.Origin)
                let frame = new Plane(location, turn * Pose.Frame.XAxis, turn * Pose.Frame.YAxis)
                from framed in Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame)
                select this with { Pose = Pose with { Frame = frame, Target = target } },
        };

    public Func<double, Fin<CameraView>> Toward(CameraView destination) {
        CameraView end = destination.In(Unit);
        Func<double, Fin<CameraPose>> at = Pose.Toward(end.Pose);
        bool perspective = end.Pose.Lens is not CameraLens.Parallel;
        bool blend = perspective == (Pose.Lens is not CameraLens.Parallel);
        return progress => progress switch {
            0d => this,
            1d => end,
            > 0d and < 1d => at(progress).Bind(pose => (end with {
                Pose = pose,
                Blur = Blur.Map(blur => end.Blur.Fold(blur, (opening, closing) => opening.Toward(closing, progress))),
            }).Reframed(blend ? Window.Between(end.Window, progress, perspective) : end.Window)),
            _ => Fault.Of(RhinoReason.OutOfRange, progress),
        };
    }

    internal Fin<CameraView> WithPose(CameraPose pose)
        => Pose.Lens.Paired(pose.Lens, static (start, end) => end.Extent / start.Extent,
            static (start, end) => double.Tan(end.Radians) / double.Tan(start.Radians),
            static (start, end) => double.Tan(end.Radians) / double.Tan(start.Radians))
            .Match(Some: scale => (this with { Pose = pose }).Reframed(Window.Scaled(scale)), None: () => ChangedProjection(pose));

    private Fin<CameraView> ChangedProjection(CameraPose pose)
        => Projection().Bind(camera => {
            using (camera)
                return pose.Write(camera).Bind(_ => CameraSource.Viewed(camera, Pixels, Unit, Blur));
        });

    private Fin<CameraView> Leveled(Point3d location, Point3d target, Vector3d up)
        => from valid in Fault.Unless(location.IsValid && target.IsValid && up.IsValid && !up.IsTiny(), RhinoReason.Invalid, (location, target, up))
           let direction = target - location
           let across = Vector3d.CrossProduct(direction, up)
           from level in Fault.Unless(across.IsValid && !across.IsTiny(), RhinoReason.Invalid, direction)
           let forward = Vector3d.CrossProduct(up, across)
           from aimed in Pose.Aimed(location, location + forward, up)
           let nextDepth = -aimed.Frame.DistanceTo(target)
           from depth in Fault.Unless(nextDepth > 0d, RhinoReason.Invalid, nextDepth)
           let previous = TargetDepth > 0d ? (Pose.Target - Pose.Frame.Origin) * Pose.Frame.YAxis / TargetDepth : 0d
           let shift = Window.Near * (direction * aimed.Frame.YAxis / nextDepth - previous)
           let window = Window with { Bottom = Window.Bottom + shift, Top = Window.Top + shift }
           from framed in Fault.Unless(window.IsValid, RhinoReason.Invalid, window)
           select this with { Pose = aimed with { Target = target }, Window = window };

    public Option<UnitRect> VisibleWindow(CameraView viewer, Tolerances tolerances) {
        CameraView current = viewer.In(Unit);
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

    public Fin<CameraFrustum> Frustum(Interval depths)
        => from valid in Fault.Unless(Pose.Frame.IsValid && Window.IsValid && (Pose.Lens is CameraLens.Parallel || Window.Near > 0d)
                && depths is { IsIncreasing: true, T0: >= 0d, T1: < double.PositiveInfinity }, RhinoReason.Invalid, (this, depths))
           let near = SheetAt(depths.T0)
           let far = SheetAt(depths.T1)
           let apex = depths.T0 is 0d && Pose.Lens is not CameraLens.Parallel
           from finite in Fault.Unless(far.IsValid && (apex ? near.Plane.Origin.IsValid : near.IsValid), RhinoReason.Invalid, depths)
           select new CameraFrustum(near, far, apex);

    public Fin<Seq<Point2d>> Footprint(Plane plane, Interval depths) => Frustum(depths).Bind(frustum => frustum.Footprint(plane));

    public Rectangle3d SheetAt(double distance) {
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
        return unit == Unit ? this : Dilated(LengthUnit.Scale(Unit, in unit));

        CameraView Dilated(double scale)
            => new(
                new CameraPose(Pose.Frame with { Origin = Pose.Frame.Origin * scale }, Pose.Target * scale, Pose.Lens switch {
                    CameraLens.Parallel parallel => parallel with { Extent = parallel.Extent * scale },
                    CameraLens.Perspective or CameraLens.TwoPoint => Pose.Lens,
                }),
                new FrustumWindow(Window.Left * scale, Window.Right * scale, Window.Bottom * scale, Window.Top * scale, Window.Near * scale, Window.Far * scale),
                Pixels,
                unit) { Blur = Blur.Map(blur => blur with { Distance = blur.Distance * scale }) };
    }

    public Fin<CameraView> Sized(Size pixels)
        => from valid in Fault.Unless(pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, pixels)
           from measured in Fault.Unless(Window.IsValid, RhinoReason.Invalid, Window)
           let aspect = (double)pixels.Width / pixels.Height
           let side = double.Min(Window.Width, Window.Height)
           let window = pixels == Pixels ? Window : Window.Sized(side * double.Max(1d, aspect), side * double.Max(1d, 1d / aspect))
           from framed in Fault.Unless(window.IsValid, RhinoReason.OutOfRange, window)
           select this with { Pixels = pixels, Window = window };

    public Fin<CameraView> Conformed(CameraView format) => In(format.Unit).Sized(format.Pixels);

    public Fin<CameraView> Cropped(Rectangle area)
        => from valid in Fault.Unless(Viewports.ContainsPixels(area) && area.X >= 0 && area.Y >= 0
                  && area.Right <= Pixels.Width && area.Bottom <= Pixels.Height, RhinoReason.OutOfRange, (area, Pixels))
           let window = Window with {
               Left = double.Lerp(Window.Left, Window.Right, (double)area.Left / Pixels.Width),
               Right = double.Lerp(Window.Left, Window.Right, (double)area.Right / Pixels.Width),
               Top = double.Lerp(Window.Top, Window.Bottom, (double)area.Top / Pixels.Height),
               Bottom = double.Lerp(Window.Top, Window.Bottom, (double)area.Bottom / Pixels.Height),
           }
           from measured in Fault.Unless(window.IsValid, RhinoReason.Invalid, window)
           select this with { Pixels = area.Size, Window = window };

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

    public Fin<ViewInfo> Info() => Owned(static () => new ViewInfo(), Write);

    public Fin<Unit> Write(ViewInfo view)
        => Projected(view.Viewport).Map(_ => Blur.Iter(blur => blur.Write(view)));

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
                   from focus in metric.Blur.Filter(static blur => blur.Mode is ViewInfoFocalBlurModes.Manual)
                       .Traverse(blur => metric.Pose.Lens.Focal(metric.Window.Aspect)
                           .Bind(focal => focal.Traverse(length => LensFocus.Validated(length, UnitsNet.Length.FromMeters(blur.Distance), blur.Aperture)).As()))
                       .As().Map(static found => found.Bind(static value => value))
                   select new Camera(MemoryMarshal.Cast<float, System.Numerics.Matrix4x4>(toWorld.ToFloatArray(rowDominant: false))[0], lens, focus);
        }
    }

    internal Fin<Unit> Projected(ViewportInfo camera)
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

    public Fin<Unit> Write(RhinoViewport viewport)
        => CameraPose.Edit(viewport, Projected).Map(_ => Blur.Iter(blur => Focus(viewport, blur)));

    public IO<Seq<Guid>> Write(RhinoDoc doc, ViewportSet viewports, Redraw redraw)
        => Viewports.EditResolved(doc, viewports, row => IO.lift(() => Fault.Unless(!row.ProjectionLocked, RhinoReason.Declined, row.Viewport.Id)
            .Bind(_ => In(Viewports.Units(doc, Some(row.Viewport))).Write(row.Viewport))), redraw);

    public IO<T> Within<T>(RhinoDoc doc, ViewportTarget target, IO<T> body)
        => IO.env.Bind(scope => Viewports.With(doc, target, row => IO.lift(() => In(Viewports.Units(doc, Some(row.Viewport)))).OnMainThread
            .Bind(camera => Within(row, camera.Projected, body.Scoped(scope), camera.Blur))));

    internal static IO<T> Within<T>(ViewportRef row, Func<ViewportInfo, Fin<Unit>> project, IO<T> body, Option<FocalBlur> focus = default)
        => (from view in use(IO.lift(() => new ViewInfo(row.Viewport)).OnMainThread)
            let prior = focus.Map(_ => FocalBlur.Of(view))
            from held in use(() => new ViewportInfo(view.Viewport))
            from projection in use(() => new ViewportInfo(held))
            from applied in IO.lift(() => project(projection).Bind(_ => CameraPose.Applied(row.Viewport, projection))).OnMainThread
            from value in ((IO.lift(() => focus.Iter(blur => Focus(row.Viewport, blur))) >> row.Commit).OnMainThread >> body)
                .Ensuring((IO.lift(() => CameraPose.Applied(row.Viewport, held).Map(_ => prior.Iter(blur => Focus(row.Viewport, blur))))
                    >> row.Commit).OnMainThread)
            select value).Bracket();

    internal static void Focus(RhinoViewport viewport, FocalBlur blur) {
        using ViewInfo view = new(viewport);
        blur.Write(view);
    }
}
