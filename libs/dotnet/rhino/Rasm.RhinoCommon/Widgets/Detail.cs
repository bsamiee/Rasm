using System.Drawing;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.UI.Editing.Values;
using Rhino.ApplicationSettings;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets;

// --- [DRAWING] -------------------------------------------------------------------------

public sealed class Detail {
    private readonly SKCanvas _canvas;
    private readonly SKTypeface _face;
    private readonly Color _paper;

    private Detail(SKCanvas canvas, SKTypeface face, double radius, Color paper) => (_canvas, _face, Radius, _paper) = (canvas, face, radius, paper);

    public double Radius { get; }

    public static Fin<Widget> Draw(RhinoViewport viewport, Point3d source, double radius, Color paper, Readout title,
        (double Length, Readout Caption) scale, Seq<Point3d> avoid, Seq<Vector2d> sites, Action<Detail> draw) {
        double dpi = viewport.ParentView.DisplayPipeline.DpiScale;
        double diameter = double.Ceiling(2d * radius * dpi);
        if (diameter is not (> 0d and <= int.MaxValue) || scale.Length is not (> 0d and < double.PositiveInfinity))
            return Fault.Of(RhinoReason.OutOfRange, (radius, scale.Length));
        if (sites.IsEmpty)
            return Fault.Of(RhinoReason.Missing, nameof(sites));

        int side = (int)diameter;
        using SKSurface surface = SKSurface.Create(new SKImageInfo(side, side));
        using SKTypeface face = SKTypeface.FromFamilyName(AppearanceSettings.DefaultFontFaceName, SKFontStyleWeight.Medium, SKFontStyleWidth.Normal, SKFontStyleSlant.Upright);
        SKCanvas canvas = surface.Canvas;
        canvas.Clear(Paint(paper));
        canvas.Translate(side / 2f, side / 2f);
        canvas.Scale((float)dpi);
        draw(new Detail(canvas, face, radius, paper));
        using SKImage image = surface.Snapshot();
        Vector2d shift = Site(viewport, source, dpi, radius, avoid, sites);
        PartFrame facing = new PartFrame.Facing(source);
        double y = shift.Y + double.CopySign(radius + 16d, shift.Y);
        double x = shift.X + radius - 2d * radius / 5d;
        WidgetStyle letters = new() { Reveal = WidgetReveal.Always, Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d) };
        return DisplayImage.Pixels.Of(image).Map(pixels => new Widget(
            new WidgetPart(new Primitive.Inset.Pixels(source, 1d, radius, pixels, UnitPoint.Center) { Places = [new LabelPlace(shift)] }) {
                Role = WidgetRole.Trace, Style = letters with { HaloWidth = 1d, OccludedOpacity = 1d },
            },
            new WidgetPart(new Primitive.Label(title, new Point3d(shift.X - radius * 0.7d, y, 0d)),
                new Primitive.Label(scale.Caption, new Point3d(shift.X + radius * 0.8d, y, 0d))) {
                Role = WidgetRole.Measure, Style = letters, Frame = facing,
            },
            new WidgetPart(new Primitive.Path(new Point3d(x - scale.Length, y + 4d, 0d), new Point3d(x - scale.Length, y, 0d),
                new Point3d(x, y, 0d), new Point3d(x, y + 4d, 0d))) { Role = WidgetRole.Line, Style = letters, Frame = facing }));
    }

    private static Vector2d Site(RhinoViewport viewport, Point3d source, double dpi, double radius, Seq<Point3d> avoid, Seq<Vector2d> sites) {
        Point2d origin = viewport.WorldToClient(source);
        Point2d Relative(Point3d point) {
            Vector2d delta = viewport.WorldToClient(point) - origin;
            return new Point2d(delta.X / dpi, -delta.Y / dpi);
        }

        Seq<Point2d> points = avoid.Map(Relative).Strict();
        double left = radius - origin.X / dpi;
        double right = (viewport.Size.Width - origin.X) / dpi - radius;
        double top = origin.Y / dpi - radius - 24d;
        double bottom = (origin.Y - viewport.Size.Height) / dpi + radius + 24d;
        double Cost(Vector2d shift) {
            Point2d at = Point2d.Origin + shift;
            return shift.Length + points.Sum(point => double.Max(0d, radius - point.DistanceTo(at)));
        }

        return sites.Map(site => new Vector2d(double.Clamp(site.X, left, double.Max(left, right)),
            double.Clamp(site.Y, bottom, double.Max(bottom, top)))).MinBy(Cost);
    }

    private static SKColor Paint(Color color) => new(color.R, color.G, color.B, color.A);

    private static SKPoint Pixel(Point2d point) => new((float)point.X, (float)-point.Y);

    public void Path(Seq<Point2d> points, Color stroke, float width, Color fill = default, Option<(float On, float Off)> dash = default) {
        using SKPathBuilder builder = new();
        builder.AddPoly([.. points.Map(Pixel)], !fill.IsEmpty);
        using SKPath path = builder.Detach();
        using SKPathEffect? effect = dash.ToNullable() is { } pair ? SKPathEffect.CreateDash([pair.On, pair.Off], 0f) : null;
        using SKPaint ink = new() { Color = Paint(fill), IsAntialias = true, StrokeJoin = SKStrokeJoin.Round };
        if (!fill.IsEmpty)
            _canvas.DrawPath(path, ink);
        if (width > 0f) {
            ink.Style = SKPaintStyle.Stroke;
            ink.StrokeWidth = width;
            ink.PathEffect = effect;
            ink.Color = Paint(stroke);
            _canvas.DrawPath(path, ink);
        }
    }

    public void Dot(Point2d center, double radius, Color color) {
        using SKPaint ink = new() { Color = Paint(color), IsAntialias = true };
        _canvas.DrawCircle(Pixel(center), (float)radius, ink);
    }

    public void Label(Point2d center, string text, Color color, float size, double radians = 0d) {
        using SKFont font = new(_face, size);
        using SKPaint ink = new() { IsAntialias = true, Style = SKPaintStyle.Stroke, StrokeWidth = 2f, Color = Paint(Color.FromArgb(192, _paper)) };
        double half = font.MeasureText(text) / 2d;
        Vector2d along = new(double.Cos(radians), double.Sin(radians));
        Vector2d normal = new(-along.Y, along.X);
        Vector2d offset = center - Point2d.Origin;
        double width = double.Abs(offset * along) + half;
        double height = double.Abs(offset * normal) + size * 0.63d;
        double factor = double.Min(1d, Radius / double.Hypot(width, height));
        using SKAutoCanvasRestore saved = new(_canvas);
        _canvas.Translate(Pixel(Point2d.Origin + offset * factor));
        _canvas.RotateRadians((float)(along.X < 0d ? double.Pi - radians : -radians));
        _canvas.Scale((float)factor);
        float baseline = -(font.Metrics.Ascent + font.Metrics.Descent) / 2f;
        _canvas.DrawText(text, 0f, baseline, SKTextAlign.Center, font, ink);
        ink.Style = SKPaintStyle.Fill;
        ink.Color = Paint(color);
        _canvas.DrawText(text, 0f, baseline, SKTextAlign.Center, font, ink);
    }

    public void Dimension(Point2d from, Point2d to, double offset, string label, Color ink, Color accent, float size) {
        Vector2d span = to - from;
        if (span.IsTiny())
            return;

        Vector2d normal = new Vector2d(-span.Y, span.X) / span.Length;
        Point2d start = from + normal * offset;
        Point2d end = to + normal * offset;
        Seq<Point2d> witnesses = offset is 0d ? [] : [from, to];
        witnesses.Iter(at => Path([at, at + normal * (offset + double.CopySign(4d, offset))], ink, 0.85f));
        Path([start, end], ink, 1.3f);
        Path([start - normal * 5d, start + normal * 5d], ink, 1.35f);
        Path([end - normal * 5d, end + normal * 5d], accent, 2f);
        if (label.Length > 0)
            Label(start + span / 2d + normal * double.CopySign(size, offset), label, ink, size, double.Atan2(span.Y, span.X));
    }
}
