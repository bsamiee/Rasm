using System.Drawing;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FrustumWindow(double Left, double Right, double Bottom, double Top, double Near, double Far) {
    public double Width => Right - Left;

    public double Height => Top - Bottom;

    public double Aspect => Height is 0d ? 0d : Width / Height;

    public bool IsValid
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

    internal double Radius => double.Min(double.Max(Right, -Left), double.Max(Top, -Bottom));

    internal double CenterX => double.Lerp(Left, Right, 0.5d);

    internal double CenterY => double.Lerp(Bottom, Top, 0.5d);

    internal static Fin<FrustumWindow> Read(ViewportInfo camera)
        => camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far)
            ? new FrustumWindow(left, right, bottom, top, near, far)
            : Fault.Of(RhinoReason.Invalid, camera.FrustumAspect);

    internal Fin<Unit> Write(ViewportInfo camera) {
        bool centered = camera.IsTwoPointPerspectiveProjection && Left == -Right;
        camera.UnlockFrustumSymmetry();
        camera.IsFrustumLeftRightSymmetric = centered;
        return Fault.Unless(camera.SetFrustum(Left, Right, Bottom, Top, Near, Far), RhinoReason.Declined, this);
    }
}

public sealed record FocalBlur(ViewInfoFocalBlurModes Mode, double Distance, double Aperture, double Jitter, uint Samples) {
    internal static FocalBlur Of(ViewInfo view) => new(view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount);

    internal void Write(ViewInfo view) => (view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount)
        = (Mode, Distance, Aperture, Jitter, Samples);

    internal FocalBlur Toward(FocalBlur end, double share)
        => (Mode, end.Mode) is (ViewInfoFocalBlurModes.Manual, ViewInfoFocalBlurModes.Manual) ? this with {
            Distance = 1d / double.Lerp(1d / double.Max(Distance, float.Epsilon), 1d / double.Max(end.Distance, float.Epsilon), share),
            Aperture = double.Exp2(double.Lerp(double.Log2(double.Max(Aperture, float.Epsilon)), double.Log2(double.Max(end.Aperture, float.Epsilon)), share)),
            Jitter = double.Lerp(Jitter, end.Jitter, share),
        } : this;
}

public sealed record CameraFrustum {
    internal CameraFrustum(Rectangle3d near, Rectangle3d far, bool apex) => (Near, Far, HasApex) = (near, far, apex);

    public Rectangle3d Near { get; }
    public Rectangle3d Far { get; }
    public bool HasApex { get; }

    public Seq<Line> Edges
        => [.. Far.ToPolyline().GetSegments(), .. HasApex ? [] : Near.ToPolyline().GetSegments(),
            .. Indices.Map(index => new Line(HasApex ? Near.Center : Near.Corner(index), Far.Corner(index)))];

    public Fin<Seq<Point2d>> Footprint(Plane plane)
        => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane).Bind(_ =>
            Project(point => plane.ClosestParameter(point, out double x, out double y) ? new Point2d(x, y) : Point2d.Unset));

    private static Seq<int> Indices { get; } = [0, 1, 2, 3];

    internal Fin<Seq<Point2d>> Project(Func<Point3d, Point2d> project) {
        Seq<Point3d> near = HasApex ? [Near.Center] : Indices.Map(Near.Corner);
        return Hull([.. (near + Indices.Map(Far.Corner)).Map(project)]);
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
        && MatchingWindow(other, Near);

    public bool Matches(CameraView other, Tolerances tolerances)
        => other.Conformed(this).ToOption().Exists(view => tolerances.Matches(Pose.Frame, view.Pose.Frame)
            && Pose.Target.DistanceTo(view.Pose.Target) <= tolerances.Absolute
            && Pose.Lens.Paired(view.Pose.Lens, static (_, _) => true, static (_, _) => true,
                (left, right) => left.Up.IsParallelTo(right.Up, tolerances.Angle) is 1).IfNone(noneValue: false)
            && Blur == view.Blur && MatchingWindow(view, (left, right) => Pose.Lens is CameraLens.Parallel
                ? double.Abs(left - right) <= tolerances.Absolute
                : double.Abs(double.Atan(left) - double.Atan(right)) <= tolerances.Angle));

    private bool MatchingWindow(CameraView other, Func<double, double, bool> close) {
        (Interval x, Interval y) = WindowAt(1d);
        (Interval otherX, Interval otherY) = other.WindowAt(1d);
        return Window.IsValid && other.Window.IsValid && close(x.T0, otherX.T0) && close(x.T1, otherX.T1) && close(y.T0, otherY.T0) && close(y.T1, otherY.T1);
    }

    private static bool Near(double left, double right)
        => RhinoMath.EpsilonEquals(left, right, RhinoMath.ZeroTolerance * double.Max(1d, double.Max(double.Abs(left), double.Abs(right))));

    // --- [TRANSFORMS]

    public Fin<Transform> Map(CoordinateSystem source, CoordinateSystem destination, bool normalizeScreen = false, Option<BoundingBox> depth = default)
        => (source, destination) switch {
            (CoordinateSystem.Camera, CoordinateSystem.World) when Pose.Frame.IsValid
                => Transform.PlaneToPlane(Plane.WorldXY, Pose.Frame),
            (CoordinateSystem.World, CoordinateSystem.Camera) when Pose.Frame.IsValid
                => Transform.PlaneToPlane(Pose.Frame, Plane.WorldXY),
            _ => Read<Transform>(camera => (!normalizeScreen || camera.SetScreenPort(0, 1, 1, 0, 0, 1)) && depth.ForAll(box => camera.SetFrustumNearFar(box))
                && camera.GetXform(source, destination) is { IsValid: true } transform ? transform : Fault.Of(RhinoReason.Declined, (source, destination))),
        };

    private Fin<T> Read<T>(Func<ViewportInfo, Fin<T>> read)
        => Projection().Bind(camera => {
            using (camera)
                return read(camera);
        });

    public Fin<(Point2d Normalized, double PixelsPerUnit)> Project(Point3d point)
        => Read(camera =>
            from at in Viewports.ClientPoint(camera.GetXform(CoordinateSystem.World, CoordinateSystem.Screen), point).ToFin(Fault.Of(RhinoReason.Invalid, point))
            let pixels = camera.GetWorldToScreenScale(point)
            from projected in Fault.Unless(pixels is > 0d and < double.PositiveInfinity, RhinoReason.Declined, point)
            select (new Point2d(at.X / Pixels.Width, at.Y / Pixels.Height), pixels));

    public Fin<Line> Sight(Point2d normalized)
        => Read(camera => normalized.IsValid
            ? Viewports.Sight(camera.GetFrustumLine(normalized.X * Pixels.Width, normalized.Y * Pixels.Height), camera.CameraZ).ToFin(Fault.Of(RhinoReason.Declined, normalized))
            : Fault.Of(RhinoReason.Invalid, normalized));

    // --- [FRAMING]

    public double TargetDepth => -Pose.Frame.DistanceTo(Pose.Target);

    public Rectangle3d Sheet => SheetAt(TargetDepth);

    public Option<double> HorizontalFieldOfView
        => Conversions.Present(Pose.Lens is not CameraLens.Parallel && Window.IsValid && Window.Near > 0d,
            double.Atan2(Window.Right, Window.Near) - double.Atan2(Window.Left, Window.Near));

    public double HorizontalWidth => double.Abs(Sheet.Width);

    public Option<UnitsNet.Length> EquivalentFocalLength
        => Pose.Lens is CameraLens.Parallel ? None : Read<double>(static camera => camera.Camera35mmLensLength).ToOption()
            .Filter(static length => length is > 0d and < double.PositiveInfinity).Map(static length => UnitsNet.Length.FromMillimeters(length));

    public Fin<CameraView> WithEquivalentFocalLength(UnitsNet.Length focalLength)
        => from available in Fault.Unless(Pose.Lens is not CameraLens.Parallel, RhinoReason.Unsupported, Pose.Lens)
           let millimeters = focalLength.Millimeters.ToDouble()
           from positive in Fault.Unless(millimeters is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, focalLength)
           from window in Read(camera => {
               camera.Camera35mmLensLength = millimeters;
               return FrustumWindow.Read(camera);
           })
           from framed in Reframed(window)
           select framed;

    public Fin<CameraView> WithHorizontalFieldOfView(double radians) => WithFieldOfView(CameraMeasureAxis.Horizontal, radians);

    internal Fin<CameraView> WithFieldOfView(CameraMeasureAxis axis, double radians)
        => from available in Fault.Unless(Pose.Lens is not CameraLens.Parallel, RhinoReason.Unsupported, Pose.Lens)
           from window in Fault.Unless(Window.IsValid && Window.Near > 0d, RhinoReason.Invalid, Window)
           from valid in Fault.Unless(radians is > 0d and < double.Pi, RhinoReason.OutOfRange, radians)
           from framed in Reframed(Window.Expanded(CameraMeasure.Scale(Window, axis, radians)))
           select framed;

    internal Fin<CameraView> WithProjectionWidth(double width)
        => Reframed(Window.Expanded(width / Window.Width));

    public Fin<CameraView> WithHorizontalWidth(double width)
        => from available in Fault.Unless(Pose.Lens is CameraLens.Parallel, RhinoReason.Unsupported, Pose.Lens)
           from window in Fault.Unless(Window.IsValid, RhinoReason.Invalid, Window)
           from valid in Fault.Unless(width is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, width)
           from framed in Reframed(Window.Expanded(width / HorizontalWidth))
           select framed;

    private Fin<CameraView> Reframed(FrustumWindow window)
        => from framed in Fault.Unless(window.IsValid, RhinoReason.OutOfRange, window)
           let lens = Pose.Lens.Framing(window)
           from valid in lens.Valid
           select this with { Window = window, Pose = Pose with { Lens = lens } };

    // --- [POSES]

    public Fin<CameraView> Aimed(Point3d location, Point3d target)
        => Pose.Aimed(location, target, Pose.Lens is CameraLens.TwoPoint two && !two.Up.IsZero ? two.Up : Pose.Frame.YAxis)
            .Bind(pose => pose.Lens is CameraLens.TwoPoint ? Leveled(pose) : this with { Pose = pose });

    internal Fin<CameraView> Swung(Point3d location, Point3d target)
        => Pose.Lens switch {
            CameraLens.TwoPoint => Aimed(location, target),
            CameraLens.Parallel or CameraLens.Perspective =>
                from sight in Conversions.Present(new Line(location, target)).ToFin(Fault.Of(RhinoReason.Invalid, (location, target)))
                let turn = Transform.Rotation(new Line(Pose.Frame.Origin, Pose.Target).UnitTangent, sight.UnitTangent, Point3d.Origin)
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

    public Fin<CameraView> Upright(Vector3d up)
        => from lens in Pose.Lens switch {
            CameraLens.Perspective(var radians) => new CameraLens.TwoPoint(radians, up),
            CameraLens.TwoPoint shifted => shifted with { Up = up },
            CameraLens.Parallel => Fin.Fail<CameraLens.TwoPoint>(Fault.Of(RhinoReason.Unsupported, Pose.Lens)),
        }
           from level in (this with { Pose = Pose with { Lens = lens } }).Aimed(Pose.Frame.Origin, Pose.Target)
           select level;

    public Fin<CameraView> WithPose(CameraPose pose)
        => Pose.Lens.Paired(pose.Lens, static (start, end) => end.Extent / start.Extent,
            static (start, end) => double.Tan(end.Radians) / double.Tan(start.Radians),
            static (start, end) => double.Tan(end.Radians) / double.Tan(start.Radians))
            .Match(Some: scale => (this with { Pose = pose }).Reframed(Window.Scaled(scale)),
                None: () => Read(camera => pose.Write(camera).Bind(_ => CameraSource.Viewed(camera, Pixels, Unit, Blur))));

    private Fin<CameraView> Leveled(CameraPose aimed) {
        double nextDepth = -aimed.Frame.DistanceTo(aimed.Target);
        return from depth in Fault.Unless(nextDepth > 0d, RhinoReason.Invalid, nextDepth)
               let previous = TargetDepth > 0d ? (Pose.Target - Pose.Frame.Origin) * Pose.Frame.YAxis / TargetDepth : 0d
               let shift = Window.Near * ((aimed.Target - aimed.Frame.Origin) * aimed.Frame.YAxis / nextDepth - previous)
               from framed in (this with { Pose = aimed }).Reframed(Window with { Bottom = Window.Bottom + shift, Top = Window.Top + shift })
               select framed;
    }

    // --- [FRUSTUM]

    public Option<UnitRect> VisibleWindow(CameraView viewer, Tolerances tolerances) {
        CameraView current = viewer.In(Unit);
        (Interval x, Interval y) = WindowAt(1d);
        (Interval across, Interval up) = current.WindowAt(1d);
        return (Pose == current.Pose || Pose.Matches(current.Pose, tolerances)) && Window.IsValid && current.Window.IsValid
            ? from low in Point(across.T0, up.T1)
              from high in Point(across.T1, up.T0)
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
        return Pose.Lens is CameraLens.Parallel lens
            ? (Scaled(Window.Left, Window.Right, lens.Scale.X), Scaled(Window.Bottom, Window.Top, lens.Scale.Y))
            : (new Interval(Window.Left * (distance / Window.Near), Window.Right * (distance / Window.Near)),
                new Interval(Window.Bottom * (distance / Window.Near), Window.Top * (distance / Window.Near)));

        static Interval Scaled(double from, double to, double scale) => scale is 1d ? new(from, to)
            : new(double.Lerp(from, to, (1d - 1d / scale) / 2d), double.Lerp(from, to, (1d + 1d / scale) / 2d));
    }

    // --- [CONVERSIONS]

    public CameraView In(LengthUnit unit) {
        return unit == Unit ? this : Dilated(LengthUnit.Scale(Unit, in unit));

        CameraView Dilated(double scale)
            => this with {
                Unit = unit,
                Pose = new CameraPose(Pose.Frame with { Origin = Pose.Frame.Origin * scale }, Pose.Target * scale,
                    Pose.Lens is CameraLens.Parallel parallel ? parallel with { Extent = parallel.Extent * scale } : Pose.Lens),
                Window = Window.Scaled(scale) with { Near = Window.Near * scale, Far = Window.Far * scale },
                Blur = Blur.Map(blur => blur with { Distance = blur.Distance * scale }),
            };
    }

    public Fin<CameraView> Sized(Size pixels, Option<UnitRect> kept = default) {
        return from valid in Fault.Unless(pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, pixels)
               from measured in Fault.Unless(Window.IsValid, RhinoReason.Invalid, Window)
               let aspect = (double)pixels.Width / pixels.Height
               let side = double.Min(Window.Width, Window.Height)
               let window = pixels == Pixels ? Window : Window.Sized(side * double.Max(1d, aspect), side * double.Max(1d, 1d / aspect))
               from framed in Fault.Unless(window.IsValid, RhinoReason.OutOfRange, window)
               from held in kept.Map(area => Widened(window, area)).Filter(static scale => scale > 1d)
                   .Traverse(scale => Reframed(window.Expanded(scale))).As()
               select held.IfNone(() => this with { Window = window }) with { Pixels = pixels };

        double Widened(FrustumWindow window, UnitRect area)
            => double.Max(Reach(area.Low.X, area.High.X) * Window.Width / window.Width, Reach(area.Low.Y, area.High.Y) * Window.Height / window.Height);

        static double Reach(Fraction low, Fraction high) => 2d * double.Max(0.5d - (float)low, (float)high - 0.5d);
    }

    public Fin<CameraView> Conformed(CameraView format) => In(format.Unit).Sized(format.Pixels);

    public Fin<CameraView> Cropped(Rectangle area)
        => from valid in Fault.Unless(Viewports.Fits(area, Pixels), RhinoReason.OutOfRange, (area, Pixels))
           let window = area.Size == Pixels ? Window : Subwindow(area)
           from measured in Fault.Unless(window.IsValid, RhinoReason.Invalid, window)
           select this with { Pixels = area.Size, Window = window };

    private FrustumWindow Subwindow(Rectangle area) {
        (Interval x, Interval y) = WindowAt(Window.Near);
        double centerX = double.Lerp(x.T0, x.T1, (area.Left + area.Width / 2d) / Pixels.Width);
        double centerY = double.Lerp(y.T0, y.T1, 1d - (area.Top + area.Height / 2d) / Pixels.Height);
        double width = Window.Width * ((double)area.Width / Pixels.Width) / 2d;
        double height = Window.Height * ((double)area.Height / Pixels.Height) / 2d;
        return Window with { Left = centerX - width, Right = centerX + width, Bottom = centerY - height, Top = centerY + height };
    }

    public Fin<(CameraView Padded, Rectangle DataWindow)> Overscanned(double share)
        => from valid in Fault.Unless(Pixels is { Width: > 0, Height: > 0 } && share is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (Pixels, share))
           let horizontal = double.Round(Pixels.Width * share, MidpointRounding.AwayFromZero)
           let vertical = double.Round(Pixels.Height * share, MidpointRounding.AwayFromZero)
           from fits in Fault.Unless(horizontal <= (int.MaxValue - Pixels.Width) / 2 && vertical <= (int.MaxValue - Pixels.Height) / 2,
               RhinoReason.OutOfRange, (Pixels, share))
           let size = new Size(Pixels.Width + 2 * (int)horizontal, Pixels.Height + 2 * (int)vertical)
           let padded = size == Pixels ? Window : Subwindow(new Rectangle(-(int)horizontal, -(int)vertical, size.Width, size.Height))
           from measured in Fault.Unless(padded.IsValid, RhinoReason.Invalid, padded)
           select (this with { Pixels = size, Window = padded }, new Rectangle((int)horizontal, (int)vertical, Pixels.Width, Pixels.Height));

    public Fin<ViewportInfo> Projection(Option<Guid> viewport = default)
        => Owned(static () => new ViewportInfo(), camera => Projected(camera).Map(_ => viewport.Iter(id => camera.Id = id)));

    public Fin<ViewInfo> Info() => Owned(static () => new ViewInfo(), Write);

    public Fin<Unit> Write(ViewInfo view)
        => Projected(view.Viewport).Map(_ => Blur.Iter(blur => blur.Write(view)));

    internal Fin<Unit> Projected(ViewportInfo camera)
        => from sized in Fault.Unless(Pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, Pixels)
           from posed in Pose.Write(camera)
           from framed in Window.Write(camera)
           from placed in Fault.Unless(camera.SetScreenPort(new Rectangle(System.Drawing.Point.Empty, Pixels), 0, 1), RhinoReason.Declined, Pixels)
           select placed;

    private static Fin<T> Owned<T>(Func<T> acquire, Func<T, Fin<Unit>> fill) where T : IDisposable
        => Try.lift(acquire).Run().Bind(held => Try.lift(() => fill(held)).Run().Map(_ => held).MapFail(error => {
            held.Dispose();
            return error;
        }));

    // --- [VIEWPORTS]

    public Fin<Unit> Write(RhinoViewport viewport)
        => CameraPose.Edit(viewport, Projected).Map(_ => Blur.Iter(blur => Focus(viewport, blur)));

    public IO<Seq<Guid>> Write(RhinoDoc doc, ViewportSet viewports, Option<Redraw> redraw = default, bool record = false)
        => Written(doc, viewports, _ => IO.pure(this), redraw, record);

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, ViewportSet viewports, Func<CameraView, Fin<CameraView>> change, Option<Redraw> redraw = default, bool record = false)
        => Written(doc, viewports, row => CameraSource.Read(doc, row).Bind(shown => IO.lift(change(shown))), redraw, record);

    private static IO<Seq<Guid>> Written(RhinoDoc doc, ViewportSet viewports, Func<ViewportRef, IO<CameraView>> camera, Option<Redraw> redraw, bool record)
        => Viewports.Edit(doc, viewports, row =>
            from view in camera(row)
            from placed in IO.lift(() => view.Fitted(doc, row).Bind(fitted => fitted.Placed(doc, row, record)))
            from drawn in when(redraw.IsNone, IO.lift(row.View.Redraw)).As()
            select placed, redraw.IfNone(static () => new Redraw.Silent()));

    internal Fin<CameraView> Fitted(RhinoDoc doc, ViewportRef row) => In(Viewports.Units(doc, row.Viewport)).Sized(row.Viewport.Size);

    internal unsafe Fin<Unit> Placed(RhinoDoc doc, ViewportRef row, bool record)
        => Fault.Unless(!row.ProjectionLocked, RhinoReason.Declined, row.Viewport.Id).Bind(_ => {
            using ViewportInfo projection = new(row.Viewport);
            return Projected(projection)
                .Bind(_ => row.View is not RhinoPageView && Native.Available
                    ? HostNative.rhino_viewport_camera_set(doc.RuntimeSerialNumber, row.Viewport.Id, (ON_Viewport*)Interop.NativeNonConstPointer(projection), record).ToFin(row.Viewport.Id, unit)
                    : CameraPose.Applied(row.Viewport, projection, record))
                .Map(_ => Blur.Iter(blur => Focus(row.Viewport, blur)));
        });

    public IO<T> Within<T>(RhinoDoc doc, ViewportTarget target, IO<T> body)
        => IO.env.Bind(scope => Viewports.With(doc, target, row => IO.lift(() => In(Viewports.Units(doc, Some(row.Viewport)))).OnMainThread
            .Bind(camera => Within(row, camera.Projected, body.Scoped(scope), camera.Blur))));

    internal static IO<T> Within<T>(ViewportRef row, Func<ViewportInfo, Fin<Unit>> project, IO<T> body, Option<FocalBlur> focus = default)
        => (from held in use(IO.lift(() => new ViewportInfo(row.Viewport) { TargetPoint = row.Viewport.CameraTarget }).OnMainThread)
            from prior in focus.Traverse(_ => use(IO.lift(() => new ViewInfo(row.Viewport)).OnMainThread).Map(FocalBlur.Of)).As()
            from projection in use(() => new ViewportInfo(held))
            from value in IO.lift(() => project(projection).Bind(_ => CameraPose.Applied(row.Viewport, projection))).OnMainThread.Using(
                _ => (IO.lift(() => focus.Iter(blur => Focus(row.Viewport, blur))) >> row.Commit).OnMainThread >> body,
                _ => (IO.lift(() => CameraPose.Applied(row.Viewport, held).Map(_ => prior.Iter(blur => Focus(row.Viewport, blur)))) >> row.Commit).OnMainThread)
            select value).Bracket();

    internal static void Focus(RhinoViewport viewport, FocalBlur blur) {
        using ViewInfo view = new(viewport);
        blur.Write(view);
    }
}
