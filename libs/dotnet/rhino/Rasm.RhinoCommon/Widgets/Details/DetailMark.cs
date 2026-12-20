using Rasm.Drafting.Annotation;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Typography;
using Rhino.DocObjects;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Details;

// --- [MODELS] --------------------------------------------------------------------------

public closed record DetailMark {
    private static readonly TerminatorShape.Path s_tick = new([(0d, -0.5d), (0d, 0.5d)], Filled: false);

    public sealed record Path(Seq<Point2d> Through, ColorBinding Stroke, double Width) : DetailMark {
        public Option<ColorBinding> Fill { get; init; }
        public Option<DashPattern> Dash { get; init; }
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
        public Option<DashPattern> Dash { get; init; }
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
            double length = span.Length;
            return From.IsValid && To.IsValid && length is > 0d and < double.PositiveInfinity && double.IsFinite(Offset) ? Measured(span / length) : [];

            Seq<DetailMark> Measured(Vector2d tangent) {
                Vector2d normal = Normal(tangent);
                Vector2d shift = normal * Offset;
                double side = double.CopySign(1d, Offset);
                double size = Caption.Map(static label => label.Size).IfNone(0d);
                Option<DetailDimensionStyle> style = drafting.Filter(_ => size is > 0d and < double.PositiveInfinity);
                double gap = style.Map(held => double.Min(double.Abs(Offset), held.ExtensionOffset * size)).IfNone(Witness.Gap);
                double overrun = style.Map(held => held.ExtensionOverrun * size).IfNone(Witness.Overrun);
                double arrow = style.Map(held => double.Min(length / 3d, held.ArrowLength * size)).IfNone(0d);
                Seq<(Point2d Point, bool Hidden)> witnesses = [(From, style.Exists(static held => held.SuppressExtension1)), (To, style.Exists(static held => held.SuppressExtension2))];
                return Seq<DetailMark>(new Path([From + shift, To + shift], Ink, Width) { Dash = Dash })
                    + (Offset is not 0d && Witness.Weight > 0d && double.Abs(Offset) + overrun > gap
                        ? witnesses.Filter(static end => !end.Hidden).Map<DetailMark>(end => new Path([end.Point + normal * (side * gap),
                            end.Point + shift + normal * (side * overrun)], Witness.Ink.IfNone(Ink), Witness.Weight * Width)) : [])
                    + Arrow(From, tangent, Start, StartTerminator, style.Bind(static held => held.Start), Ink)
                    + Arrow(To, -tangent, End, EndTerminator, style.Bind(static held => held.End), Accent)
                    + Caption.Map(caption => (DetailMark)new Label(From + shift + span / 2d + normal * (side * CaptionGap.IfNone(
                            () => style.Map(held => (0.5d + held.TextGap) * size).IfNone(size))), caption.Text, CaptionInk.IfNone(Ink), caption.Size) {
                        Angle = CaptionAngle.IfNone(() => double.Atan2(span.Y, span.X)), Face = CaptionFace,
                    }).ToSeq();

                Seq<DetailMark> Arrow(Point2d at, Vector2d direction, (double Length, double Weight, Option<ColorBinding> Ink) ends,
                    Option<Terminator> explicitForm, Option<TerminatorShape> standard, ColorBinding color) {
                    (double extent, TerminatorShape shape) = explicitForm.Map(form => (ends.Length, form.Shape))
                        .IfNone(() => standard.Map(form => (arrow, form)).IfNone((ends.Length, s_tick)));
                    return Terminated(at + shift, direction, extent, ends.Weight * Width, ends.Ink.IfNone(color), shape);
                }
            }
        }
    }

    public sealed record Angular(Point2d Center, double From, double Sweep, double Radius, ColorBinding Ink) : DetailMark {
        public double Width { get; init; } = 1.3d;
        public Option<DashPattern> Dash { get; init; }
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
                Interval span = new(first, last);
                double sign = double.Sign(Sweep);
                double step = 4d * double.Asin(double.Sqrt(double.Min(0.5d, resolution / (2d * Radius))));
                int segments = (int)double.Clamp(double.Ceiling(angle / step), 1d, 4096d);
                Point2d At(double radians, double distance) => Center + Direction(radians) * distance;
                return Seq<DetailMark>(new Path(toSeq(Range(0, segments + 1)).Map(index => At(span.ParameterAt((double)index / segments), Radius)), Ink, Width) { Dash = Dash })
                    + Witness.Filter(static reach => reach.IsIncreasing && reach.T0 >= 0d && double.IsFinite(reach.T1)).Map(reach =>
                        Seq(first, last).Map<DetailMark>(radians => new Path([At(radians, reach.T0), At(radians, reach.T1)], Ink, Width))).IfNone([])
                    + Seq((At: first, Sign: sign, Form: Start), (At: last, Sign: -sign, Form: End)).Bind(held => held.Form.Map(terminal =>
                        Terminated(At(held.At, Radius), Normal(Direction(held.At)) * held.Sign, terminal.Length, Width, Ink, terminal.Form.Shape)).IfNone([]))
                    + Caption.Map(caption => (DetailMark)new Label(At(span.Mid, Radius + CaptionGap.IfNone(caption.Size)), caption.Text, Ink, caption.Size) { Face = CaptionFace }).ToSeq();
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
                Vector2d normal = Normal(along) / length;
                int count = int.Max(0, (int)double.Ceiling(divisions / stride - 1e-9d) - 1);
                return toSeq(Range(1, count))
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
                return toSeq(Range(first, int.Max(0, last - first + 1))).Map(index => double.FusedMultiplyAdd(index, step, phase));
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
    private static readonly TerminatorShape.Path s_shortArrow = new([(0.75d, -0.35d), (0d, 0d), (0.75d, 0.35d)], Filled: true);
    private static readonly TerminatorShape.Path s_longArrow = new([(1.25d, -0.2d), (0d, 0d), (1.25d, 0.2d)], Filled: true);
    private static readonly TerminatorShape.Path s_longerArrow = new([(1.5d, -0.15d), (0d, 0d), (1.5d, 0.15d)], Filled: true);
    private static readonly TerminatorShape.Path s_datumTriangle = new([(0.866d, -0.5d), (0d, 0d), (0.866d, 0.5d)], Filled: true);
    private static readonly TerminatorShape.Path s_rectangle = new([(0d, -0.25d), (1d, -0.25d), (1d, 0.25d), (0d, 0.25d)], Filled: true);

    public bool SuppressExtension1 { get; init; }
    public bool SuppressExtension2 { get; init; }

    public static Option<DetailDimensionStyle> From(DimensionStyle style)
        => from height in (style.TextHeight is > 0d and < double.PositiveInfinity and var value ? Some(value) : None)
           let arrow = style.ArrowLength / height
           let gap = style.TextGap / height
           let offset = style.ExtensionLineOffset / height
           let overrun = style.ExtensionLineExtension / height
           where Seq(arrow, gap, offset, overrun).ForAll(static value => value is >= 0d and < double.PositiveInfinity)
           select new DetailDimensionStyle(arrow, gap, offset, overrun,
               style.SuppressArrow1 ? Some<TerminatorShape>(s_blank) : Shape(style.ArrowType1), style.SuppressArrow2 ? Some<TerminatorShape>(s_blank) : Shape(style.ArrowType2)) {
               SuppressExtension1 = style.SuppressExtension1, SuppressExtension2 = style.SuppressExtension2,
           };

    private static Option<TerminatorShape> Shape(DimensionStyle.ArrowType type)
        => type switch {
            DimensionStyle.ArrowType.None => s_blank,
            DimensionStyle.ArrowType.SolidTriangle => Terminator.ClosedArrow.Shape,
            DimensionStyle.ArrowType.ShortTriangle => s_shortArrow,
            DimensionStyle.ArrowType.LongTriangle => s_longArrow,
            DimensionStyle.ArrowType.LongerTriangle => s_longerArrow,
            DimensionStyle.ArrowType.SolidDatumTriangle => s_datumTriangle,
            DimensionStyle.ArrowType.OpenArrow => Terminator.OpenArrow.Shape,
            DimensionStyle.ArrowType.Tick => Terminator.Oblique.Shape,
            DimensionStyle.ArrowType.Dot => Terminator.Dot.Shape,
            DimensionStyle.ArrowType.Rectangle => s_rectangle,
            DimensionStyle.ArrowType.UserBlock => None,
        };
}
