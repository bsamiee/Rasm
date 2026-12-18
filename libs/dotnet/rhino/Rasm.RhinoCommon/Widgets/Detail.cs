using System.Numerics;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record DetailMark {
    private static readonly TerminatorShape.Path s_tick = new([(0d, -0.5d), (0d, 0.5d)], Filled: false);

    public sealed record Path(Seq<Point2d> Through, ColorBinding Stroke, double Width) : DetailMark {
        public Option<ColorBinding> Fill { get; init; }
        public Option<(double On, double Off)> Dash { get; init; }
        public Option<(double Pitch, double Width, ColorBinding Ink)> Hatch { get; init; }
        public Seq<Seq<Point2d>> Holes { get; init; }
        public bool Closed { get; init; }
        public SKStrokeCap Cap { get; init; } = SKStrokeCap.Butt;
        public SKStrokeJoin Join { get; init; } = SKStrokeJoin.Round;
        public double HatchAngle { get; init; } = -double.Pi / 4d;
    }

    public sealed record Dot(Point2d Center, double Radius, ColorBinding Color) : DetailMark;

    public sealed record Label(Point2d Center, Readout Text, ColorBinding Ink, double Size) : DetailMark {
        public double Angle { get; init; }
        public TextFace Face { get; init; } = TextFace.Empty;
    }

    public sealed record Dimension(Point2d From, Point2d To, double Offset, ColorBinding Ink, ColorBinding Accent) : DetailMark {
        public Option<(Readout Text, double Size)> Caption { get; init; }
        public double Width { get; init; } = 1.3d;
        public Option<(double On, double Off)> Dash { get; init; }
        public (double Gap, double Overrun, double Weight, Option<ColorBinding> Ink) Witness { get; init; } = (0d, 4d, 0.65d, None);
        public (double Length, double Weight, Option<ColorBinding> Ink) Start { get; init; } = (10d, 1d, None);
        public (double Length, double Weight, Option<ColorBinding> Ink) End { get; init; } = (10d, 1.5d, None);
        public Option<Terminator> StartTerminator { get; init; }
        public Option<Terminator> EndTerminator { get; init; }
        public TextFace CaptionFace { get; init; } = TextFace.Empty;
        public Option<double> CaptionGap { get; init; }
        public Option<double> CaptionAngle { get; init; }
        public Option<ColorBinding> CaptionInk { get; init; }

        internal Seq<DetailMark> Lines(Option<DetailDimensionStyle> drafting) {
            Vector2d span = To - From;
            Vector2d tangent = span / span.Length;
            Vector2d normal = Normal(tangent);
            (Point2d start, Point2d end) = (From + normal * Offset, To + normal * Offset);
            double side = double.CopySign(1d, Offset);
            double size = Caption.Map(static label => label.Size).IfNone(0d);
            Option<DetailDimensionStyle> style = drafting.Filter(_ => size is > 0d and < double.PositiveInfinity);
            double gap = style.Map(held => double.Min(double.Abs(Offset), held.ExtensionOffset * size)).IfNone(Witness.Gap);
            double overrun = style.Map(held => held.ExtensionOverrun * size).IfNone(Witness.Overrun);
            double arrowLength = style.Map(held => double.Min(span.Length / 3d, held.ArrowLength * size)).IfNone(0d);
            return Seq<DetailMark>(new Path([start, end], Ink, Width) { Dash = Dash })
                + (Offset is not 0d && Witness.Weight > 0d && double.Abs(Offset) + overrun > gap ? Seq(From, To) : [])
                    .Map(at => (DetailMark)new Path([at + normal * (side * gap), at + normal * (Offset + side * overrun)],
                        Witness.Ink.IfNone(Ink), Witness.Weight * Width))
                + Terminal(start, tangent, Start.Length, Start.Weight, Start.Ink.IfNone(Ink), StartTerminator, style.Bind(static held => held.Start))
                + Terminal(end, -tangent, End.Length, End.Weight, End.Ink.IfNone(Accent), EndTerminator, style.Bind(static held => held.End))
                + Caption.Map(caption => (DetailMark)new Label(start + span / 2d + normal * (side * CaptionGap.IfNone(
                    () => style.Map(held => (0.5d + held.TextGap) * size).IfNone(size))), caption.Text,
                    CaptionInk.IfNone(Ink), caption.Size) {
                    Angle = CaptionAngle.IfNone(() => double.Atan2(span.Y, span.X)),
                    Face = CaptionFace,
                }).ToSeq();

            Seq<DetailMark> Terminal(Point2d tip, Vector2d direction, double length, double weight, ColorBinding color,
                Option<Terminator> form, Option<TerminatorShape> inherited)
                => form.Match(
                    Some: terminal => Terminated(tip, direction, length, weight * Width, color, terminal.Shape),
                    None: () => inherited.Match(
                        Some: terminal => Terminated(tip, direction, arrowLength, weight * Width, color, terminal),
                        None: () => Terminated(tip, direction, length, weight * Width, color, s_tick)));
        }
    }

    public sealed record Angular(Point2d Center, double From, double Sweep, double Radius, ColorBinding Ink) : DetailMark {
        public double Width { get; init; } = 1.3d;
        public Option<(double On, double Off)> Dash { get; init; }
        public Option<Interval> Witness { get; init; }
        public Option<(Terminator Form, double Length)> Start { get; init; }
        public Option<(Terminator Form, double Length)> End { get; init; }
        public Option<(Readout Text, double Size)> Caption { get; init; }
        public TextFace CaptionFace { get; init; } = TextFace.Empty;
        public Option<double> CaptionGap { get; init; }

        internal Seq<DetailMark> Lines(double resolution) {
            double angle = double.Abs(Sweep);
            return Center.IsValid && double.IsFinite(From) && Radius is > 0d and < double.PositiveInfinity && angle is > 0d and <= double.Tau
                ? Drawn()
                : [];

            Seq<DetailMark> Drawn() {
                double first = double.Ieee754Remainder(From, double.Tau);
                double last = first + Sweep;
                double middle = first + Sweep / 2d;
                double sign = double.Sign(Sweep);
                double step = 4d * double.Asin(double.Sqrt(double.Min(0.5d, resolution / (2d * Radius))));
                int segments = (int)double.Clamp(double.Ceiling(angle / step), 1d, 4096d);
                Point2d At(double radians, double distance) => Center + Direction(radians) * distance;
                return Seq<DetailMark>(new Path(toSeq(Range(0, segments + 1)).Map(index => At(double.Lerp(first, last, (double)index / segments), Radius)), Ink, Width) { Dash = Dash })
                    + Witness.Filter(static reach => reach.IsIncreasing && reach.T0 >= 0d && double.IsFinite(reach.T1)).Map(reach =>
                        Seq(first, last).Map<DetailMark>(radians => new Path([At(radians, reach.T0), At(radians, reach.T1)], Ink, Width))).IfNone([])
                    + Start.Map(terminal => Terminated(At(first, Radius), Normal(Direction(first)) * sign, terminal.Length, Width, Ink, terminal.Form.Shape)).IfNone([])
                    + End.Map(terminal => Terminated(At(last, Radius), Normal(Direction(last)) * -sign, terminal.Length, Width, Ink, terminal.Form.Shape)).IfNone([])
                    + Caption.Map(caption => (DetailMark)new Label(At(middle, Radius + CaptionGap.IfNone(caption.Size)), caption.Text, Ink, caption.Size) { Face = CaptionFace }).ToSeq();
            }
        }

        private static Vector2d Direction(double angle) {
            (double sine, double cosine) = double.SinCos(angle);
            return new(cosine, sine);
        }
    }

    public sealed record Graduated(Point2d From, Point2d To, Graduation Division, double Span, Func<int, (double Length, double Width, ColorBinding Ink)> Appearance) : DetailMark {
        public double MinimumSpacing { get; init; } = 1d;

        internal Seq<DetailMark> Ticks(double radius) {
            Vector2d along = To - From;
            double length = along.Length;
            double divisions = Span / Division.Step;
            return (length, divisions) switch {
                ( > 0d and < double.PositiveInfinity, > 1d and < int.MaxValue) when Division.Step > 0d && MinimumSpacing is > 0d and < double.PositiveInfinity
                    => Spaced(),
                _ => [],
            };

            Seq<DetailMark> Spaced() {
                double stride = double.Clamp(double.Ceiling(divisions * MinimumSpacing / double.Min(length, 2d * radius)), 1d, divisions);
                Vector2d normal = new Vector2d(-along.Y, along.X) / length;
                return toSeq(Range(1, (int)double.Ceiling(divisions / stride) - 1))
                    .Map(index => (At: From + along * (index * stride / divisions), Mark: Appearance((int)(index * stride))))
                    .Filter(static tick => double.IsFinite(tick.Mark.Length) && tick.Mark.Length is not 0d && tick.Mark.Width is > 0d and < double.PositiveInfinity)
                    .Map(tick => (DetailMark)new Path([tick.At, tick.At + normal * tick.Mark.Length], tick.Mark.Ink, tick.Mark.Width));
            }
        }
    }

    public sealed record Grid(double Step, ColorBinding Ink, double Width) : DetailMark {
        public double MinimumSpacing { get; init; } = 1d;
        public Point2d Origin { get; init; } = Point2d.Origin;

        internal Seq<DetailMark> Ruled(double radius) {
            double step = Step * double.Max(1d, double.Ceiling(MinimumSpacing / Step));
            return (Step, MinimumSpacing, step, 2d * radius / step) switch {
                ( > 0d, > 0d, < double.PositiveInfinity, >= 0d and < int.MaxValue - 1) when Origin.IsValid =>
                    Lines(Origin.X).Map<DetailMark>(at => new Path([new(at, -radius), new(at, radius)], Ink, Width))
                    + Lines(Origin.Y).Map<DetailMark>(at => new Path([new(-radius, at), new(radius, at)], Ink, Width)),
                _ => [],
            };

            Seq<double> Lines(double origin) {
                double phase = double.Ieee754Remainder(origin, step);
                int first = (int)double.Ceiling((-radius - phase) / step);
                int last = (int)double.Floor((radius - phase) / step);
                return toSeq(Range(first, last - first + 1)).Map(index => double.FusedMultiplyAdd(index, step, phase));
            }
        }
    }

    private static Vector2d Normal(Vector2d direction) => new(-direction.Y, direction.X);

    private static Seq<DetailMark> Terminated(Point2d tip, Vector2d tangent, double length, double width, ColorBinding ink, TerminatorShape form) {
        Vector2d normal = Normal(tangent);
        return length is > 0d and < double.PositiveInfinity && width is > 0d and < double.PositiveInfinity
            ? form switch {
                TerminatorShape.Blank => [],
                TerminatorShape.Circle circle => [new Dot(tip, length * circle.Radius, ink)],
                TerminatorShape.Path path => [new Path(path.Vertices.Map(at => tip + (tangent * at.Along + normal * at.Across) * length), ink, width) {
                    Fill = path.Filled ? Some(ink) : None,
                }],
            }
            : [];
    }

    internal Seq<DetailMark> Drafted(double radius, double dpi, Option<DetailDimensionStyle> drafting)
        => this switch {
            Dimension { From: var from, To: var to, Offset: var offset }
                when !from.IsValid || !to.IsValid || (to - from).Length is not (> 0d and < double.PositiveInfinity) || !double.IsFinite(offset) => [],
            Dimension dimension => dimension.Lines(drafting),
            Angular angular => angular.Lines(0.25d / dpi),
            Graduated scale => scale.Ticks(radius),
            Grid grid => grid.Ruled(radius),
            Path or Dot or Label => [this],
        };
}

public sealed record DetailDimensionStyle(
    double ArrowLength, double TextGap, double ExtensionOffset, double ExtensionOverrun, Option<TerminatorShape> Start, Option<TerminatorShape> End) {
    private static readonly TerminatorShape.Blank s_blank = new();

    public static Option<DetailDimensionStyle> From(DimensionStyle style) {
        double height = style.TextHeight;
        double arrow = style.ArrowLength / height;
        double textGap = style.TextGap / height;
        double offset = style.ExtensionLineOffset / height;
        double overrun = style.ExtensionLineExtension / height;
        return height is > 0d and < double.PositiveInfinity
            && arrow is >= 0d and < double.PositiveInfinity && textGap is >= 0d and < double.PositiveInfinity
            && offset is >= 0d and < double.PositiveInfinity && overrun is >= 0d and < double.PositiveInfinity
            ? new DetailDimensionStyle(arrow, textGap, offset, overrun, Shape(style.ArrowType1), Shape(style.ArrowType2))
            : None;
    }

    private static Option<TerminatorShape> Shape(DimensionStyle.ArrowType type)
        => type switch {
            DimensionStyle.ArrowType.None => s_blank,
            DimensionStyle.ArrowType.SolidTriangle => Terminator.ClosedArrow.Shape,
            DimensionStyle.ArrowType.OpenArrow => Terminator.OpenArrow.Shape,
            DimensionStyle.ArrowType.Tick => Terminator.Oblique.Shape,
            DimensionStyle.ArrowType.Dot => Terminator.Dot.Shape,
            _ => None,
        };
}

public sealed class DetailProjection {
    private readonly Point3d _center;
    private readonly Func<Point3d, Point2d> _project;
    private readonly Option<Plane> _plane;

    private DetailProjection(Point3d center, Func<Point3d, Point2d> project, double zoom, double pointsPerUnit, Option<Plane> plane = default)
        => (_center, _project, Zoom, PointsPerUnit, _plane) = (center, project, zoom, pointsPerUnit, plane);

    public double Zoom { get; }
    public double PointsPerUnit { get; }

    public Primitive.Inset.Model Model(double radius) => new(_center, _plane.IsSome ? PointsPerUnit : Zoom, radius) { CameraPlane = _plane };

    public Point2d Project(Point3d point) => _project(point);

    public static Option<DetailProjection> At(Plane plane, Point3d focus, double pointsPerUnit)
        => plane.IsValid && focus.IsValid && pointsPerUnit is > 0d and < double.PositiveInfinity
            ? Planar(plane, focus, pointsPerUnit)
            : None;

    public static Option<DetailProjection> Fit(Plane plane, Point3d focus, Seq<Point3d> subject, double radius, Option<Curve> clip = default)
        => plane.IsValid && focus.IsValid
            ? Fitted(subject.Map(point => InPlane(plane, point - focus)), radius, clip).Filter(double.IsFinite)
                .Map(scale => Planar(plane, focus, scale))
            : None;

    private static Vector2d InPlane(Plane plane, Vector3d offset) => new(offset * plane.XAxis, offset * plane.YAxis);

    private static DetailProjection Planar(Plane plane, Point3d focus, double scale)
        => new(focus, point => new Point2d(InPlane(plane, point - focus) * scale), 1d, scale, Some(plane));

    private static DetailProjection Magnified((Transform Matrix, Point2d Center, double Dpi, double Pixels) screen, Point3d focus, double zoom) {
        double scale = zoom / screen.Dpi;
        return new(focus, point => new Point2d(ScreenOffset(screen.Matrix, screen.Center, point) * scale), zoom, screen.Pixels * scale);
    }

    private static Vector2d ScreenOffset(Transform matrix, Point2d focus, Point3d point) {
        Vector2d offset = new Point2d(matrix * point) - focus;
        return new(offset.X, -offset.Y);
    }

    public static Option<DetailProjection> At(RhinoViewport viewport, Point3d focus, double zoom, Option<Point3d> calibration = default)
        => zoom is > 0d and < double.PositiveInfinity
            ? Screen(viewport, focus, calibration).Map(held => Magnified(held, focus, zoom))
            : None;

    public static Option<DetailProjection> Fit(RhinoViewport viewport, Point3d focus, Seq<Point3d> subject, double radius, Interval zoom,
        Option<Point3d> calibration = default, Option<Curve> clip = default)
        => zoom is { T0: > 0d, T1: < double.PositiveInfinity } && zoom.T0 <= zoom.T1
            ? Screen(viewport, focus, calibration).Bind(held => Fitted(subject.Map(point =>
                    InFront(viewport, point) ? ScreenOffset(held.Matrix, held.Center, point) : Vector2d.Unset), radius * held.Dpi, clip)
                .Map(scale => Magnified(held, focus, double.Clamp(scale, zoom.T0, zoom.T1))))
            : None;

    public static Option<(Func<Point2d, Point2d> Project, double Scale)> Fit(Seq<Point2d> subject, double radius, Option<Point2d> focus = default, Option<Curve> clip = default) {
        Seq<Point2d> points = subject.Strict();
        return !points.IsEmpty && points.ForAll(static point => point.IsValid) && focus.ForAll(static point => point.IsValid) ? Placed() : None;

        Option<(Func<Point2d, Point2d> Project, double Scale)> Placed() {
            Point2d center = focus.IfNone(() => new(
                double.Lerp(points.Min(static point => point.X), points.Max(static point => point.X), 0.5d),
                double.Lerp(points.Min(static point => point.Y), points.Max(static point => point.Y), 0.5d)));
            return Fitted(points.Map(point => point - center), radius, clip).Filter(double.IsFinite)
                .Map<(Func<Point2d, Point2d> Project, double Scale)>(scale => (point => new((point - center) * scale), scale));
        }
    }

    private static Option<(Transform Matrix, Point2d Center, double Dpi, double Pixels)> Screen(RhinoViewport viewport, Point3d focus, Option<Point3d> calibration) {
        double dpi = viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d;
        Transform matrix = viewport.GetTransform(Rhino.DocObjects.CoordinateSystem.World, Rhino.DocObjects.CoordinateSystem.Screen);
        Point2d center = new(matrix * focus);
        return viewport is { IsValidCamera: true, IsValidFrustum: true } && matrix is { IsIdentity: false, IsValid: true } && center.IsValid
            && dpi is > 0d and < double.PositiveInfinity && InFront(viewport, focus)
            ? (calibration.Bind(point => Scale(viewport, point)) || Scale(viewport, focus)).Map(pixels => (matrix, center, dpi, pixels))
            : None;
    }

    private static Option<double> Scale(RhinoViewport viewport, Point3d point)
        => InFront(viewport, point) && viewport.GetWorldToScreenScale(point, out double pixels) && pixels is > 0d and < double.PositiveInfinity
            ? Some(pixels)
            : None;

    internal static bool InFront(RhinoViewport viewport, Point3d point)
        => point.IsValid && (!viewport.IsPerspectiveProjection || (point - viewport.CameraLocation) * viewport.CameraDirection > 0d);

    internal static bool ValidClip(Curve clip)
        => clip is { IsValid: true, IsClosed: true } && clip.IsInPlane(Rhino.Geometry.Plane.WorldXY)
            && clip.GetBoundingBox(accurate: true) is { Min: { X: >= 0d, Y: >= 0d }, Max: { X: <= 1d, Y: <= 1d } };

    private static Option<double> Fitted(Seq<Vector2d> subject, double radius, Option<Curve> clip) {
        Seq<Vector2d> points = subject.Strict();
        Point3d center = new(UnitPoint.Center.Vector.X, UnitPoint.Center.Vector.Y, 0d);
        return !points.IsEmpty && points.ForAll(static point => point.IsValid) && radius is > 0d and < double.PositiveInfinity
            && clip.ForAll(curve => ValidClip(curve) && curve.Contains(center, Rhino.Geometry.Plane.WorldXY, Rhino.RhinoMath.ZeroTolerance) is PointContainment.Inside)
            ? Some(points.Filter(static point => point.Length > 0d)
                .Map(point => clip.Map(curve => 2d * radius * BoundaryDistance(curve, center, point)).IfNone(radius) / point.Length)
                .Min(double.PositiveInfinity)).Filter(static scale => scale > 0d)
            : None;
    }

    internal static double BoundaryDistance(Curve curve, Point3d center, Vector2d point) {
        Vector3d ray = new Vector3d(point.X, -point.Y, 0d) / point.Length;
        using CurveIntersections? crossings = Intersection.CurveLine(curve, new Line(center, ray), Rhino.RhinoMath.ZeroTolerance, Rhino.RhinoMath.ZeroTolerance);
        return crossings is null ? 0d : crossings.SelectMany(static crossing => crossing.IsOverlap ? Seq(crossing.PointA, crossing.PointA2) : [crossing.PointA])
            .Select(at => (at - center) * ray).Where(static distance => distance > 0d).DefaultIfEmpty(0d).Min();
    }
}

public sealed record DetailScale(double PointsPerUnit) {
    public Option<Graduation> Division { get; init; }
    public Option<Metric> MinimumSpacing { get; init; }

    internal Fin<(Graduation Division, double Length)> Graduated(IO<DocumentUnits> units, double radius, SolvedTheme theme)
        => Division.Match(Some: Fin.Succ, None: () => units.RunSafe().Map(held => Graduation.Linear(held,
            MinimumSpacing.Map(spacing => (double)theme.Points(spacing)).IfNone(() => double.Min(theme.Points(Gap.Group), radius / 4d)) / PointsPerUnit)))
            .Map(division => (division, division.Step * PointsPerUnit));
}

public sealed record Detail(Point3d Source, double Radius, Readout Title, params Seq<DetailMark> Marks) {
    public Option<DetailScale> Scale { get; init; }
    public Option<DetailDimensionStyle> Dimensions { get; init; }
    public Seq<Point3d> Avoid { get; init; }
    public Seq<Seq<Point3d>> AvoidOutlines { get; init; }
    public Seq<Vector2d> Sites { get; init; } = [Vector2d.Zero];
    public Option<Vector2d> PreferredDirection { get; init; }
    public ColorBinding Paper { get; init; } = WidgetStyleSheet.Ground;
    public TextFace Face { get; init; } = TextFace.Empty;
    public double CaptionGap { get; init; } = 16d;
    public Gap Clearance { get; init; } = Gap.Row;
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;

    public Seq<Point2d> KeepClear { get; init; }

    public Option<Curve> Clip { get; init; }
    public Option<Primitive.Inset.Model> Model { get; init; }

    private Option<Curve> Mask => Clip || Model.Bind(static model => model.Clip);

    // --- [DRAWING]

    public Fin<Widget> In(RhinoViewport viewport, SolvedTheme theme)
        => from view in Optional(viewport.ParentView).ToFin(Fault.Of(RhinoReason.Missing, viewport.Id))
           let dpi = view.DisplayPipeline.DpiScale
           from valid in Fault.Unless(dpi is > 0d and < double.PositiveInfinity && Radius is > 0d and < double.PositiveInfinity && CaptionGap is >= 0d and < double.PositiveInfinity
               && Mask.ForAll(DetailProjection.ValidClip)
               && (!Sites.IsEmpty || PreferredDirection.Exists(static direction => direction.IsValid && direction.Length > 0d)),
               RhinoReason.OutOfRange, (Radius, CaptionGap, Sites.Count))
           let space = Viewports.SpaceIn(viewport)
           let format = RhinoQuantities.Of(view.Document, space, coordinates: true)
           let written = new Func<Readout, string>(readout => readout.Written(format, ScalarScope.Still))
           from division in Scale.Filter(static scale => scale.PointsPerUnit is > 0d and < double.PositiveInfinity)
               .Traverse(scale => scale.Graduated(DocumentUnits.Read(view.Document, space), Radius, theme)).As()
           let caption = Captioned(theme, written, division)
           from widget in Sited(viewport, dpi, caption, theme.Points(Clearance))
               .Traverse(site => Drawn(viewport, theme, dpi, site, caption, written)).As()
           select widget.IfNone(Widget.Empty);

    private Fin<Widget> Drawn(RhinoViewport viewport, SolvedTheme theme, double dpi, Vector2d site, Caption caption, Func<Readout, string> written)
        => from palette in RhinoTheme.HostPalette.RunSafe()
           let read = (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)))
           from ground in read(RhinoTheme.ViewportBackground)
           let sheet = new Sheet(Radius, Mask, theme, Face, binding => RhinoTheme.Resolved(binding, read, ground, 0d), written)
           from drawn in sheet.Drawn(Paper, Marks.Bind(mark => mark.Drafted(Radius, dpi, Dimensions)), Model.IsNone)
           from pixels in ModelStyles.Picture(theme, theme.Host.Shaping, drawn, new SKSize((float)(2d * Radius), (float)(2d * Radius)), Some((float)dpi)).RunSafe()
           select (new Widget(Framed(pixels, site, viewport, dpi)) + caption.At(site)).In(viewport);

    private WidgetPart Framed(Display.Conduits.DisplayImage.Pixels pixels, Vector2d shift, RhinoViewport viewport, double dpi) {
        WidgetStyle defaults = new() { Reveal = WidgetReveal.Always, HaloWidth = 1d, OccludedOpacity = 1d };
        WidgetStyle presentation = defaults.Combine(Style);
        return Model.Match(
            Some: model => {
                Vector2d delta = viewport.WorldToClient(Source) - viewport.WorldToClient(model.Center.Value(ScalarScope.Still));
                Vector2d offset = shift + new Vector2d(delta.X / dpi, -delta.Y / dpi);
                return new WidgetPart(model with { Radius = Radius, Places = [new LabelPlace(offset)], Annotations = Some(pixels), Clip = Mask }) { Style = presentation };
            },
            None: () => new WidgetPart(new Primitive.Inset.Pixels(Source, 1d, Radius, pixels, UnitPoint.Center) {
                Places = [new LabelPlace(shift)], Clip = Clip,
            }) { Style = presentation });
    }

    private sealed record Caption(double HalfWidth, double High, double Low, Func<Vector2d, Widget> At);

    private Caption Captioned(SolvedTheme theme, Func<Readout, string> written, Option<(Graduation Division, double Length)> division) {
        SolvedType type = theme.Typed(TypeRole.Note);
        TextFace face = type.Face.Combine(Face);
        float size = face.Size.IfNone(type.Size);
        float gap = theme.Points(Gap.Row);
        double Width(Readout readout) => theme.Host.Shaping.Width(written(readout), face, size, theme.Host.Format.Culture);
        double title = Width(Title);
        Option<(Readout Text, double Width, double Length)> ruler = division
            .Filter(scale => scale.Length > 0d && scale.Length < 2d * Radius)
            .Map(scale => {
                Readout text = Readout.Of(scale.Division.Step, scale.Division.Format);
                return (Text: text, Width: Width(text), scale.Length);
            }).Filter(scale => scale.Width + scale.Length + 2d * gap <= 2d * Radius);
        double width = title + ruler.Map(scale => 2d * gap + scale.Width + scale.Length).IfNone(0d);
        double half = width / 2d;
        double high = -Radius - CaptionGap;
        double low = high - size - gap;
        PartFrame facing = new PartFrame.Facing(Source);
        WidgetStyle letters = new() {
            Reveal = WidgetReveal.Always, Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d),
            Face = face.Family, FontSize = Some<Scalar>(size), Gap = 0d, Inset = Vector2d.Zero,
        };
        return new Caption(half, high, low, shift => {
            double y = shift.Y + high - size / 2d;
            WidgetPart Label(Readout text, double x)
                => new(new Primitive.Label(text, new Point3d(shift.X + x, y, 0d))) { Role = WidgetRole.Measure, Style = letters, Frame = facing };
            return new Widget(Label(Title, title / 2d - half)) + ruler.Map(scale => {
                double end = shift.X + half - scale.Width - gap;
                double start = end - scale.Length;
                double tick = double.Min(gap, size / 2d);
                return new Widget(Label(scale.Text, half - scale.Width / 2d),
                    new WidgetPart(new Primitive.Path(new Point3d(start, y + tick / 2d, 0d), new Point3d(start, y - tick / 2d, 0d),
                        new Point3d(end, y - tick / 2d, 0d), new Point3d(end, y + tick / 2d, 0d))) {
                        Role = WidgetRole.Trace, Style = letters, Frame = facing,
                    });
            }).IfNone(Widget.Empty);
        });
    }

    private Option<Vector2d> Sited(RhinoViewport viewport, double dpi, Caption caption, double gap) {
        Point2d origin = viewport.WorldToClient(Source);
        Vector2d Offset(Point2d at) => new((at.X - origin.X) / dpi, (origin.Y - at.Y) / dpi);
        double half = double.Max(Radius, caption.HalfWidth) + gap;
        (double left, double right) = (half - origin.X / dpi, (viewport.Size.Width - origin.X) / dpi - half);
        (double bottom, double top) = ((origin.Y - viewport.Size.Height) / dpi - caption.Low + gap, origin.Y / dpi - Radius - gap);
        return dpi is > 0d and < double.PositiveInfinity && origin.IsValid && left <= right && bottom <= top
            ? Clearest()
            : None;

        Option<Vector2d> Clearest() {
            Seq<Vector2d> Project(Seq<Point3d> points) => points.Map(viewport.WorldToClient).Filter(static point => point.IsValid).Map(Offset).Strict();
            Seq<Seq<Vector2d>> outlines = AvoidOutlines.Map(Project).Strict();
            Seq<Vector2d> avoided = Project(Avoid) + outlines.Flatten();
            Seq<(Vector2d From, Vector2d To)> segments = outlines.Bind(static outline => outline.IsEmpty ? [] : outline.Zip(outline.Tail)).Strict();
            Option<Vector2d> preferred = PreferredDirection.Filter(static direction => direction.IsValid && direction.Length > 0d)
                .Map(static direction => direction / direction.Length);
            Seq<Vector2d> clear = KeepClear.Filter(static point => point.IsValid).Map(Offset).Strict() + preferred.Map(static _ => Vector2d.Zero).ToSeq();
            bool masked = Mask.IsSome;
            double Reach(Vector2d axis)
                => double.Max(masked ? Radius * (double.Abs(axis.X) + double.Abs(axis.Y)) : Radius,
                    double.Abs(axis.X) * caption.HalfWidth + double.Max(axis.Y * caption.High, axis.Y * caption.Low));
            Seq<Vector2d> Along(Vector2d axis) {
                Vector2d side = new(-axis.Y, axis.X);
                double Far(Seq<Vector2d> points, double across)
                    => points.Filter(point => point * side - across >= -Reach(-side) - gap && point * side - across <= Reach(side) + gap)
                        .Map(point => double.Max(0d, point * axis)).Max(0d);
                return Seq(0d, Reach(-side) + gap, -Reach(side) - gap).Bind(across => {
                    double near = Reach(-axis) + gap + Far(clear, across);
                    return Seq(axis * near + side * across, axis * double.Max(near, Reach(-axis) + gap + Far(avoided, across)) + side * across);
                });
            }

            double Overlap(Vector2d point)
                => double.Max(masked ? Radius - double.Max(double.Abs(point.X), double.Abs(point.Y)) : Radius - point.Length,
                    double.Min(caption.HalfWidth - double.Abs(point.X), double.Min(point.Y - caption.Low, caption.High - point.Y)));

            double Obstruction(Vector2d shift) {
                double Penetration(Vector2d from, Vector2d to) {
                    Vector2d along = to - from;
                    double length = along.SquareLength;
                    Vector2d Closest(Vector2d point) => length > 0d ? from + along * double.Clamp(((point - from) * along) / length, 0d, 1d) : from;
                    return double.Max(Overlap(Closest(shift) - shift), Overlap(Closest(shift + new Vector2d(0d, (caption.High + caption.Low) / 2d)) - shift));
                }
                return double.Max(avoided.Map(point => Overlap(point - shift)).Max(0d), segments.Map(row => Penetration(row.From, row.To)).Max(0d));
            }

            Seq<Vector2d> targets = Sites.Filter(static site => site.IsValid) + preferred.Map(axis => {
                Vector2d side = new(-axis.Y, axis.X);
                return Seq(axis, side, -side, -axis).Bind(Along);
            }).IfNone([]);
            return targets.IsEmpty ? None
                : Some(targets.Map(site => new Vector2d(double.Clamp(site.X, left, right), double.Clamp(site.Y, bottom, top)))
                .Distinct().Map(shift => (Shift: shift, Crossing: Obstruction(shift)))
                .MinBy(candidate => (clear.Map(point => double.Max(0d, gap + Overlap(point - candidate.Shift))).Max(0d),
                    candidate.Crossing > 0d,
                    preferred.Exists(axis => axis * candidate.Shift < Reach(-axis)), candidate.Crossing,
                    preferred.Map(axis => candidate.Shift.Length > 0d ? 1d - axis * candidate.Shift / candidate.Shift.Length : 1d).IfNone(0d),
                    candidate.Shift.Length)).Shift);
        }
    }

    // --- [SHEET]

    private sealed record Sheet(double Radius, Option<Curve> Mask, SolvedTheme Theme, TextFace Face, Func<ColorBinding, Fin<Unicolour>> Color, Func<Readout, string> Written) {
        private static readonly StyleRole s_paper = new();
        private static readonly StyleRole s_traced = new();
        private static readonly StyleRole s_lettered = new();

        public Fin<View> Drawn(ColorBinding paper, Seq<DetailMark> marks, bool groundShown)
            => from ground in Color(paper)
               from range in AxisRange.Validated(-(float)Radius, (float)Radius)
               from side in Metric.Points.Validated((float)(2d * Radius))
               from pins in marks.Traverse(mark => Pins(mark, ground)).As()
               select (View)new View.Plotted(new PlotPlane.Cartesian(new Axis.Linear(range), new Axis.Linear(range)), pins.Flatten()) {
                   BoxSizing = new BoxSizing(new Sizing.Fixed(side), new Sizing.Fixed(side)),
                   Style = Styled(s_paper, groundShown ? ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(new ColorValue.Fixed(ground))) } : ViewStyle.Unpainted),
               };

        private Fin<Seq<Pinned>> Pins(DetailMark mark, Unicolour paper)
            => mark switch {
                DetailMark.Path path => from stroke in Color(path.Stroke)
                                        from fill in path.Fill.Traverse(Color).As()
                                        from hatch in path.Hatch.Traverse(held => Color(held.Ink).Map(ink => (held.Pitch, held.Width, Ink: ink))).As()
                                        from dash in path.Dash.Filter(_ => path.Width > 0d)
                                            .Traverse(held => PathEffect.Dash.Validated([(float)(held.On / path.Width), (float)(held.Off / path.Width)])).As()
                                        from width in Metric.Points.Validated((float)path.Width)
                                        select Seq(Traced(new Figure.Path(path.Through.Map(At)) {
                                            Closed = path.Closed || fill.IsSome || hatch.IsSome || !path.Holes.IsEmpty,
                                            Holes = path.Holes.Map(static hole => hole.Map(At)),
                                        }, ViewStyle.Unpainted with {
                                            Strokes = path.Width > 0d
                                                ? Seq(new Stroke(new ColorValue.Fixed(stroke)) {
                                                    Cap = path.Cap,
                                                    Join = path.Join,
                                                    Patterns = dash.Map(static held => Seq<PathEffect>(held)).ToSeq(),
                                                })
                                                : Seq<Stroke>(),
                                            Fills = fill.Map(static color => (Material)new Material.Solid(new ColorValue.Fixed(color))).ToSeq()
                                                + hatch.Filter(static held => held.Pitch > 0d).Map(static held => (Material)new Material.Hatch(
                                                    new ColorValue.Fixed(held.Ink), (float)double.RadiansToDegrees(path.HatchAngle), (float)(held.Pitch / double.Sqrt(2d)), (float)held.Width)).ToSeq(),
                                            Lengths = [(StyleLength.Stroke, width)],
                                        })),
                DetailMark.Dot dot => from color in Color(dot.Color)
                                      from diameter in Metric.Points.Validated((float)(2d * dot.Radius))
                                      select Seq(Traced(new Figure.Points([At(dot.Center)]), ViewStyle.Unpainted with {
                                          Strokes = Seq(new Stroke(new ColorValue.Fixed(color))),
                                          Lengths = [(StyleLength.Stroke, diameter)],
                                      })),
                DetailMark.Label label => Color(label.Ink).Map(ink => Seq(Lettered(label, ink, paper))),
                DetailMark.Dimension or DetailMark.Angular or DetailMark.Graduated or DetailMark.Grid => Seq<Pinned>(),
            };

        private Pinned Lettered(DetailMark.Label mark, Unicolour ink, Unicolour paper) {
            string text = Written(mark.Text);
            SolvedType type = Theme.Typed(TypeRole.Note);
            TextFace face = TextFace.Tabular.Combine(type.Face).Combine(Face).Combine(mark.Face);
            float size = face.Size.IfNone((float)mark.Size);
            float stem = Theme.Stem;
            double width = Theme.Host.Shaping.Width(text, face with { Size = size, LetterSpacing = face.LetterSpacing.IfNone(0f) + type.Tracking * size },
                size, Theme.Host.Format.Culture) / 2d + stem;
            double height = 0.63d * size + stem;
            double corner = double.Hypot(width, height);
            (Point2d origin, double available) = Mask.Map(curve => {
                double local = ClearanceAt(curve, mark.Center);
                double center = ClearanceAt(curve, Point2d.Origin);
                return local >= double.Min(corner + stem, center) ? (mark.Center, local) : (Point2d.Origin, center);
            }).IfNone((Point2d.Origin, Radius));
            double room = double.Max(0d, available - stem);
            float scale = (float)double.Min(1d, room / corner);
            Vector2d along = new(double.Cos(mark.Angle), double.Sin(mark.Angle));
            Vector2d offset = mark.Center - origin;
            double bias = scale * (width * double.Abs(offset * along) + height * double.Abs(offset * new Vector2d(-along.Y, along.X)));
            double free = double.Max(0d, double.Pow(room, 2d) - double.Pow(scale * width, 2d) - double.Pow(scale * height, 2d));
            double edge = bias + double.Sqrt(bias * bias + offset.SquareLength * free);
            double fit = offset.IsTiny() ? 1d : edge > 0d ? double.Min(1d, free / edge) : 0d;
            return new Pinned(At(origin + offset * fit), new View.Text(text) {
                Role = TypeRole.Note,
                MaxLines = 1,
                Style = Styled(s_lettered, ViewStyle.Unpainted with {
                    Text = new ColorValue.Fixed(ink),
                    Face = Face.Combine(mark.Face) with {
                        Size = size,
                        Halo = face.Halo | Some(new Halo(new ColorValue.Fixed(new Unicolour(paper.Configuration, ColourSpace.Rgb, paper.Rgb.Tuple, 0.75d)), stem, 0f)),
                    },
                }) with { Transform = SKMatrix.CreateRotation((float)(along.X < 0d ? double.Pi - mark.Angle : -mark.Angle)).PostConcat(SKMatrix.CreateScale(scale, scale)) },
            }) { Align = UnitPoint.Center };
        }

        private double ClearanceAt(Curve curve, Point2d at) {
            Point3d normalized = new(0.5d + at.X / (2d * Radius), 0.5d - at.Y / (2d * Radius), 0d);
            return curve.Contains(normalized, Rhino.Geometry.Plane.WorldXY, Rhino.RhinoMath.ZeroTolerance) is PointContainment.Inside
                && curve.ClosestPoint(normalized, out double parameter) && curve.PointAt(parameter) is { IsValid: true } boundary
                ? 2d * Radius * normalized.DistanceTo(boundary)
                : 0d;
        }

        private static Pinned Traced(Figure figure, ViewStyle style) => new(Vector2.Zero, new View.Mark(figure) { Style = Styled(s_traced, style) });

        private static Look Styled(StyleRole role, ViewStyle style) => new(role) { Rules = new StyleSheet(HashMap((role, style))) };

        private static Vector2 At(Point2d point) => new((float)point.X, (float)point.Y);
    }
}
