using System.ComponentModel;
using Rasm.Drafting.Annotation;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Figures;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rhino;
using Rhino.DocObjects;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Callouts;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CalloutMark {
    public sealed record Path(Seq<Point2d> Through, ColorBinding Stroke, double Width) : CalloutMark {
        public Option<ColorBinding> Fill { get; init; }
        public Option<DashPattern> Dash { get; init; }
        public Option<(double Pitch, double Width, ColorBinding Ink)> Hatch { get; init; }
        public Seq<Seq<Point2d>> Holes { get; init; }
        public bool Closed { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;
        public SKStrokeCap Cap { get; init; } = SKStrokeCap.Butt;
        public SKStrokeJoin Join { get; init; } = SKStrokeJoin.Round;
        public double HatchAngle { get; init; } = -double.Pi / 4d;
    }

    public sealed record Dot(Point2d Center, double Radius, ColorBinding Color) : CalloutMark;

    public sealed record Label(Point2d Center, Readout Text, ColorBinding Ink, double Size) : CalloutMark {
        public double Angle { get; init; }
        public TextStyle TextStyle { get; init; } = TextStyle.Empty;
        public TextPaint TextPaint { get; init; } = TextPaint.Empty;
        public int Priority { get; init; }
        public Seq<Vector2d> Offsets { get; init; }
    }

    public sealed record Dimension(Point2d From, Point2d To, double Offset, ColorBinding Ink, ColorBinding Accent) : CalloutMark {
        public Option<(Readout Text, double Size)> Caption { get; init; }
        public double Width { get; init; } = 1.3d;
        public Option<DashPattern> Dash { get; init; }
        public (double Gap, double Overrun, double Weight, Option<ColorBinding> Ink) Witness { get; init; } = (0d, 4d, 0.65d, None);
        public (double Length, double Weight, Option<ColorBinding> Ink) Start { get; init; } = (10d, 1d, None);
        public (double Length, double Weight, Option<ColorBinding> Ink) End { get; init; } = (10d, 1.5d, None);
        public Option<Terminator> StartTerminator { get; init; }
        public Option<Terminator> EndTerminator { get; init; }
        public TextStyle CaptionTextStyle { get; init; } = TextStyle.Empty;
        public TextPaint CaptionPaint { get; init; } = TextPaint.Empty;
        public Option<double> CaptionGap { get; init; }
        public Option<double> CaptionAngle { get; init; }
        public Option<ColorBinding> CaptionInk { get; init; }

        internal Seq<CalloutMark> Lines(Option<CalloutDimensionStyle> drafting) {
            Vector2d span = To - From;
            double length = span.Length;
            return length is > 0d and < double.PositiveInfinity && From.IsValid && To.IsValid && double.IsFinite(Offset)
                ? Dimensioned(drafting, span / length, length) : [];
        }

        private Seq<CalloutMark> Dimensioned(Option<CalloutDimensionStyle> drafting, Vector2d tangent, double length) {
            double height = Caption.Map(static words => words.Size).IfNone(0d);
            Option<CalloutDimensionStyle> style = drafting.Filter(_ => height is > 0d and < double.PositiveInfinity);
            Vector2d normal = Normal(tangent);
            Vector2d outward = normal * double.CopySign(1d, Offset);
            Vector2d shift = normal * Offset;
            Point2d middle = From + tangent * (length / 2d) + shift;
            double reach = double.Abs(Offset);
            double gap = style.Map(held => double.Min(reach, double.Max(held.ExtensionOffset * height,
                held.FixedExtension.Map(fixedLength => reach - fixedLength * height).IfNone(0d)))).IfNone(Witness.Gap);
            double overrun = style.Map(held => held.ExtensionOverrun * height).IfNone(Witness.Overrun);
            Option<double> arrow = style.Map(held => double.Min(length / 3d, held.ArrowLength * height));
            bool first = !drafting.Exists(static held => held.SuppressLine1);
            bool last = !drafting.Exists(static held => held.SuppressLine2);
            Seq<CalloutMark> rule = first || last ? [new Path([first ? From + shift : middle, last ? To + shift : middle], Ink, Width) { Dash = Dash }] : [];
            return rule + Seq((Point: From, Hidden: drafting.Exists(static held => held.SuppressExtension1)),
                    (Point: To, Hidden: drafting.Exists(static held => held.SuppressExtension2)))
                .Filter(end => !end.Hidden && reach > 0d && Witness.Weight > 0d && reach + overrun > gap)
                .Map<CalloutMark>(end => new Path([end.Point + outward * gap, end.Point + shift + outward * overrun], Witness.Ink.IfNone(Ink), Width * Witness.Weight))
                + (first ? Arrow(From, tangent, Start, StartTerminator, drafting.Bind(static held => held.Start), Ink) : [])
                + (last ? Arrow(To, -tangent, End, EndTerminator, drafting.Bind(static held => held.End), Accent) : [])
                + Caption.Map<CalloutMark>(words => new Label(middle + outward * CaptionGap.IfNone(
                    () => style.Map(held => (0.5d + held.TextGap) * height).IfNone(height)), words.Text, CaptionInk.IfNone(Ink), words.Size) {
                    Angle = CaptionAngle.IfNone(() => double.Atan2(tangent.Y, tangent.X)), TextStyle = CaptionTextStyle, TextPaint = CaptionPaint,
                }).ToSeq();

            Seq<CalloutMark> Arrow(Point2d at, Vector2d direction, (double Length, double Weight, Option<ColorBinding> Ink) end,
                Option<Terminator> authored, Option<TerminatorShape> standard, ColorBinding ink) {
                (double extent, TerminatorShape shape) = authored.Map(form => (end.Length, form.Shape))
                    .IfNone(() => standard.Map(form => (arrow.IfNone(end.Length), form)).IfNone((end.Length, s_tick)));
                return Terminated(at + shift, direction, extent, end.Weight * Width, end.Ink.IfNone(ink), shape);
            }
        }
    }

    public sealed record Angular(Point2d Center, double From, double Sweep, double Radius, ColorBinding Ink) : CalloutMark {
        public double Width { get; init; } = 1.3d;
        public Option<DashPattern> Dash { get; init; }
        public Option<Interval> Witness { get; init; }
        public Option<(Terminator Form, double Length)> Start { get; init; }
        public Option<(Terminator Form, double Length)> End { get; init; }
        public Option<(Readout Text, double Size)> Caption { get; init; }
        public TextStyle CaptionTextStyle { get; init; } = TextStyle.Empty;
        public TextPaint CaptionPaint { get; init; } = TextPaint.Empty;
        public Option<double> CaptionGap { get; init; }

        internal Seq<CalloutMark> Lines(double resolution) {
            double angle = double.Abs(Sweep);
            return Center.IsValid && double.IsFinite(From) && Radius is > 0d and < double.PositiveInfinity && angle is > 0d and <= double.Tau
                ? Drawn()
                : [];

            Seq<CalloutMark> Drawn() {
                double first = double.Ieee754Remainder(From, double.Tau);
                double last = first + Sweep;
                Interval span = new(first, last);
                double sign = double.Sign(Sweep);
                Vector2d radial = Direction(first);
                Vector2d transverse = Normal(radial) * sign;
                Plane plane = new(new Point3d(Center.X, Center.Y, 0d), new Vector3d(radial.X, radial.Y, 0d), new Vector3d(transverse.X, transverse.Y, 0d));
                using ArcCurve arc = new(new Arc(plane, Radius, angle));
                using PolylineCurve? sampled = arc.ToPolyline(resolution, RhinoMath.DefaultAngleTolerance, 0d, 0d);
                Seq<CalloutMark> curve = sampled is not null && sampled.TryGetPolyline(out Polyline polyline)
                    ? [new Path(toSeq(polyline).Map(static at => new Point2d(at)), Ink, Width) { Dash = Dash, Closed = angle == double.Tau }]
                    : [];
                Point2d At(double radians, double distance) => Center + Direction(radians) * distance;
                return curve
                    + Witness.Filter(static reach => reach.IsIncreasing && reach.T0 >= 0d && double.IsFinite(reach.T1)).Map(reach =>
                        Seq(first, last).Map<CalloutMark>(radians => new Path([At(radians, reach.T0), At(radians, reach.T1)], Ink, Width))).IfNone([])
                    + Seq((At: first, Sign: sign, Form: Start), (At: last, Sign: -sign, Form: End)).Bind(held => held.Form.Map(terminal =>
                        Terminated(At(held.At, Radius), Normal(Direction(held.At)) * held.Sign, terminal.Length, Width, Ink, terminal.Form.Shape)).IfNone([]))
                    + Caption.Map(caption => (CalloutMark)new Label(At(span.Mid, Radius + CaptionGap.IfNone(caption.Size)), caption.Text, Ink, caption.Size) { TextStyle = CaptionTextStyle, TextPaint = CaptionPaint }).ToSeq();
            }
        }

        private static Vector2d Direction(double angle) {
            (double sine, double cosine) = double.SinCos(angle);
            return new(cosine, sine);
        }
    }

    [Description("The length of a line that bends, measured beside it, with the caption at its middle and turned with it")]
    public sealed record Curved(Seq<Point2d> Along, double Offset, ColorBinding Ink) : CalloutMark {
        public Option<(Readout Text, double Size)> Caption { get; init; }
        public double Width { get; init; } = 1.2d;
        public (double Overrun, double Weight) Witness { get; init; } = (3d, 0.7d);

        internal Seq<CalloutMark> Lines() {
            using PolylineCurve path = new(Along.Map(static at => new Point3d(at.X, at.Y, 0d)));
            return Along.Count > 1 && path.NormalizedLengthParameter(0.5d, out double middle) ? Drawn(path, middle) : [];
        }

        private Seq<CalloutMark> Drawn(PolylineCurve path, double middle) {
            double side = double.CopySign(1d, Offset);
            Vector3d turn = path.TangentAt(middle);
            Vector2d Flat(Vector3d along) => new(along.X, along.Y);
            Point2d Beside(double at, double by) => new Point2d(path.PointAt(at)) + by * Normal(Flat(path.TangentAt(at)));
            return [
                new Path(Along.Map((_, index) => Beside(index, Offset)).Strict(), Ink, Width),
                .. Seq(0d, Along.Count - 1d).Map<CalloutMark>(end => new Path([Beside(end, 0d), Beside(end, Offset + side * Witness.Overrun)], Ink, Width * Witness.Weight)),
                .. Caption.Map<CalloutMark>(words => new Label(Beside(middle, Offset + side * words.Size), words.Text, Ink, words.Size) {
                    Angle = double.Ieee754Remainder(double.Atan2(turn.Y, turn.X), double.Pi),
                }).ToSeq(),
            ];
        }
    }

    public sealed record Graduated(Point2d From, Point2d To, Graduation Division, double Span, Func<int, (double Length, double Width, ColorBinding Ink)> Appearance) : CalloutMark {
        public double MinimumSpacing { get; init; } = 1d;

        internal Seq<CalloutMark> Ticks(double radius) {
            Vector2d along = To - From;
            double length = along.Length;
            double divisions = Span / Division.Step;
            return (length, divisions) switch {
                ( > 0d and < double.PositiveInfinity, > 1d and < int.MaxValue) when Division.Step > 0d && MinimumSpacing is > 0d and < double.PositiveInfinity
                    => Spaced(),
                _ => [],
            };

            Seq<CalloutMark> Spaced() {
                double stride = double.Clamp(double.Ceiling(divisions * MinimumSpacing / double.Min(length, 2d * radius)), 1d, divisions);
                Vector2d normal = Normal(along) / length;
                int count = (int)double.Ceiling(divisions / stride) - 1;
                return toSeq(Range(1, count)).Map(index => index * stride).TakeWhile(at => at < divisions)
                    .Map(at => (At: From + along * (at / divisions), Mark: Appearance((int)at)))
                    .Filter(static tick => double.IsFinite(tick.Mark.Length) && tick.Mark.Length is not 0d && tick.Mark.Width is > 0d and < double.PositiveInfinity)
                    .Map(tick => (CalloutMark)new Path([tick.At, tick.At + normal * tick.Mark.Length], tick.Mark.Ink, tick.Mark.Width));
            }
        }
    }

    public sealed record Grid(double Step, ColorBinding Ink, double Width) : CalloutMark {
        public double MinimumSpacing { get; init; } = 1d;
        public Point2d Origin { get; init; } = Point2d.Origin;

        internal Seq<CalloutMark> Ruled(double radius) {
            double step = Step * double.Max(1d, double.Ceiling(MinimumSpacing / Step));
            return (Step, MinimumSpacing, step, 2d * radius / step) switch {
                ( > 0d, > 0d, < double.PositiveInfinity, >= 0d and < int.MaxValue - 1) when Origin.IsValid =>
                    Lines(Origin.X).Map<CalloutMark>(at => new Path([new(at, -radius), new(at, radius)], Ink, Width))
                    + Lines(Origin.Y).Map<CalloutMark>(at => new Path([new(-radius, at), new(radius, at)], Ink, Width)),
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

    internal const double PixelTolerance = 0.25d;

    private static readonly TerminatorShape.Path s_tick = new([(0d, -0.5d), (0d, 0.5d)], Filled: false);

    private static Vector2d Normal(Vector2d direction) => new(-direction.Y, direction.X);

    private static Seq<CalloutMark> Terminated(Point2d tip, Vector2d tangent, double length, double width, ColorBinding ink, TerminatorShape form) {
        Vector2d normal = Normal(tangent);
        return length is > 0d and < double.PositiveInfinity && width is > 0d and < double.PositiveInfinity
            ? form switch {
                TerminatorShape.Path { Vertices.IsEmpty: true } => [],
                TerminatorShape.Circle { Filled: true } circle => [new Dot(tip, length * circle.Radius, ink)],
                TerminatorShape.Circle circle => [new Path(toSeq(MathNet.Numerics.Generate.LinearSpacedMap(33, 0d, double.Tau, angle =>
                    tip + (tangent * double.Cos(angle) + normal * double.Sin(angle)) * (length * circle.Radius))), ink, width)],
                TerminatorShape.Path path => [new Path(path.Vertices.Map(at => tip + (tangent * at.Along + normal * at.Across) * length), ink, width) {
                    Fill = path.Filled ? Some(ink) : None,
                }],
            }
            : [];
    }

    internal Seq<CalloutMark> Drafted(double radius, double dpi, Option<CalloutDimensionStyle> drafting)
        => this switch {
            Dimension dimension => dimension.Lines(drafting),
            Angular angular => angular.Lines(PixelTolerance / dpi),
            Curved curved => curved.Lines(),
            Graduated scale => scale.Ticks(radius),
            Grid grid => grid.Ruled(radius),
            Path or Dot or Label => [this],
        };
}

public sealed record CalloutDimensionStyle(
    double ArrowLength, double TextGap, double ExtensionOffset, double ExtensionOverrun, Option<TerminatorShape> Start, Option<TerminatorShape> End) {
    private static readonly TerminatorShape.Path s_blank = new([], Filled: false);
    private static readonly Lazy<HashMap<DimensionStyle.ArrowType, TerminatorShape>> s_arrows = new(static () => toHashMap(toSeq(Enum.GetValues<DimensionStyle.ArrowType>())
        .Choose(static type => Arrowhead.GetPoints(type) is { Length: > 0 } points
            ? Some((type, (TerminatorShape)new TerminatorShape.Path(toSeq(points).Map(static point => (Along: -point.X, Across: point.Y)).Strict(), Filled: type is not DimensionStyle.ArrowType.OpenArrow)))
            : None)));

    public bool SuppressExtension1 { get; init; }
    public bool SuppressExtension2 { get; init; }
    public bool SuppressLine1 { get; init; }
    public bool SuppressLine2 { get; init; }
    public Option<double> FixedExtension { get; init; }

    public static Option<CalloutDimensionStyle> From(DimensionStyle style)
        => from height in style.TextHeight is > 0d and < double.PositiveInfinity and var value ? Some(value) : None
           let arrow = style.ArrowLength / height
           let gap = style.TextGap / height
           let offset = style.ExtensionLineOffset / height
           let overrun = style.ExtensionLineExtension / height
           let fixedLength = style.FixedExtensionLength / height
           where Seq(arrow, gap, offset, overrun).ForAll(static value => value is >= 0d and < double.PositiveInfinity)
           select new CalloutDimensionStyle(arrow, gap, offset, overrun,
               style.SuppressArrow1 ? Some<TerminatorShape>(s_blank) : Shape(style.ArrowType1), style.SuppressArrow2 ? Some<TerminatorShape>(s_blank) : Shape(style.ArrowType2)) {
               SuppressExtension1 = style.SuppressExtension1, SuppressExtension2 = style.SuppressExtension2,
               SuppressLine1 = style.SuppressDimensionLine1, SuppressLine2 = style.SuppressDimensionLine2,
               FixedExtension = style.FixedExtensionOn && fixedLength is >= 0d and < double.PositiveInfinity ? Some(fixedLength) : None,
           };

    private static Option<TerminatorShape> Shape(DimensionStyle.ArrowType type)
        => type is DimensionStyle.ArrowType.None ? Some<TerminatorShape>(s_blank) : s_arrows.Value.Find(type);
}
