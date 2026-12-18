using System.Numerics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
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

    public Fin<Widget> In(RhinoViewport viewport, SolvedTheme theme) {
        double dpi = viewport.ParentView.DisplayPipeline.DpiScale;
        RhinoDoc document = viewport.ParentView.Document;
        QuantityFormat format = RhinoQuantities.Of(document).Rescaled(LengthUnit.Scale(in LengthUnit.Meters, document.ModelUnits));
        SKSize side = new((float)(2d * Radius), (float)(2d * Radius));
        return from valid in Fault.Unless(Radius is > 0d and < double.PositiveInfinity && !Sites.IsEmpty, RhinoReason.OutOfRange, (Radius, Sites.Count))
               from palette in RhinoTheme.HostPalette.RunSafe()
               let read = (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)))
               from ground in read(RhinoTheme.ViewportBackground)
               let sheet = new Sheet(Radius, theme, binding => RhinoTheme.Resolved(binding, read, ground, 0d), readout => readout.Written(format, ScalarScope.Still))
               from drawn in sheet.Drawn(Paper, Marks.Bind(mark => mark.Drafted(Radius)))
               from pixels in ModelStyles.Picture(theme, theme.Host.Shaping, drawn, side, Some((float)dpi)).RunSafe()
               select Framed(pixels, Sited(viewport, dpi));
    }

    private Widget Framed(Display.Conduits.DisplayImage.Pixels pixels, Vector2d shift) {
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

    private sealed record Sheet(double Radius, SolvedTheme Theme, Func<ColorBinding, Fin<Unicolour>> Color, Func<Readout, string> Written) {
        private static readonly StyleRole s_paper = new();
        private static readonly StyleRole s_traced = new();
        private static readonly StyleRole s_lettered = new();

        public Fin<View> Drawn(ColorBinding paper, Seq<DetailMark> marks)
            => from ground in Color(paper)
               from range in AxisRange.Validated(-(float)Radius, (float)Radius)
               from side in Metric.Points.Validated((float)(2d * Radius))
               from pins in marks.Traverse(mark => Pins(mark, ground)).As()
               select (View)new View.Plotted(new PlotPlane.Cartesian(new Axis.Linear(range), new Axis.Linear(range)), pins.Flatten()) {
                   BoxSizing = new BoxSizing(new Sizing.Fixed(side), new Sizing.Fixed(side)),
                   Style = Styled(s_paper, ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(new ColorValue.Fixed(ground))) }),
               };

        private Fin<Seq<Pinned>> Pins(DetailMark mark, Unicolour paper)
            => mark switch {
                DetailMark.Path path => from stroke in Color(path.Stroke)
                                        from fill in path.Fill.Traverse(Color).As()
                                        from hatch in path.Hatch.Traverse(held => Color(held.Ink).Map(ink => (held.Pitch, held.Width, Ink: ink))).As()
                                        from dash in path.Dash.Filter(_ => path.Width > 0d)
                                            .Traverse(held => PathEffect.Dash.Validated([(float)(held.On / path.Width), (float)(held.Off / path.Width)])).As()
                                        from width in Metric.Points.Validated((float)path.Width)
                                        select Seq(Traced(new Figure.Path(path.Through.Map(At)) { Closed = fill.IsSome || hatch.IsSome }, ViewStyle.Unpainted with {
                                            Strokes = path.Width > 0d
                                                ? Seq(new Stroke(new ColorValue.Fixed(stroke)) {
                                                    Cap = SKStrokeCap.Butt,
                                                    Patterns = dash.Map(static held => Seq<PathEffect>(held)).ToSeq(),
                                                })
                                                : Seq<Stroke>(),
                                            Fills = fill.Map(static color => (Material)new Material.Solid(new ColorValue.Fixed(color))).ToSeq()
                                                + hatch.Filter(static held => held.Pitch > 0d).Map(static held => (Material)new Material.Hatch(
                                                    new ColorValue.Fixed(held.Ink), -45f, (float)(held.Pitch / double.Sqrt(2d)), (float)held.Width)).ToSeq(),
                                            Lengths = [(StyleLength.Stroke, width)],
                                        })),
                DetailMark.Dot dot => from color in Color(dot.Color)
                                      from diameter in Metric.Points.Validated((float)(2d * dot.Radius))
                                      select Seq(Traced(new Figure.Points([At(dot.Center)]), ViewStyle.Unpainted with {
                                          Strokes = Seq(new Stroke(new ColorValue.Fixed(color))),
                                          Lengths = [(StyleLength.Stroke, diameter)],
                                      })),
                DetailMark.Label label => Color(label.Ink).Map(ink => Seq(Lettered(label, ink, paper))),
                DetailMark.Dimension or DetailMark.Grid => Seq<Pinned>(),
            };

        private Pinned Lettered(DetailMark.Label mark, Unicolour ink, Unicolour paper) {
            string text = Written(mark.Text);
            Vector2d along = new(double.Cos(mark.Angle), double.Sin(mark.Angle));
            Vector2d offset = mark.Center - Point2d.Origin;
            double wide = Theme.Host.Shaping.Width(text, AppearanceSettings.DefaultFontFaceName, (float)mark.Size, SKFontStyleWeight.Medium, Theme.Host.Format.Culture);
            float fit = (float)double.Min(1d, Radius / double.Hypot(double.Abs(offset * along) + wide / 2d, double.Abs(offset * new Vector2d(-along.Y,
                along.X)) + 0.63d * mark.Size));
            return new Pinned(At(Point2d.Origin + offset * fit), new View.Text(text) {
                Role = TypeRole.Body,
                MaxLines = 1,
                Style = Styled(s_lettered, ViewStyle.Unpainted with {
                    Text = new ColorValue.Fixed(ink),
                    Face = new TextFace {
                        Family = AppearanceSettings.DefaultFontFaceName,
                        Weight = SKFontStyleWeight.Medium,
                        Size = (float)mark.Size,
                        Halo = new Halo(new ColorValue.Fixed(new Unicolour(paper.Configuration, ColourSpace.Rgb, paper.Rgb.Tuple, 0.75d)), 2f, 0f),
                    },
                }) with { Transform = SKMatrix.CreateRotation((float)(along.X < 0d ? double.Pi - mark.Angle : -mark.Angle)).PostConcat(SKMatrix.CreateScale(fit, fit)) },
            }) { Align = UnitPoint.Center };
        }

        private static Pinned Traced(Figure figure, ViewStyle style) => new(Vector2.Zero, new View.Mark(figure) { Style = Styled(s_traced, style) });

        private static Look Styled(StyleRole role, ViewStyle style) => new(role) { Rules = new StyleSheet(HashMap((role, style))) };

        private static Vector2 At(Point2d point) => new((float)point.X, (float)point.Y);
    }
}
