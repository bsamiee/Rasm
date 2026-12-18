using Rasm.Drafting;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Typography;
using Rhino.DocObjects;
using SkiaSharp;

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
        public int Priority { get; init; }
        public Seq<Vector2d> Offsets { get; init; }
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
