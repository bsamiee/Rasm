using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record DetailMark {
    public sealed record Path(Seq<Point2d> Through, ColorBinding Stroke, double Width) : DetailMark {
        public Option<ColorBinding> Fill { get; init; }
        public Option<(double On, double Off)> Dash { get; init; }
        public Option<(double Pitch, double Width, ColorBinding Ink)> Hatch { get; init; }
    }

    public sealed record Dot(Point2d Center, double Radius, ColorBinding Color) : DetailMark;

    public sealed record Label(Point2d Center, Readout Text, ColorBinding Ink, double Size) : DetailMark {
        public double Angle { get; init; }
    }

    public sealed record Dimension(Point2d From, Point2d To, double Offset, ColorBinding Ink, ColorBinding Accent) : DetailMark {
        public Option<(Readout Text, double Size)> Caption { get; init; }
        public double Width { get; init; } = 1.3d;

        internal Seq<DetailMark> Lines {
            get {
                Vector2d span = To - From;
                Vector2d normal = new Vector2d(-span.Y, span.X) / span.Length;
                (Point2d start, Point2d end) = (From + normal * Offset, To + normal * Offset);
                return (Offset is 0d ? Seq<Point2d>() : [From, To]).Map(at => (DetailMark)new Path([at, at + normal * (Offset + double.CopySign(4d, Offset))], Ink, 0.65d * Width))
                    + Seq<DetailMark>(new Path([start, end], Ink, Width), new Path([start - normal * 5d, start + normal * 5d], Ink, Width),
                        new Path([end - normal * 5d, end + normal * 5d], Accent, 1.5d * Width))
                    + Caption.Map(caption => (DetailMark)new Label(start + span / 2d + normal * double.CopySign(caption.Size, Offset), caption.Text, Ink, caption.Size) {
                        Angle = double.Atan2(span.Y, span.X),
                    }).ToSeq();
            }
        }
    }

    public sealed record Grid(double Step, ColorBinding Ink, double Width) : DetailMark {
        internal Seq<DetailMark> Ruled(double radius)
            => toSeq(Range(-(int)double.Floor(radius / Step), 2 * (int)double.Floor(radius / Step) + 1)).Map(index => index * Step)
                .Bind(at => Seq<DetailMark>(new Path([new(at, -radius), new(at, radius)], Ink, Width), new Path([new(-radius, at), new(radius, at)], Ink, Width)));
    }

    internal Seq<DetailMark> Drafted(double radius)
        => this switch {
            Dimension { From: var from, To: var to } when (to - from).IsTiny() => [],
            Dimension dimension => dimension.Lines,
            Grid { Step: > 0d and < double.PositiveInfinity } grid => grid.Ruled(radius),
            Grid => [],
            Path or Dot or Label => [this],
        };
}

public sealed record Detail(Point3d Source, double Radius, Readout Title, params Seq<DetailMark> Marks) {
    public Option<(double Length, Readout Caption)> Bar { get; init; }
    public Seq<Point3d> Avoid { get; init; }
    public Seq<Vector2d> Sites { get; init; } = [Vector2d.Zero];
    public ColorBinding Paper { get; init; } = WidgetStyleSheet.Ground;

    // --- [DRAWING]

    public Fin<Widget> In(RhinoViewport viewport) {
        double dpi = viewport.ParentView.DisplayPipeline.DpiScale;
        RhinoDoc document = viewport.ParentView.Document;
        QuantityFormat format = RhinoQuantities.Of(document).Rescaled(LengthUnit.Scale(in LengthUnit.Meters, document.ModelUnits));
        return from valid in Fault.Unless(Radius is > 0d and < double.PositiveInfinity && !Sites.IsEmpty, RhinoReason.OutOfRange, (Radius, Sites.Count))
               from palette in RhinoTheme.HostPalette.RunSafe()
               let read = (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)))
               from ground in read(RhinoTheme.ViewportBackground)
               let sheet = new Sheet(Radius, binding => RhinoTheme.Resolved(binding, read, ground, 0d).Map(static color => new SKColorF(
                   (float)color.Rgb.R, (float)color.Rgb.G, (float)color.Rgb.B, (float)color.Alpha.A)), readout => readout.Written(format, ScalarScope.Still))
               from pixels in sheet.Painted(Paper, Marks.Bind(mark => mark.Drafted(Radius)), (int)double.Ceiling(2d * Radius * dpi), (float)dpi)
               select Framed(pixels, Sited(viewport, dpi));
    }

    private Widget Framed(DisplayImage.Pixels pixels, Vector2d shift) {
        PartFrame facing = new PartFrame.Facing(Source);
        double below = shift.Y + double.CopySign(Radius + 16d, shift.Y);
        double end = shift.X + 0.6d * Radius;
        WidgetStyle letters = new() { Reveal = WidgetReveal.Always, Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d) };
        return new Widget(new WidgetPart(new Primitive.Inset.Pixels(Source, 1d, Radius, pixels, UnitPoint.Center) { Places = [new LabelPlace(shift)] }) {
            Role = WidgetRole.Trace, Style = letters with { HaloWidth = 1d, OccludedOpacity = 1d },
        }, new WidgetPart(new Primitive.Label(Title, new Point3d(shift.X - 0.7d * Radius, below, 0d))) { Role = WidgetRole.Measure, Style = letters, Frame = facing })
            + Bar.Map(bar => new Widget(
                new WidgetPart(new Primitive.Label(bar.Caption, new Point3d(shift.X + 0.8d * Radius, below, 0d))) { Role = WidgetRole.Measure, Style = letters, Frame = facing },
                new WidgetPart(new Primitive.Path(new Point3d(end - bar.Length, below + 4d, 0d), new Point3d(end - bar.Length, below, 0d),
                    new Point3d(end, below, 0d), new Point3d(end, below + 4d, 0d))) { Role = WidgetRole.Line, Style = letters, Frame = facing })).IfNone(Widget.Empty);
    }

    private Vector2d Sited(RhinoViewport viewport, double dpi) {
        Point2d origin = viewport.WorldToClient(Source);
        Seq<Point2d> avoided = Avoid.Map(point => (viewport.WorldToClient(point) - origin) / dpi).Map(static delta => new Point2d(delta.X, -delta.Y)).Strict();
        (double left, double right) = (Radius - origin.X / dpi, (viewport.Size.Width - origin.X) / dpi - Radius);
        (double bottom, double top) = ((origin.Y - viewport.Size.Height) / dpi + Radius + 24d, origin.Y / dpi - Radius - 24d);
        return Sites.Map(site => new Vector2d(double.Clamp(site.X, left, double.Max(left, right)), double.Clamp(site.Y, bottom, double.Max(bottom, top))))
            .MinBy(shift => shift.Length + avoided.Sum(point => double.Max(0d, Radius - point.DistanceTo(Point2d.Origin + shift))));
    }

    // --- [SHEET]

    private sealed class Sheet(double radius, Func<ColorBinding, Fin<SKColorF>> color, Func<Readout, string> written) {
        public Fin<DisplayImage.Pixels> Painted(ColorBinding paper, Seq<DetailMark> marks, int side, float scale) {
            using SKSurface surface = SKSurface.Create(new SKImageInfo(side, side));
            using SKTypeface face = SKTypeface.FromFamilyName(AppearanceSettings.DefaultFontFaceName, SKFontStyleWeight.Medium, SKFontStyleWidth.Normal, SKFontStyleSlant.Upright);
            SKCanvas canvas = surface.Canvas;
            canvas.Translate(side / 2f, side / 2f);
            canvas.Scale(scale);
            return from ground in color(paper).Map(held => fun(() => canvas.Clear(held))().Return(held))
                   from drawn in marks.Traverse(mark => Drawn(canvas, face, ground, mark)).As()
                   from pixels in Snapshot(surface)
                   select pixels;
        }

        private Fin<Unit> Drawn(SKCanvas canvas, SKTypeface face, SKColorF ground, DetailMark mark)
            => mark switch {
                DetailMark.Path path => from stroke in color(path.Stroke)
                                        from fill in path.Fill.Traverse(color).As()
                                        from hatch in path.Hatch.Traverse(held => color(held.Ink).Map(ink => (held.Pitch, held.Width, Ink: ink))).As()
                                        select fun(() => Traced(canvas, path, stroke, fill, hatch))(),
                DetailMark.Dot dot => color(dot.Color).Map(ink => fun(() => Dotted(canvas, dot, ink))()),
                DetailMark.Label label => color(label.Ink).Map(ink => fun(() => Lettered(canvas, face, label, ink, ground))()),
                DetailMark.Dimension or DetailMark.Grid => unit,
            };

        private static Fin<DisplayImage.Pixels> Snapshot(SKSurface surface) {
            using SKImage image = surface.Snapshot();
            return DisplayImage.Pixels.Of(image);
        }

        private static SKPaint Paint(SKColorF color, double width)
            => new() {
                ColorF = color, IsAntialias = true, StrokeJoin = SKStrokeJoin.Round, Style = width > 0d ? SKPaintStyle.Stroke : SKPaintStyle.Fill, StrokeWidth = (float)width,
            };

        private static void Traced(SKCanvas canvas, DetailMark.Path mark, SKColorF stroke, Option<SKColorF> fill, Option<(double Pitch, double Width, SKColorF Ink)> hatch) {
            using SKPathBuilder builder = new();
            builder.AddPoly([.. mark.Through.Map(Pixel)], fill.IsSome);
            using SKPath path = builder.Detach();
            using SKPathEffect? dash = mark.Dash.Map(static pair => SKPathEffect.CreateDash([(float)pair.On, (float)pair.Off], 0f)).ValueUnsafe();
            using SKPaint filled = Paint(fill.IfNone(SKColorF.Empty), 0d);
            using SKPaint stroked = Paint(mark.Width > 0d ? stroke : SKColorF.Empty, mark.Width);
            stroked.PathEffect = dash;
            canvas.DrawPath(path, filled);
            hatch.Filter(static held => held.Pitch > 0d).Iter(held => Hatched(canvas, path, held.Pitch, held.Width, held.Ink));
            canvas.DrawPath(path, stroked);
        }

        private static void Hatched(SKCanvas canvas, SKPath path, double pitch, double width, SKColorF color) {
            using SKPaint ink = Paint(color, width);
            using SKAutoCanvasRestore saved = new(canvas);
            SKRect bounds = path.Bounds;
            canvas.ClipPath(path, antialias: true);
            toSeq(Range(0, (int)double.Ceiling((bounds.Width + bounds.Height) / pitch) + 1)).Map(step => bounds.Left + (float)(step * pitch))
                .Iter(at => canvas.DrawLine(at - bounds.Height, bounds.Bottom, at, bounds.Top, ink));
        }

        private static void Dotted(SKCanvas canvas, DetailMark.Dot mark, SKColorF ink) {
            using SKPaint paint = Paint(ink, 0d);
            canvas.DrawCircle(Pixel(mark.Center), (float)mark.Radius, paint);
        }

        private void Lettered(SKCanvas canvas, SKTypeface face, DetailMark.Label mark, SKColorF ink, SKColorF ground) {
            string text = written(mark.Text);
            using SKFont font = new(face, (float)mark.Size);
            using SKPaint halo = Paint(ground.WithAlpha(0.75f), 2d);
            using SKPaint lettered = Paint(ink, 0d);
            Vector2d along = new(double.Cos(mark.Angle), double.Sin(mark.Angle));
            Vector2d offset = mark.Center - Point2d.Origin;
            double fit = double.Min(1d, radius / double.Hypot(double.Abs(offset * along) + font.MeasureText(text) / 2d,
                double.Abs(offset * new Vector2d(-along.Y, along.X)) + 0.63d * mark.Size));
            float baseline = -(font.Metrics.Ascent + font.Metrics.Descent) / 2f;
            using SKAutoCanvasRestore saved = new(canvas);
            canvas.Translate(Pixel(Point2d.Origin + offset * fit));
            canvas.RotateRadians((float)(along.X < 0d ? double.Pi - mark.Angle : -mark.Angle));
            canvas.Scale((float)fit);
            canvas.DrawText(text, 0f, baseline, SKTextAlign.Center, font, halo);
            canvas.DrawText(text, 0f, baseline, SKTextAlign.Center, font, lettered);
        }

        private static SKPoint Pixel(Point2d point) => new((float)point.X, (float)-point.Y);
    }
}
