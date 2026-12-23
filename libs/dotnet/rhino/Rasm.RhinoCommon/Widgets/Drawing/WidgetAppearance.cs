using System.Drawing;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class WidgetAppearance {
    private static readonly Func<DimensionStyle.ArrowType, Option<double>> s_arrowBases = memoUnsafe<DimensionStyle.ArrowType, Option<double>>(type => {
        Seq<Point2d> outline = toSeq(Arrowhead.GetPoints(type));
        Plane section = new(Point3d.Origin, Vector3d.YAxis);
        return outline.Zip(outline.Tail + outline.Take(1)).Choose(edge => {
            Line side = new(new Point3d(edge.First.X, edge.First.Y, 0d), new Point3d(edge.Second.X, edge.Second.Y, 0d));
            return Intersection.LinePlane(side, section, out double at) && at is >= 0d and <= 1d ? Some(side.PointAt(at).X)
                : edge.First.Y is 0d && edge.Second.Y is 0d ? Some(double.Min(edge.First.X, edge.Second.X)) : None;
        }).Fold(Option<double>.None, static (least, at) => Some(double.Min(at, least.IfNone(0d))));
    });

    private readonly Func<ColorBinding, Fin<Unicolour>> _resolve;
    private readonly double _scale;

    internal WidgetAppearance(WidgetStyle style, ScalarScope scope, Func<ColorBinding, Fin<Unicolour>> resolve, double scale, Option<WidgetStyle> idle, double presence) {
        (Style, Scope, _resolve, _scale) = (style, scope, resolve, scale);
        Opacity = double.Min(1d, double.MaxNumber(0d, style.Opacity.Map(value => value.Value(scope)).IfNone(1d) * presence));
        Stroke = InkOf(style.Stroke, idle.Bind(static held => held.Stroke));
        Fill = InkOf(style.Fill, idle.Bind(static held => held.Fill));
        Ink = InkOf(style.Ink, idle.Bind(static held => held.Ink));
        Halo = InkOf(style.Halo, idle.Bind(static held => held.Halo));
        Width = Pixels(style.Width.Map(value => value.Value(scope)).IfNone(0d) * style.WidthFactor.IfNone(1d));
        Pen = Stroked(Stroke, style.Dash, Halo, Pixels(style.HaloWidth.IfNone(0d)));
        double hidden = style.OccludedOpacity.IfNone(style.Depth == Some(WidgetDepth.XRay) ? 0.30d : 0d);
        Underlay = style.Depth == Some(WidgetDepth.Overlay) ? None
            : Stroked(Stroke.Map(color => Faded(color, hidden)), style.OccludedDash | style.Dash, None, 0f);
    }

    internal WidgetStyle Style { get; }
    internal ScalarScope Scope { get; }
    internal double Opacity { get; }
    internal Option<Color> Stroke { get; }
    internal Option<Color> Fill { get; }
    internal Option<Color> Ink { get; }
    internal Option<Color> Halo { get; }
    internal float Width { get; }
    internal Option<DisplayPen> Pen { get; }
    internal Option<DisplayPen> Underlay { get; }

    internal float Pixels(double points) => float.CreateSaturating(double.MaxNumber(0d, points * _scale));

    internal SKColor LetterColor(bool accented)
        => PlacedReadout.Pigment((accented ? Stroke | Ink : Ink | Stroke).IfNone(Color.Transparent));

    internal SKColor ShadowColor(WidgetShadow shadow)
        => PlacedReadout.Pigment(Faded(shadow.Color.Bind(color => _resolve(color).ToOption()).Map(RhinoTheme.ToColor).IfNone(Color.Black), shadow.Alpha * Opacity));

    private Option<Color> InkOf(Option<WidgetPaint> paint, Option<WidgetPaint> idle)
        => paint.Bind(held => held.Sampled(Scope, _resolve, idle)).Map(color => Faded(RhinoTheme.ToColor(color), Opacity));

    internal static Color Faded(Color color, double opacity)
        => Color.FromArgb(byte.CreateSaturating(double.Round(color.A * double.Clamp(opacity, 0d, 1d), MidpointRounding.ToEven)), color);

    private Option<DisplayPen> Stroked(Option<Color> stroke, Option<DashPattern> dash, Option<Color> halo, float casing)
        => stroke.Filter(color => color.A > 0 && Width > 0f).Map(color => {
            Seq<double> cycle = dash.Map(static pattern => pattern.Cycle).IfNone([]);
            DisplayPen pen = new() {
                Color = color,
                ThicknessSpace = CoordinateSystem.Screen,
                Thickness = Width,
                HaloColor = halo.IfNone(Color.Empty),
                HaloThickness = halo.Exists(static tint => tint.A > 0) ? casing : 0f,
                CapStyle = cycle.IsEmpty || cycle.AsEnumerable().Index().Any(static row => int.IsEvenInteger(row.Index) && row.Item is 0d)
                    ? LineCapStyle.Round : LineCapStyle.Flat,
                JoinStyle = LineJoinStyle.Round,
                PatternLengthInWorldUnits = false,
                PatternBySegment = false,
                PatternOffset = 0f,
                PatternScale = 1f,
            };
            pen.SetPattern(cycle.Map(Pixels));
            Style.Taper.Iter(taper => pen.SetTaper(Width, Pixels(taper.End), new Point2f(taper.Position, Pixels(taper.Thickness))));
            return pen;
        });

    internal DisplayPointAttributes Marker(Option<Primitive.Grip> grip = default) => new() {
        PointStyle = (grip.Bind(static mark => mark.Point) | Style.Point).IfNone(PointStyle.Simple),
        StrokeColor = Stroke.IfNone(Color.Transparent),
        FillColor = Fill.IfNone(Color.Transparent),
        Diameter = Pixels((grip.Bind(static mark => mark.Radius).Map(static radius => 2d * radius)
            | Style.Extent.Map(value => value.Value(Scope))).IfNone(2d * Scope.PointSize)),
        StrokeWidth = grip.Bind(static mark => mark.Stroke).Map(radius => Pixels(radius)).IfNone(Width),
        SecondarySize = Pixels(Style.Inner.Map(value => value.Value(Scope)).IfNone(0d)),
        RotationRadians = (grip.Filter(static mark => mark.Rotation is not 0d).Map(static mark => (float)mark.Rotation) | Style.PointRotation).IfNone(0f),
    };

    internal Fin<Unit> DrawMarker(DisplayPipeline pipeline, Point3d point, Option<Primitive.Grip> grip = default)
        => Marker(grip) switch {
            { Diameter: > 0f } mark when mark.StrokeColor is { A: > 0 } || mark.FillColor is { A: > 0 }
                => Draw(pipeline, active => active.DrawPoint(point, mark.PointStyle.GetValueOrDefault(), mark.StrokeColor.GetValueOrDefault(),
                    mark.FillColor.GetValueOrDefault(), mark.Diameter.GetValueOrDefault() / 2f, mark.StrokeWidth.GetValueOrDefault(),
                    mark.SecondarySize.GetValueOrDefault() / 2f, mark.RotationRadians.GetValueOrDefault(), diameterIsInPixels: true, autoScaleForDpi: false)),
            _ => unit,
        };

    internal Fin<Unit> StrokeCurve(DisplayPipeline pipeline, Curve curve)
        => WithPens(pipeline, (active, pen) => active.DrawCurve(curve, pen));

    private Fin<Unit> WithPens(DisplayPipeline pipeline, Action<DisplayPipeline, DisplayPen> draw)
        => from under in Underlay.Traverse(pen => Draw(pipeline, active => draw(active, pen), through: true)).As()
           from over in Pen.Traverse(pen => Draw(pipeline, active => draw(active, pen))).As()
           select unit;

    internal Fin<Unit> StrokeEdges(DisplayPipeline pipeline, Primitive.Geometry geometry, Tolerances tolerances) {
        return Pen.IsNone && Underlay.IsNone ? unit : DrawState.Within([new DrawState.Bias(ZBiasMode.TowardsCamera)], active => geometry switch {
            { Display: not rhino_geometry_display.silhouette, Value: Mesh mesh } => Lines(active, [.. WireframePreview.MeshEdges(mesh, geometry)]),
            { Display: not rhino_geometry_display.silhouette, Value: Curve curve } => StrokeCurve(active, curve),
            _ => Curves(active),
        })(pipeline);

        Fin<Unit> Lines(DisplayPipeline display, Line[] lines)
            => lines.Length is 0 ? unit : WithPens(display, (active, pen) => active.DrawLines(lines, pen));

        Fin<Unit> Curves(DisplayPipeline display) {
            Seq<Curve> edges = WireframePreview.EdgesAt(geometry, display.Viewport, display.ModelTransform, tolerances);
            try {
                return Strokes(display, edges);
            } finally {
                edges.Iter(static edge => edge.Dispose());
            }
        }
    }

    internal Fin<Unit> DrawOutline(DisplayPipeline pipeline, Seq<Curve> loops, double tolerance, Option<Gradient> fill = default,
        Option<(double Pitch, double Angle)> hatch = default, (DimensionStyle.ArrowType Start, DimensionStyle.ArrowType End) arrows = default)
        => from region in Filled(pipeline, loops, tolerance, fill.Bind(Graded), hatch)
           from edges in loops is [var line] && arrows != default ? Headed(pipeline, line, arrows) : Strokes(pipeline, loops)
           select unit;

    private Fin<Unit> Headed(DisplayPipeline pipeline, Curve line, (DimensionStyle.ArrowType Start, DimensionStyle.ArrowType End) arrows) {
        float extent = Pixels(Style.Extent.Map(value => value.Value(Scope)).IfNone(static () => GumballSettings.TipLength));
        return (from color in Stroke.Filter(static tint => tint.A > 0)
                from inverse in pipeline.ModelTransform.TryGetInverse(out Transform mapping) && extent > 0f ? Some(mapping) : None
                select DrawHeads(color, inverse)).IfNone(() => StrokeCurve(pipeline, line));

        Fin<Unit> DrawHeads(Color color, Transform inverse) {
            Transform model = pipeline.ModelTransform;
            RhinoViewport viewport = pipeline.Viewport;
            Option<(Arrowhead Arrow, Transform Place, double Trim)> first = At(arrows.Start, line.PointAtStart, -line.TangentAtStart);
            Option<(Arrowhead Arrow, Transform Place, double Trim)> last = At(arrows.End, line.PointAtEnd, line.TangentAtEnd);
            double length = line.GetLength();
            double low = first.Map(static arrow => arrow.Trim).IfNone(0d);
            double high = last.Map(static arrow => arrow.Trim).IfNone(0d);
            using Curve? shaft = low + high > 0d && low + high < length
                && line.NormalizedLengthParameter(low / length, out double start) && line.NormalizedLengthParameter(1d - high / length, out double end) ? line.Trim(start, end) : null;
            return from body in low is 0d && high is 0d ? StrokeCurve(pipeline, line) : shaft is null ? unit : StrokeCurve(pipeline, shaft)
                   from tips in Draw(pipeline, active => (first.ToSeq() + last.ToSeq()).Iter(arrow => active.DrawAnnotationArrowhead(arrow.Arrow, arrow.Place, color)))
                   select unit;

            Option<(Arrowhead Arrow, Transform Place, double Trim)> At(DimensionStyle.ArrowType type, Point3d local, Vector3d tangent) {
                Point3d point = model * local;
                Vector3d along = model * tangent;
                Vector3d facing = viewport.IsPerspectiveProjection ? viewport.CameraLocation - point : viewport.CameraZ;
                Vector3d across = Vector3d.CrossProduct(facing, along);
                _ = across.IsTiny() && across.PerpendicularTo(along);
                return from basis in s_arrowBases(type)
                       where along.Unitize() && across.Unitize() && point.IsValid
                       from pixels in viewport.GetWorldToScreenScale(point, out double density) && density > 0d ? Some(density) : None
                       let place = inverse * Transform.PlaneToPlane(Plane.WorldXY, new Plane(point, along, across)) * Transform.Scale(Point3d.Origin, extent / pixels)
                       select (new Arrowhead(type, Guid.Empty), place, (place * new Vector3d(basis, 0d, 0d)).Length);
            }
        }
    }

    private Fin<Unit> Strokes(DisplayPipeline pipeline, Seq<Curve> loops)
        => loops.IsEmpty ? unit : WithPens(pipeline, (display, pen) => loops.Iter(curve => display.DrawCurve(curve, pen)));

    private Fin<Unit> Filled(DisplayPipeline pipeline, Seq<Curve> loops, double tolerance, Option<ColorGradient> ramp, Option<(double Pitch, double Angle)> hatch)
        => !loops.IsEmpty && loops.ForAll(static loop => loop.IsClosed)
            && (ramp.IsSome || Fill.Exists(static color => color.A > 0) || (hatch.IsSome && Pen.IsSome))
            ? Regions(pipeline, loops, tolerance, ramp, hatch) : unit;

    private Fin<Unit> Regions(DisplayPipeline pipeline, Seq<Curve> loops, double tolerance, Option<ColorGradient> ramp, Option<(double Pitch, double Angle)> hatch) {
        using HatchPattern pattern = HatchPattern.Defaults.Solid;
        Seq<Hatch> areas = toSeq(Hatch.Create(loops, pattern.Index, 0d, 1d, tolerance));
        try {
            return areas.Traverse(Region).As().Map(static _ => unit);
        } finally {
            areas.Iter(static area => area.Dispose());
        }

        Fin<Unit> Region(Hatch area) => hatch.Match(
            Some: stripes => Hatched(pipeline, area, stripes, ramp),
            None: () => ramp.Match(
                Some: gradient => Draw(pipeline, active => active.DrawGradientHatch(area, gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint,
                    gradient.GradientType is GradientType.Linear, (float)gradient.Repeat, 0f, Color.Empty)),
                None: () => Fill.Filter(static color => color.A > 0).Map(color => Draw(pipeline, active => active.DrawHatch(area, color, Color.Empty))).IfNone(unit)));
    }

    private Fin<Unit> Hatched(DisplayPipeline pipeline, Hatch area, (double Pitch, double Angle) hatch, Option<ColorGradient> ramp) {
        double spacing = hatch.Pitch * _scale;
        Transform model = pipeline.ModelTransform;
        Plane plane = area.Plane;
        Vector3d across = double.Cos(hatch.Angle) * plane.YAxis - double.Sin(hatch.Angle) * plane.XAxis;
        double factor = (model * across).Length;
        return Width > 0f && spacing is > 0d and < double.PositiveInfinity && factor > 0d
            && pipeline.Viewport.GetWorldToScreenScale(model * plane.Origin, out double pixels) && pixels > 0d
            ? Stripes(pipeline, area, ramp, hatch.Angle, spacing / (pixels * factor)) : unit;
    }

    private Fin<Unit> Stripes(DisplayPipeline pipeline, Hatch area, Option<ColorGradient> ramp, double angle, double spacing) {
        using HatchLine line = new() { Angle = angle, Offset = new Vector2d(0d, 1d) };
        using HatchPattern pattern = new() { FillType = HatchPatternFillType.Lines };
        _ = pattern.SetHatchLines([line]);
        area.CreateDisplayGeometry(pattern, spacing, out Curve[] bounds, out Line[] stripes, out Brep solid);
        using Brep? interior = solid;
        try {
            return Draw(pipeline, active => _ = ramp.Match(
                Some: gradient => fun(() => active.DrawGradientLines(stripes, Width, gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint,
                    gradient.GradientType is GradientType.Linear, (float)gradient.Repeat))(),
                None: () => (Fill.Filter(static color => color.A > 0) | Stroke).Filter(static color => color.A > 0)
                    .Iter(color => active.DrawLines(stripes, new DisplayPen { Color = color, Thickness = Width }))));
        } finally {
            toSeq(bounds).Iter(static curve => curve.Dispose());
        }
    }

    private Option<ColorGradient> Graded(Gradient ramp) {
        (Point3d start, Point3d end) = (ramp.From.Value(Scope), ramp.To.Value(Scope));
        return from bounds in Conversions.Present(ramp.Type is GradientType.Linear or GradientType.Radial && start.IsValid && end.IsValid && start != end, (start, end))
               let colors = GradientStop.Arranged(ramp.Stops, Scope).Choose(row => row.Stop.ColorAt(Scope, _resolve)
                   .Map(color => new ColorStop(Faded(RhinoTheme.ToColor(color), Opacity), row.At))).Strict()
               where colors.Exists(static stop => stop.Color.A > 0)
               select Gradient(bounds, colors);

        ColorGradient Gradient((Point3d From, Point3d To) bounds, Seq<ColorStop> colors) {
            ColorGradient gradient = new() { StartPoint = bounds.From, EndPoint = bounds.To, GradientType = ramp.Type, Repeat = ramp.Repeat.Value(Scope) };
            gradient.SetColorStops(colors);
            return gradient;
        }
    }

    private Fin<Unit> Draw(DisplayPipeline pipeline, Action<DisplayPipeline> paint, bool through = false)
        => DrawState.Within(through || Style.Depth == Some(WidgetDepth.Overlay) ? [new DrawState.Testing(Enabled: false), new DrawState.Writing(Enabled: false)]
            : [new DrawState.Writing(Enabled: false)], active => Try.lift(() => paint(active)).Run())(pipeline);
}
