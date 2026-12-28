using System.ComponentModel;
using System.Drawing;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The part of its lens a camera shows, at the nearer of the two distances between which it sees")]
public sealed record FrustumWindow(double Left, double Right, double Bottom, double Top, double Near, double Far) {
    public double Width => Right - Left;

    public double Height => Top - Bottom;

    public double Aspect => Height is 0d ? 0d : Width / Height;

    public bool IsValid
        => Width is > 0d and < double.PositiveInfinity && Height is > 0d and < double.PositiveInfinity
        && RhinoMath.IsValidDouble(Near) && RhinoMath.IsValidDouble(Far) && Far > Near;

    [Description("Half the shorter side, which the field of view of a lens is measured to")]
    public double ShorterHalf => double.Min(Width, Height) / 2d;

    internal double CenterX => double.Lerp(Left, Right, 0.5d);

    internal double CenterY => double.Lerp(Bottom, Top, 0.5d);

    internal double Reach(bool acrossAlone) {
        double across = double.Max(Right, -Left);
        return acrossAlone ? across : double.Min(across, double.Max(Top, -Bottom));
    }

    internal FrustumWindow Sized(double width, double height) => this with {
        Left = CenterX - width / 2d,
        Right = CenterX + width / 2d,
        Bottom = CenterY - height / 2d,
        Top = CenterY + height / 2d,
    };

    internal FrustumWindow Expanded(double scale) => Sized(Width * scale, Height * scale);

    internal FrustumWindow Scaled(double scale) => this with { Left = Left * scale, Right = Right * scale, Bottom = Bottom * scale, Top = Top * scale };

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

    internal static Fin<FrustumWindow> Of(ViewportInfo camera)
        => camera.IsValidFrustum && camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far)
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

[Description("A camera with the picture it takes: where it stands, what it looks at, its lens, and the window of that lens the picture shows. It stands at the origin of its frame and looks against the Z axis")]
public sealed record CameraView(Plane Frame, Point3d Target, CameraLens Lens, FrustumWindow Window, Size Pixels, LengthUnit Unit) {
    public Option<FocalBlur> Blur { get; init; }

    // --- [READING]

    public static Fin<CameraView> Of(ViewportInfo camera, Size pixels, LengthUnit unit, Option<FocalBlur> blur = default)
        => from frame in Fault.Unless(camera.GetCameraFrame(out Point3d location, out Vector3d x, out Vector3d y, out _), RhinoReason.Invalid, camera.CameraLocation)
               .Map(_ => new Plane(location, x, y))
           from window in FrustumWindow.Of(camera)
           let target = Conversions.Present(camera.TargetPoint).IfNone(() => camera.FrustumCenterPoint(camera.TargetDistance(useFrustumCenterFallback: true)))
           from aimed in Fault.Unless(target.IsValid, RhinoReason.Invalid, target)
           select new CameraView(frame, target, CameraLens.Of(camera, window), window, pixels, unit) { Blur = blur };

    public static Fin<CameraView> Of(ViewInfo view, RhinoDoc doc) {
        ViewportInfo camera = view.Viewport;
        Size pixels = camera.ScreenPort.Size;
        return Of(camera, pixels is { Width: > 0, Height: > 0 } ? pixels : view.RenderingSize,
            view.ViewType is ViewType.PageView ? doc.PageUnits : doc.ModelUnits, Some(FocalBlur.Of(view)));
    }

    public static Fin<CameraView> Of(RhinoViewport viewport, RhinoDoc doc)
        => Viewports.ReadInfo(viewport, view => Of(view.Viewport, viewport.Size, Viewports.Units(doc, Some(viewport)), Some(FocalBlur.Of(view))));

    public static IO<CameraView> Read(RhinoDoc doc, ViewportTarget target) => Viewports.With(doc, target, row => Read(doc, row));

    public static IO<CameraView> Read(RhinoDoc doc, ViewportRef row) => IO.lift(() => Of(row.Viewport, doc)).OnMainThread;

    public static IO<CameraView> Read(RhinoDoc doc, NamedViewState view) => view.Read(doc, stored => IO.lift(() => Of(stored, doc)));

    [Description("The camera a view would take to show something. The view stays as it is")]
    public static IO<CameraView> Read(RhinoDoc doc, ViewportTarget target, CameraFit fit)
        => Viewports.With(doc, target, row =>
            from fitted in CameraFit.Fitted(fit, row)
            from camera in IO.lift(() => Of(fitted, row.Viewport.Size, Viewports.Units(doc, Some(row.Viewport)), Some(Viewports.ReadInfo(row.Viewport, FocalBlur.Of))))
            select camera).OnMainThread;

    [Description("The cameras of several viewports, without one that has no valid camera")]
    public static IO<Seq<(Guid Viewport, CameraView Camera)>> Read(RhinoDoc doc, ViewportSet viewports)
        => Viewports.Resolve(doc, viewports).Map(rows => rows.Choose(row => Of(row.Viewport, doc).ToOption().Map(camera => (row.Id, camera))).Strict())
            .Bracket().OnMainThread;

    [Description("The camera of a view as a person moves it. None while the view is missing")]
    public static StateReading<Option<(Guid Viewport, CameraView Camera)>> Live(RhinoDoc doc, ViewportTarget target) {
        Atom<Option<(Guid Viewport, CameraView Camera)>> last = Atom(Option<(Guid Viewport, CameraView Camera)>.None);
        IO<Option<(Guid Viewport, CameraView Camera)>> read = (Viewports.With(doc, target, row =>
            Read(doc, row).Map(camera => Some((Viewport: row.Id, Camera: camera))))
            | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<(Guid Viewport, CameraView Camera)>.None)))
            .Bind(next => last.SwapIO(prior => next.Exists(current => prior.Exists(previous =>
                previous.Viewport == current.Viewport && previous.Camera.SameProjection(current.Camera))) ? prior : next)).OnMainThread;
        return new(read, new HostEvent<Option<(Guid Viewport, CameraView Camera)>>(nameof(Live), deliver =>
            Viewports.Changed(doc).PerTurn().Within(_ => read.Bind(view => IO.lift(() => deliver(view)))))
            .Distinct(static _ => unit, static view => view).Signal().Feed);
    }

    // --- [COMPARISON]

    public bool SameProjection(CameraView other)
        => SameFraming(other) && Near(Window.Near, other.Window.Near) && Near(Window.Far, other.Window.Far);

    [Description("Shows the same picture, whatever the two distances between which each camera sees")]
    public bool SameFraming(CameraView other)
        => Pixels == other.Pixels && Unit == other.Unit && Blur == other.Blur && Lens.Alike(other.Lens) && Near(Lens.Size, other.Lens.Size)
        && Frame.EpsilonEquals(other.Frame, RhinoMath.ZeroTolerance) && Target.EpsilonEquals(other.Target, RhinoMath.ZeroTolerance)
        && MatchingWindow(other, Near);

    [Description("Shows the same picture at the size of the other")]
    public bool Matches(CameraView other, Tolerances tolerances)
        => other.Conformed(this).ToOption().Exists(view => Aligned(view, tolerances) && Blur == view.Blur && MatchingWindow(view, (left, right) => Lens is CameraLens.Parallel
            ? double.Abs(left - right) <= tolerances.Absolute
            : double.Abs(double.Atan(left) - double.Atan(right)) <= tolerances.Angle));

    [Description("Looks from the same place the same way through the same lens, whatever part of the picture each keeps")]
    public bool StandsWith(CameraView other, Tolerances tolerances)
        => Aligned(other, tolerances) && double.Abs(Lens.Size - other.Lens.Size) <= (Lens is CameraLens.Parallel ? tolerances.Absolute : tolerances.Angle);

    private bool Aligned(CameraView other, Tolerances tolerances)
        => tolerances.Matches(Frame, other.Frame) && Target.DistanceTo(other.Target) <= tolerances.Absolute && Lens.Alike(other.Lens);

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
            (CoordinateSystem.Camera, CoordinateSystem.World) when Frame.IsValid => Transform.PlaneToPlane(Plane.WorldXY, Frame),
            (CoordinateSystem.World, CoordinateSystem.Camera) when Frame.IsValid => Transform.PlaneToPlane(Frame, Plane.WorldXY),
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

    [Description("Unit direction on the picture plane of a point receding along level ground at the given camera depth")]
    public Option<Vector3d> Receding(Point3d origin, UnitsNet.Length depth) {
        Vector3d forward = -Frame.ZAxis;
        Vector3d level = new(forward.X, forward.Y, 0d);
        double span = Quantities.As(depth, Unit);
        Vector3d ray = origin - Frame.Origin;
        double at = ray * forward;
        return from screen in Map(CoordinateSystem.World, CoordinateSystem.Screen).ToOption()
               where span is > 0d and < double.PositiveInfinity && at > RhinoMath.ZeroTolerance && !level.IsTiny(RhinoMath.ZeroTolerance)
               let seen = Lens is CameraLens.Parallel ? origin + forward * (span - at) : Frame.Origin + ray * (span / at)
               let movement = screen * (seen + level / level.Length * span) - screen * seen
               let projected = Frame.XAxis * movement.X - Frame.YAxis * movement.Y
               where projected.IsValid && !projected.IsTiny(RhinoMath.ZeroTolerance)
               select projected / projected.Length;
    }

    public Fin<Line> Sight(Point2d normalized)
        => Read(camera => normalized.IsValid
            ? Viewports.Sight(camera.GetFrustumLine(normalized.X * Pixels.Width, normalized.Y * Pixels.Height), camera.CameraZ).ToFin(Fault.Of(RhinoReason.Declined, normalized))
            : Fault.Of(RhinoReason.Invalid, normalized));

    // --- [POSES]

    [Description("Placed and turned toward a target, with the side stated up, or the one that is up now")]
    public Fin<CameraView> Aimed(Point3d location, Point3d target, Option<Vector3d> up = default) {
        Vector3d back = location - target;
        Vector3d rise = up.IfNone(Frame.YAxis);
        bool level = Lens is CameraLens.Perspective { TwoPoint: true };
        return from valid in Fault.Unless(location.IsValid && target.IsValid && back.Unitize() && rise.Unitize(), RhinoReason.Invalid, (location, target, rise))
               let across = Vector3d.CrossProduct(rise, back)
               let plane = level ? new Plane(location, across, rise)
                   : across.IsTiny() ? new Plane(location, back) : new Plane(location, across, Vector3d.CrossProduct(back, across))
               from frame in Conversions.Present(plane).ToFin(Fault.Of(RhinoReason.Invalid, (location, target, rise)))
               let aimed = this with { Frame = frame, Target = target }
               from view in level ? Shifted(aimed) : aimed
               select view;
    }

    private Fin<CameraView> Shifted(CameraView aimed)
        => from depth in Fault.Unless(aimed.TargetDepth > 0d, RhinoReason.Invalid, aimed.TargetDepth)
           let shift = Window.Near * (aimed.TargetSlope - (TargetDepth > 0d ? TargetSlope : 0d))
           from framed in aimed.Reframed(Window with { Bottom = Window.Bottom + shift, Top = Window.Top + shift })
           select framed;

    private double TargetSlope => (Target - Frame.Origin) * Frame.YAxis / TargetDepth;

    [Description("Keeps upright lines upright from here on, by shifting the lens where an aim would tilt the camera")]
    public Fin<CameraView> Upright(Vector3d up)
        => Lens is CameraLens.Perspective lens
            ? (this with { Lens = lens with { TwoPoint = true } }).Aimed(Frame.Origin, Target, up)
            : Fault.Of(RhinoReason.Unsupported, Lens);

    [Description("The same camera with another lens. A part cut from the picture stays the same part")]
    public Fin<CameraView> Through(CameraLens lens)
        => from valid in lens.Valid
           let window = Window.Scaled(lens.HalfAt(Window.Near) / Lens.HalfAt(Window.Near))
           from framed in Fault.Unless(window.IsValid, RhinoReason.OutOfRange, window)
           select this with { Window = window, Lens = lens };

    internal CameraView Rotated(Transform rotation)
        => this with { Frame = new Plane(rotation * Frame.Origin, rotation * Frame.XAxis, rotation * Frame.YAxis), Target = rotation * Target };

    internal Fin<CameraView> Swung(Point3d location, Point3d target)
        => Lens is CameraLens.Perspective { TwoPoint: true }
            ? Aimed(location, target)
            : from sight in Conversions.Present(new Line(location, target)).ToFin(Fault.Of(RhinoReason.Invalid, (location, target)))
              let turn = Transform.Rotation(new Line(Frame.Origin, Target).UnitTangent, sight.UnitTangent, Point3d.Origin)
              let frame = new Plane(location, turn * Frame.XAxis, turn * Frame.YAxis)
              from framed in Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame)
              select this with { Frame = frame, Target = target };

    [Description("The way to another camera, by a share from 0 to 1. It turns around what is looked at, and never cuts through it")]
    public Func<double, Fin<CameraView>> Toward(CameraView destination) {
        CameraView end = destination.In(Unit);
        Line offsets = new(Offset, end.Offset);
        Line targets = new(Target, end.Target);
        Quaternion start = Quaternion.Rotation(Plane.WorldXY, Frame);
        Quaternion finish = Quaternion.Rotation(Plane.WorldXY, end.Frame);
        Quaternion nearest = (start.Conjugate * finish).A < 0d ? finish * -1d : finish;
        bool perspective = end.Lens is CameraLens.Perspective;
        bool blend = perspective == (Lens is CameraLens.Perspective);
        return progress => progress switch {
            0d => this,
            1d => end,
            > 0d and < 1d =>
                from frame in Fault.Unless(Quaternion.Slerp(start, nearest, progress).GetRotation(out Plane turned), RhinoReason.Invalid, progress).Map(_ => turned)
                let target = targets.PointAt(progress)
                let offset = offsets.PointAt(progress)
                from view in (end with {
                    Frame = frame with { Origin = (frame with { Origin = target }).PointAt(offset.X, offset.Y, offset.Z) },
                    Target = target,
                    Blur = Blur.Map(blur => end.Blur.Fold(blur, (opening, closing) => opening.Toward(closing, progress))),
                }).Reframed(blend ? Window.Between(end.Window, progress, perspective) : end.Window)
                select view,
            _ => Fault.Of(RhinoReason.OutOfRange, progress),
        };
    }

    private Point3d Offset => (Frame with { Origin = Target }).RemapToPlaneSpace(Frame.Origin, out Point3d local) ? local : Point3d.Unset;

    // --- [FRAMING]

    public double TargetDepth => -Frame.DistanceTo(Target);

    [Description("The picture as a rectangle in the model, at the distance of the target")]
    public Rectangle3d Sheet => SheetAt(TargetDepth);

    public Rectangle3d SheetAt(double distance) {
        (Interval x, Interval y) = WindowAt(distance);
        return new Rectangle3d(Frame with { Origin = Frame.Origin - distance * Frame.ZAxis }, x, y);
    }

    private (Interval X, Interval Y) WindowAt(double distance) {
        return Lens is CameraLens.Parallel { Scale: var scale }
            ? (Scaled(Window.Left, Window.Right, scale.X), Scaled(Window.Bottom, Window.Top, scale.Y))
            : (new Interval(Window.Left * (distance / Window.Near), Window.Right * (distance / Window.Near)),
                new Interval(Window.Bottom * (distance / Window.Near), Window.Top * (distance / Window.Near)));

        static Interval Scaled(double from, double to, double scale) => scale is 1d ? new(from, to)
            : new(double.Lerp(from, to, (1d - 1d / scale) / 2d), double.Lerp(from, to, (1d + 1d / scale) / 2d));
    }

    internal Fin<CameraView> Reframed(FrustumWindow window)
        => from framed in Fault.Unless(window.IsValid, RhinoReason.OutOfRange, window)
           let lens = Lens.Framing(window)
           from valid in lens.Valid
           select this with { Window = window, Lens = lens };

    [Description("The part of this picture another camera at the same place shows")]
    public Option<UnitRect> VisibleWindow(CameraView viewer, Tolerances tolerances) {
        CameraView current = viewer.In(Unit);
        (Interval x, Interval y) = WindowAt(1d);
        (Interval across, Interval up) = current.WindowAt(1d);
        return StandsWith(current, tolerances) && Window.IsValid && current.Window.IsValid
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

    // --- [FRUSTUM]

    [Description("Edges of the space the camera sees between two distances. From 0 they start at its eye")]
    public Fin<Seq<Line>> Edges(Interval depths) {
        return Corners(depths).Map(static seen => (Ring(seen.Far) + (seen.Near.Count > 1 ? Ring(seen.Near) : [])
            + seen.Far.Map((corner, index) => new Line(seen.Near[seen.Near.Count > 1 ? index : 0], corner))).Strict());

        static Seq<Line> Ring(Seq<Point3d> corners) => corners.Zip(corners.Tail.Add(corners[0]), static (start, end) => new Line(start, end));
    }

    [Description("Outline on a plane of what the camera sees between two distances")]
    public Fin<Seq<Point2d>> Footprint(Plane plane, Interval depths)
        => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane)
            .Bind(_ => Outline(depths, point => plane.ClosestParameter(point, out double x, out double y) ? new Point2d(x, y) : Point2d.Unset));

    internal Fin<Seq<Point2d>> Outline(Interval depths, Func<Point3d, Point2d> project)
        => Corners(depths).Bind(seen => {
            Point2d[] vertices = [.. (seen.Near + seen.Far).Map(project)];
            return Fault.Unless(System.Array.TrueForAll(vertices, static point => point.IsValid), RhinoReason.Invalid, vertices).Map(_ => {
                using PolylineCurve? curve = PolylineCurve.CreateConvexHull2d(vertices, out int[] indices);
                return curve is null
                    ? Seq(vertices.MinBy(static point => (point.X, point.Y)), vertices.MaxBy(static point => (point.X, point.Y))).Distinct().Strict()
                    : toSeq(indices.Take(indices.Length - 1).Select(index => vertices[index])).Strict();
            });
        });

    private Fin<(Seq<Point3d> Near, Seq<Point3d> Far)> Corners(Interval depths) {
        return from valid in Fault.Unless(Frame.IsValid && Window.IsValid && (Lens is CameraLens.Parallel || Window.Near > 0d)
                   && depths is { IsIncreasing: true, T0: >= 0d, T1: < double.PositiveInfinity }, RhinoReason.Invalid, (this, depths))
               let near = depths.T0 is 0d && Lens is CameraLens.Perspective ? Seq(Frame.Origin) : Around(SheetAt(depths.T0))
               let far = Around(SheetAt(depths.T1))
               from finite in Fault.Unless((near + far).ForAll(static corner => corner.IsValid), RhinoReason.Invalid, depths)
               select (near, far);

        static Seq<Point3d> Around(Rectangle3d sheet) => [sheet.Corner(0), sheet.Corner(1), sheet.Corner(2), sheet.Corner(3)];
    }

    // --- [CONVERSIONS]

    public CameraView In(LengthUnit unit) {
        return unit == Unit ? this : Dilated(LengthUnit.Scale(Unit, in unit));

        CameraView Dilated(double scale)
            => this with {
                Unit = unit,
                Frame = Frame with { Origin = Frame.Origin * scale },
                Target = Target * scale,
                Lens = Lens is CameraLens.Parallel parallel ? parallel with { Extent = parallel.Extent * scale } : Lens,
                Window = Window.Scaled(scale) with { Near = Window.Near * scale, Far = Window.Far * scale },
                Blur = Blur.Map(blur => blur with { Distance = blur.Distance * scale }),
            };
    }

    [Description("The picture at another size and aspect, around the same center. Its shorter side is kept, or more where a part of it has to stay in")]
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

    [Description("A part of the picture as a picture of its own, through the same lens")]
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

    // --- [HOST_VALUES]

    public Fin<ViewportInfo> Projection(Option<Guid> viewport = default)
        => Owned(static () => new ViewportInfo(), camera => Write(camera).Map(_ => viewport.Iter(id => camera.Id = id)));

    public Fin<ViewInfo> Info() => Owned(static () => new ViewInfo(), Write);

    private static Fin<T> Owned<T>(Func<T> acquire, Func<T, Fin<Unit>> fill) where T : IDisposable
        => Try.lift(acquire).Run().Bind(held => Try.lift(() => fill(held)).Run().Map(_ => held).MapFail(error => {
            held.Dispose();
            return error;
        }));

    public Fin<Unit> Write(ViewportInfo camera)
        => from sized in Fault.Unless(Pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, Pixels)
           from placed in Fault.Unless(Frame.IsValid && Target.IsValid, RhinoReason.Invalid, (Frame, Target))
           from lens in Lens.Valid
           from unlocked in Try.lift(camera.UnlockCamera).Run()
           let turn = Transform.Rotation(camera.CameraX, camera.CameraY, camera.CameraZ, Frame.XAxis, Frame.YAxis, Frame.ZAxis)
           from aimed in Fault.Unless(camera.SetCameraLocation(Point3d.Origin) && camera.TransformCamera(turn), RhinoReason.Declined, Frame)
           from projected in Lens.Project(camera, TargetDepth, Frame.YAxis)
           from located in Fault.Unless(camera.SetCameraLocation(Frame.Origin), RhinoReason.Declined, Frame.Origin)
           from framed in Window.Write(camera)
           from ported in Fault.Unless(camera.SetScreenPort(new Rectangle(System.Drawing.Point.Empty, Pixels), 0, 1), RhinoReason.Declined, Pixels)
           select ignore(camera.TargetPoint = Target);

    public Fin<Unit> Write(ViewInfo view) => Write(view.Viewport).Map(_ => Blur.Iter(blur => blur.Write(view)));

    public Fin<Unit> Write(RhinoViewport viewport) {
        using ViewportInfo camera = new(viewport);
        return Write(camera).Bind(_ => Applied(viewport, camera)).Map(_ => Focused(viewport, Blur));
    }

    private static Unit Focused(RhinoViewport viewport, Option<FocalBlur> focus) => focus.Iter(blur => Viewports.WriteInfo(viewport, blur.Write));

    private static Fin<Unit> Applied(RhinoViewport viewport, ViewportInfo camera, bool record = false)
        => from unlocked in Fault.Unless(!viewport.LockedProjection, RhinoReason.Declined, viewport.Name)
           from pushed in record ? Try.lift(viewport.PushViewProjection).Run() : unit
           from applied in Try.lift(() => Fault.Unless(viewport.SetViewProjection(camera, updateTargetLocation: false), RhinoReason.Declined, viewport.Name).Map(_ => {
               viewport.SetCameraTarget(camera.TargetPoint, updateCameraLocation: false);
               return unit;
           })).Run().MapFail(error => !record || viewport.PopViewProjection() ? error : Error.Many(error, Fault.Of(RhinoReason.Declined, viewport.Name)))
           select applied;

    internal static unsafe Fin<Unit> Edited(ViewportRef row, rhino_viewport_edit edit, object held)
        => Native.Value<Unit>(row.Target, _ => Native.Sent<rhino_viewport_edit, rhino_status>(edit,
            stated => DisplayNative.rhino_viewport_edit_apply((CRhinoViewport*)Interop.NativeNonConstPointer(row.Viewport), stated)), row.Viewport, held);

    // --- [VIEWS]

    [Description("Places the camera in each view, at the size of that view")]
    public IO<Seq<Guid>> Write(RhinoDoc doc, ViewportSet viewports, Option<Redraw> redraw = default, bool record = false)
        => Written(doc, viewports, _ => IO.pure(this), redraw, record);

    [Description("Moves the camera of each view from where it stands")]
    public static IO<Seq<Guid>> Edit(RhinoDoc doc, ViewportSet viewports, Func<CameraView, Fin<CameraView>> change, Option<Redraw> redraw = default, bool record = false)
        => Written(doc, viewports, row => Read(doc, row).Bind(shown => IO.lift(change(shown))), redraw, record);

    [Description("Brings something into each view, as one step back for the person")]
    public static IO<Seq<Guid>> Fit(RhinoDoc doc, ViewportSet viewports, CameraFit fit, Redraw redraw)
        => Viewports.Edit(doc, viewports, row => (
            from unlocked in IO.lift(Fault.Unless(!row.ProjectionLocked, RhinoReason.Declined, row.Viewport.Id))
            from fitted in CameraFit.Fitted(fit, row)
            from moved in IO.lift(() => Applied(row.Viewport, fitted, record: true))
            select moved).Bracket(), redraw);

    private static IO<Seq<Guid>> Written(RhinoDoc doc, ViewportSet viewports, Func<ViewportRef, IO<CameraView>> camera, Option<Redraw> redraw, bool record)
        => Viewports.Edit(doc, viewports, row =>
            from view in camera(row)
            from placed in IO.lift(() => view.Fitted(doc, row).Bind(fitted => fitted.Placed(row, record)))
            from drawn in when(redraw.IsNone, IO.lift(row.View.Redraw)).As()
            select placed, redraw.IfNone(static () => new Redraw.Silent()));

    internal Fin<CameraView> Fitted(RhinoDoc doc, ViewportRef row) => In(Viewports.Units(doc, row.Viewport)).Sized(row.Viewport.Size);

    internal unsafe Fin<Unit> Placed(ViewportRef row, bool record)
        => Fault.Unless(!row.ProjectionLocked, RhinoReason.Declined, row.Viewport.Id).Bind(_ => {
            using ViewportInfo projection = new(row.Viewport);
            return Write(projection)
                .Bind(_ => row.View is not RhinoPageView && Native.Available
                    ? Edited(row, new rhino_viewport_edit { projection = (ON_Viewport*)Interop.NativeNonConstPointer(projection), records_projection = record }, projection)
                    : Applied(row.Viewport, projection, record))
                .Map(_ => Focused(row.Viewport, Blur));
        });

    [Description("Shows a view through this camera while something runs, and as before once it has ended")]
    public IO<T> Within<T>(RhinoDoc doc, ViewportTarget target, IO<T> body)
        => IO.env.Bind(scope => Viewports.With(doc, target, row => In(Viewports.Units(doc, Some(row.Viewport))).Within(row, body.Scoped(scope))));

    public IO<T> Within<T>(ViewportRef row, IO<T> body)
        => (from held in use(IO.lift(() => new ViewportInfo(row.Viewport) { TargetPoint = row.Viewport.CameraTarget }).OnMainThread)
            from prior in IO.lift(() => Blur.Map(_ => Viewports.ReadInfo(row.Viewport, FocalBlur.Of))).OnMainThread
            from projection in use(() => new ViewportInfo(held))
            from value in IO.lift(() => Write(projection).Bind(_ => Applied(row.Viewport, projection))).OnMainThread.Using(
                _ => (IO.lift(() => Focused(row.Viewport, Blur)) >> row.Commit).OnMainThread >> body,
                _ => (IO.lift(() => Applied(row.Viewport, held).Map(_ => Focused(row.Viewport, prior))) >> row.Commit).OnMainThread)
            select value).Bracket();
}
