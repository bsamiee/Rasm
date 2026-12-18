using System.Numerics;
using Rasm.RhinoCommon.Documents;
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
        public TextFace Face { get; init; } = TextFace.Empty;
    }

    public sealed record Dimension(Point2d From, Point2d To, double Offset, ColorBinding Ink, ColorBinding Accent) : DetailMark {
        public Option<(Readout Text, double Size)> Caption { get; init; }
        public double Width { get; init; } = 1.3d;
        public Option<(double On, double Off)> Dash { get; init; }
        public (double Gap, double Overrun, double Weight, Option<ColorBinding> Ink) Witness { get; init; } = (0d, 4d, 0.65d, None);
        public (double Length, double Weight, Option<ColorBinding> Ink) Start { get; init; } = (10d, 1d, None);
        public (double Length, double Weight, Option<ColorBinding> Ink) End { get; init; } = (10d, 1.5d, None);
        public TextFace CaptionFace { get; init; } = TextFace.Empty;
        public Option<double> CaptionGap { get; init; }
        public Option<double> CaptionAngle { get; init; }
        public Option<ColorBinding> CaptionInk { get; init; }

        internal Seq<DetailMark> Lines {
            get {
                Vector2d span = To - From;
                Vector2d normal = new Vector2d(-span.Y, span.X) / span.Length;
                (Point2d start, Point2d end) = (From + normal * Offset, To + normal * Offset);
                double side = double.CopySign(1d, Offset);
                return Seq<DetailMark>(new Path([start, end], Ink, Width) { Dash = Dash })
                    + (Offset is not 0d && Witness.Weight > 0d && double.Abs(Offset) + Witness.Overrun > Witness.Gap ? Seq(From, To) : [])
                        .Map(at => (DetailMark)new Path([at + normal * (side * Witness.Gap), at + normal * (Offset + side * Witness.Overrun)],
                            Witness.Ink.IfNone(Ink), Witness.Weight * Width))
                    + Seq((At: start, Mark: Start, Color: Ink), (At: end, Mark: End, Color: Accent))
                        .Filter(static terminal => terminal.Mark.Length > 0d && terminal.Mark.Weight > 0d)
                        .Map(terminal => (DetailMark)new Path([terminal.At - normal * (terminal.Mark.Length / 2d), terminal.At + normal * (terminal.Mark.Length / 2d)],
                            terminal.Mark.Ink.IfNone(terminal.Color), terminal.Mark.Weight * Width))
                    + Caption.Map(caption => (DetailMark)new Label(start + span / 2d + normal * (side * CaptionGap.IfNone(caption.Size)), caption.Text,
                        CaptionInk.IfNone(Ink), caption.Size) {
                        Angle = CaptionAngle.IfNone(() => double.Atan2(span.Y, span.X)),
                        Face = CaptionFace,
                    }).ToSeq();
            }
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
        internal Seq<DetailMark> Ruled(double radius)
            => toSeq(Range(-(int)double.Floor(radius / Step), 2 * (int)double.Floor(radius / Step) + 1)).Map(index => index * Step)
                .Bind(at => Seq<DetailMark>(new Path([new(at, -radius), new(at, radius)], Ink, Width), new Path([new(-radius, at), new(radius, at)], Ink, Width)));
    }

    internal Seq<DetailMark> Drafted(double radius)
        => this switch {
            Dimension { From: var from, To: var to } when (to - from).IsTiny() => [],
            Dimension dimension => dimension.Lines,
            Graduated scale => scale.Ticks(radius),
            Grid { Step: > 0d and < double.PositiveInfinity } grid => grid.Ruled(radius),
            Grid => [],
            Path or Dot or Label => [this],
        };
}

public sealed class DetailProjection {
    private readonly Transform _screen;
    private readonly Point3d _center;
    private readonly Point2d _focus;
    private readonly double _logicalZoom;

    private DetailProjection(Transform screen, Point3d center, Point2d focus, double dpi, double zoom, double calibration)
        => (_screen, _center, _focus, _logicalZoom, Zoom, PointsPerUnit) = (screen, center, focus, zoom / dpi, zoom, calibration * zoom / dpi);

    public double Zoom { get; }
    public double PointsPerUnit { get; }

    public Primitive.Inset.Model Model(double radius) => new(_center, Zoom, radius);

    public Point2d Project(Point3d point) {
        Vector2d delta = (new Point2d(_screen * point) - _focus) * _logicalZoom;
        return new Point2d(delta.X, -delta.Y);
    }

    public static Option<DetailProjection> Fit(RhinoViewport viewport, Point3d focus, Seq<Point3d> subject, double radius, Interval zoom, Point3d calibration) {
        double dpi = viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d;
        Transform screen = viewport.GetTransform(Rhino.DocObjects.CoordinateSystem.World, Rhino.DocObjects.CoordinateSystem.Screen);
        Point2d center = new(screen * focus);
        Seq<Point2d> points = subject.Map(point => new Point2d(screen * point)).Strict();
        return center.IsValid && !points.IsEmpty && points.ForAll(static point => point.IsValid) && radius is > 0d and < double.PositiveInfinity
            && zoom.T0 > 0d && zoom.T1 >= zoom.T0 && double.IsFinite(zoom.T1)
            && ((viewport.GetWorldToScreenScale(calibration, out double pixels) && pixels > 0d)
                || (viewport.GetWorldToScreenScale(focus, out pixels) && pixels > 0d))
            ? Some(new DetailProjection(screen, focus, center, dpi, double.Clamp(radius * dpi / points.Max(point => point.DistanceTo(center)), zoom.T0, zoom.T1), pixels))
            : None;
    }
}

public sealed record Detail(Point3d Source, double Radius, Readout Title, params Seq<DetailMark> Marks) {
    public Option<(Graduation Division, double PointsPerUnit)> Scale { get; init; }
    public Seq<Point3d> Avoid { get; init; }
    public Seq<Vector2d> Sites { get; init; } = [Vector2d.Zero];
    public Option<Vector2d> PreferredDirection { get; init; }
    public ColorBinding Paper { get; init; } = WidgetStyleSheet.Ground;
    public TextFace Face { get; init; } = TextFace.Empty;
    public double CaptionGap { get; init; } = 16d;

    public Seq<Point2d> KeepClear { get; init; }

    public Option<SKPath> Clip { get; init; }
    public Option<Primitive.Inset.Model> Model { get; init; }

    // --- [DRAWING]

    public Fin<Widget> In(RhinoViewport viewport, SolvedTheme theme)
        => from view in Optional(viewport.ParentView).ToFin(Fault.Of(RhinoReason.Missing, viewport.Id))
           let dpi = view.DisplayPipeline.DpiScale
           from valid in Fault.Unless(Radius is > 0d and < double.PositiveInfinity && CaptionGap is >= 0d and < double.PositiveInfinity
               && (!Sites.IsEmpty || PreferredDirection.Exists(static direction => direction.IsValid && direction.Length > 0d)),
               RhinoReason.OutOfRange, (Radius, CaptionGap, Sites.Count))
           let format = RhinoQuantities.Of(view.Document, Viewports.SpaceIn(viewport), coordinates: true)
           let written = new Func<Readout, string>(readout => readout.Written(format, ScalarScope.Still))
           let caption = Captioned(theme, written)
           from widget in Sited(viewport, dpi, caption, theme.Points(Gap.Row))
               .Traverse(site => Drawn(viewport, theme, dpi, site, caption, written)).As()
           select widget.IfNone(Widget.Empty);

    private Fin<Widget> Drawn(RhinoViewport viewport, SolvedTheme theme, double dpi, Vector2d site, Caption caption, Func<Readout, string> written)
        => from palette in RhinoTheme.HostPalette.RunSafe()
           let read = (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)))
           from ground in read(RhinoTheme.ViewportBackground)
           let sheet = new Sheet(Radius, theme, Face, binding => RhinoTheme.Resolved(binding, read, ground, 0d), written)
           from drawn in sheet.Drawn(Paper, Marks.Bind(mark => mark.Drafted(Radius)), Model.IsNone)
           from pixels in ModelStyles.Picture(theme, theme.Host.Shaping, drawn, new SKSize((float)(2d * Radius), (float)(2d * Radius)), Some((float)dpi), Clip).RunSafe()
           select (new Widget(Framed(pixels, site, viewport, dpi)) + caption.At(site)).In(viewport);

    private WidgetPart Framed(Display.Conduits.DisplayImage.Pixels pixels, Vector2d shift, RhinoViewport viewport, double dpi) {
        WidgetStyle glass = new() { Reveal = WidgetReveal.Always, HaloWidth = 1d, OccludedOpacity = 1d };
        return Model.Match(
            Some: model => {
                Vector2d delta = viewport.WorldToClient(Source) - viewport.WorldToClient(model.Center.Value(ScalarScope.Still));
                Vector2d offset = shift + new Vector2d(delta.X / dpi, -delta.Y / dpi);
                return new WidgetPart(model with { Places = [new LabelPlace(offset)], Annotations = Some(pixels) }) { Style = glass };
            },
            None: () => Clip.IsSome
                ? new WidgetPart(new Primitive.Image(pixels, new Point3d(shift.X, shift.Y, 0d), 2d * Radius, 2d * Radius)) { Style = glass, Frame = new PartFrame.Facing(Source) }
                : new WidgetPart(new Primitive.Inset.Pixels(Source, 1d, Radius, pixels, UnitPoint.Center) { Places = [new LabelPlace(shift)] }) { Style = glass });
    }

    private sealed record Caption(double HalfWidth, double Depth, Func<Vector2d, Widget> At);

    private Caption Captioned(SolvedTheme theme, Func<Readout, string> written) {
        SolvedType type = theme.Typed(TypeRole.Note);
        TextFace face = type.Face.Combine(Face);
        float size = face.Size.IfNone(type.Size);
        float gap = theme.Points(Gap.Row);
        double Width(Readout readout) => theme.Host.Shaping.Width(written(readout), face, size, theme.Host.Format.Culture);
        double title = Width(Title);
        Option<(Readout Text, double Width, double Length)> ruler = Scale
            .Filter(scale => scale.Division.Step * scale.PointsPerUnit is > 0d and < double.PositiveInfinity)
            .Map(scale => {
                Readout text = Readout.Of(scale.Division.Step, scale.Division.Format);
                return (text, Width(text), scale.Division.Step * scale.PointsPerUnit);
            });
        double width = title + ruler.Map(scale => 2d * gap + scale.Width + scale.Length).IfNone(0d);
        double half = width / 2d;
        double depth = Radius + CaptionGap + size + gap;
        PartFrame facing = new PartFrame.Facing(Source);
        WidgetStyle letters = new() {
            Reveal = WidgetReveal.Always, Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d),
            Face = face.Family, FontSize = Some<Scalar>(size), Gap = 0d, Inset = Vector2d.Zero,
        };
        return new Caption(double.Max(half, Radius), depth, shift => {
            double y = shift.Y - depth + size / 2d + gap;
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
        double half = caption.HalfWidth + gap;
        (double left, double right) = (half - origin.X / dpi, (viewport.Size.Width - origin.X) / dpi - half);
        (double bottom, double top) = ((origin.Y - viewport.Size.Height) / dpi + caption.Depth + gap, origin.Y / dpi - Radius - gap);
        return origin.IsValid && left <= right && bottom <= top ? Some(Clearest()) : None;

        Vector2d Clearest() {
            Seq<Vector2d> avoided = Avoid.Map(viewport.WorldToClient).Filter(static point => point.IsValid).Map(Offset).Strict();
            Option<Vector2d> preferred = PreferredDirection.Filter(static direction => direction.IsValid && direction.Length > 0d)
                .Map(static direction => direction / direction.Length);
            Seq<Vector2d> clear = KeepClear.Map(Offset).Strict() + preferred.Map(static _ => Vector2d.Zero).ToSeq();
            double Reach(Vector2d axis) => double.Abs(axis.X) * half + double.Abs(axis.Y) * (axis.Y > 0d ? Radius : caption.Depth);
            Seq<Vector2d> sites = preferred.Map(axis => {
                Vector2d cross = new(-axis.Y, axis.X);
                return Seq(axis, cross, -cross, -axis).Bind(direction => {
                    Vector2d normal = new(-direction.Y, direction.X);
                    double from = Reach(-direction) + gap;
                    double past = avoided.Filter(point => point * normal >= -Reach(-normal) && point * normal <= Reach(normal))
                        .Map(point => double.Max(0d, point * direction)).Max(0d);
                    return Seq(direction * from, direction * (from + past));
                });
            }).IfNone(Sites);
            double Overlap(Vector2d point)
                => double.Max(Radius - point.Length, double.Min(half - double.Abs(point.X), double.Min(point.Y + caption.Depth, -Radius - point.Y)));
            return sites.Map(site => new Vector2d(double.Clamp(site.X, left, right), double.Clamp(site.Y, bottom, top)))
                .MinBy(shift => (clear.Exists(point => Overlap(point - shift) > 0d),
                    avoided.Map(point => double.Max(0d, Overlap(point - shift))).Max(0d),
                    preferred.Map(axis => shift.Length > 0d ? 1d - axis * shift / shift.Length : 1d).IfNone(0d), shift.Length));
        }
    }

    // --- [SHEET]

    private sealed record Sheet(double Radius, SolvedTheme Theme, TextFace Face, Func<ColorBinding, Fin<Unicolour>> Color, Func<Readout, string> Written) {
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
                DetailMark.Dimension or DetailMark.Graduated or DetailMark.Grid => Seq<Pinned>(),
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
            double room = double.Max(0d, Radius - stem);
            float scale = (float)double.Min(1d, room / double.Hypot(width, height));
            Vector2d along = new(double.Cos(mark.Angle), double.Sin(mark.Angle));
            Vector2d offset = mark.Center - Point2d.Origin;
            double bias = scale * (width * double.Abs(offset * along) + height * double.Abs(offset * new Vector2d(-along.Y, along.X)));
            double free = double.Max(0d, double.Pow(room, 2d) - double.Pow(scale * width, 2d) - double.Pow(scale * height, 2d));
            double edge = bias + double.Sqrt(bias * bias + offset.SquareLength * free);
            double fit = offset.IsTiny() ? 1d : edge > 0d ? double.Min(1d, free / edge) : 0d;
            return new Pinned(At(Point2d.Origin + offset * fit), new View.Text(text) {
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

        private static Pinned Traced(Figure figure, ViewStyle style) => new(Vector2.Zero, new View.Mark(figure) { Style = Styled(s_traced, style) });

        private static Look Styled(StyleRole role, ViewStyle style) => new(role) { Rules = new StyleSheet(HashMap((role, style))) };

        private static Vector2 At(Point2d point) => new((float)point.X, (float)point.Y);
    }
}
