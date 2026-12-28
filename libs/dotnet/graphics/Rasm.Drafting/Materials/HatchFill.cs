using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LineFamily(
    Angle Angle, (UnitsNet.Length X, UnitsNet.Length Y) Origin, (UnitsNet.Length Along, UnitsNet.Length Across) Step, params Seq<UnitsNet.Length> Dashes) {
    private sealed record Direction(LineFamily Family, Complex Along, double Period, Complex Step);

    internal LineFamily Sized(Func<UnitsNet.Length, UnitsNet.Length> size)
        => this with { Origin = (size(Origin.X), size(Origin.Y)), Step = (size(Step.Along), size(Step.Across)), Dashes = Dashes.Map(size).Strict() };

    internal static LineFamily Repeated(
        (UnitsNet.Length Width, UnitsNet.Length Height) tile, ((UnitsNet.Length X, UnitsNet.Length Y) From, (UnitsNet.Length X, UnitsNet.Length Y) To) line) {
        (QuantityValue across, QuantityValue up) = ((line.To.X - line.From.X) / tile.Width, (line.To.Y - line.From.Y) / tile.Height);
        (BigInteger slope, BigInteger rise) = QuantityValue.IsZero(up) ? QuantityValue.Zero : QuantityValue.Reduce(across / up);
        (BigInteger columns, BigInteger rows) = (QuantityValue.IsZero(up), QuantityValue.IsNegative(up), QuantityValue.IsNegative(across)) switch {
            (true, _, true) => (BigInteger.MinusOne, BigInteger.Zero),
            (true, _, false) => (BigInteger.One, BigInteger.Zero),
            (false, true, _) => (-slope, -rise),
            (false, false, _) => (slope, rise),
        };
        _ = Euclid.ExtendedGreatestCommonDivisor(columns, rows, out BigInteger beside, out BigInteger below);
        (UnitsNet.Length x, UnitsNet.Length y) = (tile.Width * columns, tile.Height * rows);
        UnitsNet.Length period = (columns.IsZero, rows.IsZero) switch {
            (true, _) => tile.Height,
            (_, true) => tile.Width,
            _ => UnitsNet.Length.FromMillimeters(double.Hypot(x.Millimeters.ToDouble(), y.Millimeters.ToDouble())),
        };
        QuantityValue drawn = rows.IsZero ? QuantityValue.Abs(across) : up / rows;
        return new(
            Angle.FromDegrees(double.RadiansToDegrees(double.Atan2(y.Millimeters.ToDouble(), x.Millimeters.ToDouble()))),
            line.From,
            ((y * (tile.Height * beside) - x * (tile.Width * below)) / period, tile.Width * tile.Height / period),
            drawn >= QuantityValue.One ? [] : [period * drawn, period * (drawn - 1)]);
    }

    [Description("One family for each course of lines that were measured over a tile. A line takes the nearest direction from corner to corner of a few tiles, and runs that touch are one, past the edge of the tile too")]
    internal static Fin<Seq<LineFamily>> Measured(
        (UnitsNet.Length Width, UnitsNet.Length Height) tile, Seq<((UnitsNet.Length X, UnitsNet.Length Y) From, (UnitsNet.Length X, UnitsNet.Length Y) To)> lines, UnitsNet.Length tolerance) {
        const int Steepest = 4;
        double slack = tolerance.Millimeters.ToDouble();
        Seq<Direction> ways = toSeq(
            from rows in Enumerable.Range(0, Steepest + 1)
            from columns in Enumerable.Range(-Steepest, 2 * Steepest + 1)
            where BigInteger.GreatestCommonDivisor(columns, rows).IsOne && (rows > 0 || columns > 0)
            let corner = (X: tile.Width * columns, Y: tile.Height * rows)
            let family = Repeated(tile, ((UnitsNet.Length.Zero, UnitsNet.Length.Zero), corner))
            let way = HatchFill.Millimeters(corner)
            select new Direction(family, way / Complex.Abs(way), Complex.Abs(way), HatchFill.Millimeters(family.Step))).Strict();
        return lines.Map(static line => (From: HatchFill.Millimeters(line.From), To: HatchFill.Millimeters(line.To))).Filter(line => Complex.Abs(line.To - line.From) > slack)
            .Traverse(line => Placed(line)).As().Map(placed => toSeq(placed.GroupBy(static line => line.Way)).Bind(alike => toSeq(alike.OrderBy(static line => line.Across))
                .Fold(Seq<Seq<(Direction Way, double Across, double From, double To)>>(), (held, line) => held.Last.Filter(near => line.Across - near[^1].Across <= slack).Match(
                    Some: near => held.Init.Add(near.Add(line)), None: () => held.Add([line])))
                .Map(course => Coursed(alike.Key, course))).Strict());

        Fin<(Direction Way, double Across, double From, double To)> Placed((Complex From, Complex To) line) {
            Direction nearest = ways.Tail.Fold(ways[0], (held, way) => Off(way) < Off(held) ? way : held);
            (Complex from, Complex to) = (Complex.Conjugate(nearest.Along) * line.From, Complex.Conjugate(nearest.Along) * line.To);
            double across = (from + to).Imaginary / 2d;
            double course = double.Floor((across + slack) / nearest.Step.Imaginary);
            double start = double.Min(from.Real, to.Real) - course * nearest.Step.Real;
            double turned = start - double.Floor((start + slack) / nearest.Period) * nearest.Period;
            return Fault.Unless(Off(nearest) <= slack, DraftingReason.Range, line).Map(_ => (nearest, across - course * nearest.Step.Imaginary, turned, turned + double.Abs((to - from).Real)));

            double Off(Direction way) => double.Abs((Complex.Conjugate(way.Along) * (line.To - line.From)).Imaginary);
        }

        LineFamily Coursed(Direction way, Seq<(Direction Way, double Across, double From, double To)> course) {
            Seq<(double From, double To)> touching = toSeq(course.OrderBy(static line => line.From)).Fold(Seq<(double From, double To)>(), (held, line) => held.Last.Filter(last => line.From <= last.To + slack).Match(
                Some: last => held.Init.Add((last.From, double.Max(last.To, line.To))), None: () => held.Add((line.From, line.To))));
            Seq<(double From, double To)> runs = touching.Count > 1 && touching[^1].To - way.Period + slack >= touching[0].From
                ? (touching[^1].From - way.Period, double.Max(touching[0].To, touching[^1].To - way.Period)).Cons(touching.Tail.Init).Strict() : touching;
            Seq<double> dashes = runs.Zip(runs.Tail.Add((runs[0].From + way.Period, 0d)), static (run, next) => Seq(run.To - run.From, run.To - next.From)).Flatten().Strict();
            Complex origin = new Complex(runs[0].From, course.Sum(static line => line.Across * (line.To - line.From)) / course.Sum(static line => line.To - line.From)) * way.Along;
            return way.Family with {
                Origin = (UnitsNet.Length.FromMillimeters(origin.Real), UnitsNet.Length.FromMillimeters(origin.Imaginary)),
                Dashes = dashes.Exists(dash => dash < -slack) ? dashes.Map(static dash => UnitsNet.Length.FromMillimeters(dash)).Strict() : [],
            };
        }
    }
}

public closed record HatchFill {
    public sealed record Tinted : HatchFill {
        internal Tinted(Ratio screening) => Screening = screening;

        public static readonly Tinted Solid = new(Ratio.FromPercent(100));

        public Ratio Screening { get; }

        [MethodShape]
        public static Fin<Tinted> Validated(Ratio screening)
            => Fault.Unless(screening > Ratio.Zero && screening <= Solid.Screening, DraftingReason.Range, screening).Map(_ => new Tinted(screening));
    }

    public sealed record Lined : HatchFill {
        internal Lined(Seq<LineFamily> families, UnitsNet.Length pitch, bool trueSize = false, Option<LineWidth> pen = default)
            => (Families, Pitch, TrueSize, Pen) = (families, pitch, trueSize, pen);

        public Seq<LineFamily> Families { get; }
        public UnitsNet.Length Pitch { get; }
        [Description("Lengths are those of what is drawn, as courses of brick, and follow the scale. Without it they are lengths on paper")]
        public bool TrueSize { get; }
        [Description("Pen the lengths on paper are stated for, which widen with a wider one. At a scale, the pen it is drawn with")]
        public Option<LineWidth> Pen { get; }

        [MethodShape]
        public static Fin<Lined> Validated(Seq<LineFamily> families, UnitsNet.Length pitch, bool trueSize = false, Option<LineWidth> pen = default)
            => (Fault.Unless(!families.IsEmpty, DraftingReason.Empty, nameof(Families)),
                Fault.Unless(SheetBounds.Positive(pitch), DraftingReason.Range, pitch),
                families.Map(static (family, index) => Fault.Unless(SheetBounds.Positive(family.Step.Across), DraftingReason.Range, family.Step.Across, index))
                    .Traverse(static held => held).As())
                .Apply((_, _, _) => new Lined(families.Strict(), pitch, trueSize, pen)).As();

        public static Fin<Lined> Parallel(Angle angle, UnitsNet.Length spacing, bool trueSize = false, params Seq<UnitsNet.Length> dashes)
            => Fault.Unless(SheetBounds.Positive(spacing), DraftingReason.Range, spacing)
                .Map(_ => new Lined(Ruled(angle, spacing, [(UnitsNet.Length.Zero, dashes)]).Families, spacing, trueSize));

        [Description("Lines of one tile that come round again. Those that were measured take a tolerance, within which they lie straight, on one course or end to end")]
        public static Fin<Lined> Repeating(
            (UnitsNet.Length Width, UnitsNet.Length Height) tile, UnitsNet.Length pitch,
            Seq<((UnitsNet.Length X, UnitsNet.Length Y) From, (UnitsNet.Length X, UnitsNet.Length Y) To)> lines, bool trueSize = false, Option<LineWidth> pen = default, Option<UnitsNet.Length> tolerance = default)
            => from tiled in Fault.Unless(SheetBounds.Positive(tile.Width) && SheetBounds.Positive(tile.Height) && tolerance.ForAll(SheetBounds.Positive), DraftingReason.Range, (tile, tolerance))
               from families in tolerance.Match(Some: slack => LineFamily.Measured(tile, lines, slack), None: () => lines.Map(line => LineFamily.Repeated(tile, line)).Strict())
               from lined in Validated(families, pitch, trueSize, pen)
               select lined;

        public static Fin<Lined> Coursed(
            UnitsNet.Length height, UnitsNet.Length joint, Seq<(UnitsNet.Length Offset, Seq<UnitsNet.Length> Units)> courses,
            bool trueSize = true, Option<LineWidth> pen = default) {
            Seq<UnitsNet.Length> units = courses.Bind(static course => course.Units).Strict();
            Seq<UnitsNet.Length> runs = courses.Map(course => course.Units.Fold(UnitsNet.Length.Zero, (run, unit) => run + unit + joint)).Distinct().Strict();
            return (Fault.Unless(SheetBounds.Positive(height) && SheetBounds.Measured(joint) && units.ForAll(SheetBounds.Positive), DraftingReason.Range, (height, joint, units)),
                    Fault.Unless(!courses.IsEmpty && courses.ForAll(static course => !course.Units.IsEmpty), DraftingReason.Empty, nameof(courses)),
                    Fault.Unless(runs.Count <= 1, DraftingReason.Uneven, runs))
                .Apply((_, _, _) => {
                    UnitsNet.Length rise = height + joint;
                    Seq<UnitsNet.Length> faces = joint > UnitsNet.Length.Zero ? Seq(-joint, UnitsNet.Length.Zero) : Seq(UnitsNet.Length.Zero);
                    return new Lined(
                        courses.Map((course, index) => faces.Bind(face =>
                                ((UnitsNet.Length.Zero, rise * (index + 1) + face), (runs[0], rise * (index + 1) + face))
                                    .Cons(course.Units.Scan(course.Offset, (at, unit) => at + unit + joint).Tail
                                        .Map(at => ((at + face, rise * index), (at + face, rise * index + height))))))
                            .Flatten().Map(line => LineFamily.Repeated((runs[0], rise * courses.Count), line)).Strict(),
                        units.Fold(joint > UnitsNet.Length.Zero ? UnitMath.Min(height, joint) : height, static (least, unit) => UnitMath.Min(least, unit)), trueSize, pen);
                }).As();
        }

        internal static Lined Ruled(Angle angle, UnitsNet.Length repeat, Seq<(UnitsNet.Length Offset, Seq<UnitsNet.Length> Dashes)> lines, Option<LineWidth> pen = default) {
            (double sine, double cosine) = double.SinCos(angle.Radians.ToDouble());
            Seq<UnitsNet.Length> offsets = lines.Map(static line => line.Offset).Strict();
            return new(
                lines.Map(line => new LineFamily(angle, (line.Offset * -sine, line.Offset * cosine), (UnitsNet.Length.Zero, repeat), line.Dashes)).Strict(),
                offsets.Zip(offsets.Tail.Add(offsets[0] + repeat)).Map(static pair => pair.Second - pair.First).Fold(repeat, static (least, gap) => UnitMath.Min(least, gap)),
                pen: pen);
        }

        [Description("The lines of both in one hatch. Lengths of the other count as this one states its own, on paper or at true size and for its pen")]
        public Lined Combine(Lined other) => new(Families + other.Families, UnitMath.Min(Pitch, other.Pitch), TrueSize, Pen);

        internal Lined Resolved(DrawingScale scale, LineWidth pen)
            => TrueSize
                ? Sized(scale.ToPaper, pen)
                : Pen.Map(drawn => UnitMath.Max(Pitch * (pen.Width / drawn.Width), pen.MinimumGap) / Pitch)
                    .Match(Some: ratio => Sized(length => length * ratio, pen), None: () => Sized(identity, pen));

        private Lined Sized(Func<UnitsNet.Length, UnitsNet.Length> size, LineWidth pen) => new(Families.Map(family => family.Sized(size)).Strict(), size(Pitch), pen: pen);
    }

    public sealed record Spanning : HatchFill {
        internal Spanning(Seq<Seq<(double Along, double Across)>> figures, Option<double> repeat = default) => (Figures, Repeat) = (figures, repeat);

        public static readonly Spanning Quilt = new(
            [toSeq(Generate.LinearSpacedMap(33, 0d, 1d, static at => (
                Along: 0.5d * at + 0.08d * double.SinPi(4d * at),
                Across: 0.5d - 0.5d * double.CosPi(2d * at)))).Strict()],
            repeat: 0.5d);

        public Seq<Seq<(double Along, double Across)>> Figures { get; }
        public Option<double> Repeat { get; }

        [MethodShape]
        public static Fin<Spanning> Validated(Seq<Seq<(double Along, double Across)>> figures, Option<double> repeat = default)
            => (Fault.Unless(!figures.IsEmpty && figures.ForAll(static figure => figure.Count > 1), DraftingReason.Empty, nameof(Figures)),
                Fault.Unless(figures.ForAll(static figure => figure.ForAll(static at => double.IsFinite(at.Along) && double.IsFinite(at.Across)))
                    && repeat.ForAll(static length => length is > 0d and < double.PositiveInfinity), DraftingReason.Range, repeat))
                .Apply((_, _) => new Spanning(figures.Strict(), repeat)).As();
    }

    public bool Legible(DrawingScale scale, LineWidth pen)
        => this switch {
            Tinted or Spanning => true,
            Lined lined => lined.Resolved(scale, pen).Pitch >= pen.MinimumGap,
        };

    public HatchFill At(DrawingScale scale, LineWidth pen)
        => this switch {
            Tinted or Spanning => this,
            Lined lined => lined.Resolved(scale, pen),
        };

    // --- [LINES]

    [Description("Lines of this fill cut to closed outlines, dots as lines of no length. An outline within another is a hole. A figure runs along the longest side and ends at the edge. A tint has none")]
    public Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> Lines(params Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> outlines) {
        Seq<(Complex From, Complex To)> sides = outlines.Bind(Sides).Strict();
        Seq<Seq<Complex>> lines = this switch {
            _ when sides.IsEmpty => [],
            Tinted => [],
            Lined { Families: var families } => families.Bind(family => Hatched(family, sides)),
            Spanning spanning => Stretched(spanning, sides),
        };
        return lines.Map(static line => line.Map(static at => (UnitsNet.Length.FromMillimeters(at.Real), UnitsNet.Length.FromMillimeters(at.Imaginary))).Strict()).Strict();
    }

    internal static Seq<(Complex From, Complex To)> Sides(Seq<(UnitsNet.Length X, UnitsNet.Length Y)> outline) {
        Seq<Complex> corners = outline.Map(Millimeters).Strict();
        return corners.Zip(corners.Tail + corners.Head.ToSeq(), static (from, to) => (From: from, To: to)).Filter(static side => side.From != side.To).Strict();
    }

    internal static Complex Millimeters((UnitsNet.Length X, UnitsNet.Length Y) at) => new(at.X.Millimeters.ToDouble(), at.Y.Millimeters.ToDouble());

    private static Seq<Seq<Complex>> Hatched(LineFamily family, Seq<(Complex From, Complex To)> sides) {
        Complex step = Millimeters(family.Step);
        Seq<double> dashes = family.Dashes.Map(static dash => dash.Millimeters.ToDouble()).Strict();
        Seq<double> starts = dashes.Scan(0d, static (at, dash) => at + double.Abs(dash)).Strict();
        double period = starts[^1];
        return Kept(sides, Millimeters(family.Origin), Complex.FromPolarCoordinates(1d, family.Angle.Radians.ToDouble()), (least, most) =>
            Whole(least.Imaginary / step.Imaginary, most.Imaginary / step.Imaginary).Bind(row => period is 0d
                ? [[new Complex(least.Real, row * step.Imaginary), new Complex(most.Real, row * step.Imaginary)]]
                : Whole((least.Real - row * step.Real) / period - 1d, (most.Real - row * step.Real) / period).Map(cycle => row * step + cycle * period)
                    .Bind(origin => starts.Zip(dashes).Filter(static mark => mark.Second >= 0d).Map(mark => Seq(origin + mark.First, origin + mark.First + mark.Second)))));
    }

    private static Seq<Seq<Complex>> Stretched(Spanning fill, Seq<(Complex From, Complex To)> sides) {
        (Complex from, Complex to) = sides.Fold(sides[0], static (longest, side) => Complex.Abs(side.To - side.From) > Complex.Abs(longest.To - longest.From) ? side : longest);
        return Kept(sides, from, (to - from) / Complex.Abs(to - from), (least, most) => {
            (double run, double depth) = (most.Real - least.Real, most.Imaginary - least.Imaginary);
            (double advance, double unit) = fill.Repeat.Match(Some: repeat => (repeat * depth, depth), None: () => (run, run));
            return Whole(0d, depth > 0d ? double.Ceiling(run / advance) - 1d : -1d)
                .Bind(at => fill.Figures.Map(figure => figure.Map(place => least + new Complex(at * advance + place.Along * unit, place.Across * depth)).Strict()));
        });
    }

    private static Seq<int> Whole(double from, double to)
        => int.CreateSaturating(double.Ceiling(from)) is var first && double.Floor(to) >= first ? toSeq(Enumerable.Sequence(first, int.CreateSaturating(double.Floor(to)), 1)) : [];

    private static Seq<Seq<Complex>> Kept(Seq<(Complex From, Complex To)> sides, Complex origin, Complex turn, Func<Complex, Complex, Seq<Seq<Complex>>> drawn) {
        Seq<(Complex From, Complex To)> turned = sides.Map(side => (From: (side.From - origin) / turn, To: (side.To - origin) / turn)).Strict();
        (Complex least, Complex most) = turned.Fold((turned[0].From, turned[0].From), static (held, side) => (
            new Complex(double.Min(held.Item1.Real, side.From.Real), double.Min(held.Item1.Imaginary, side.From.Imaginary)),
            new Complex(double.Max(held.Item2.Real, side.From.Real), double.Max(held.Item2.Imaginary, side.From.Imaginary))));
        return drawn(least, most).Bind(line => line.Zip(line.Tail).Bind(leg => Pieces(leg.First, leg.Second)).Fold(Seq<Seq<Complex>>(), static (runs, piece) =>
                runs.Last.Filter(run => run[^1] == piece.From).Match(
                    Some: run => runs.Take(runs.Count - 1).Add(run.Add(piece.To)),
                    None: () => runs.Add([piece.From, piece.To]))))
            .Map(line => line.Map(at => at * turn + origin));

        Seq<(Complex From, Complex To)> Pieces(Complex from, Complex to) {
            Complex way = to - from;
            Seq<double> stops = toSeq((turned.Choose(side => (Cross(way, side.To - side.From), Cross(side.From - from, side.To - side.From), Cross(side.From - from, way)) switch {
                (0d, _, _) => None,
                (var slant, var along, var across) => Some(along / slant).Filter(at => at is > 0d and < 1d && across / slant is >= 0d and <= 1d),
            }) + Seq(0d, 1d)).Distinct().Order()).Strict();
            return stops.Zip(stops.Tail).Filter(span => Holds(from + (span.First + span.Second) / 2d * way))
                .Map(span => (from + span.First * way, span.Second is 1d ? to : from + span.Second * way));
        }

        bool Holds(Complex at) => int.IsOddInteger(turned.Count(side => (side.From.Imaginary > at.Imaginary) != (side.To.Imaginary > at.Imaginary)
            && (Cross(side.To - side.From, at - side.From) > 0d) == (side.To.Imaginary > side.From.Imaginary)));

        static double Cross(Complex left, Complex right) => left.Real * right.Imaginary - left.Imaginary * right.Real;
    }
}
