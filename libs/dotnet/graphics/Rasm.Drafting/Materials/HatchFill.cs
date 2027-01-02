using System.Numerics;
using MathNet.Numerics;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using SuperLinq;
using UnitsNet;

namespace Rasm.Drafting.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LineFamily(
    Angle Angle, (UnitsNet.Length X, UnitsNet.Length Y) Origin, (UnitsNet.Length Along, UnitsNet.Length Across) Step, params Seq<UnitsNet.Length> Dashes) {
    internal LineFamily Sized(Func<UnitsNet.Length, UnitsNet.Length> size)
        => this with { Origin = (size(Origin.X), size(Origin.Y)), Step = (size(Step.Along), size(Step.Across)), Dashes = Dashes.Map(size).Strict() };

    internal static LineFamily Repeated(
        (UnitsNet.Length Width, UnitsNet.Length Height) tile, ((UnitsNet.Length X, UnitsNet.Length Y) From, (UnitsNet.Length X, UnitsNet.Length Y) To) line) {
        (QuantityValue across, QuantityValue up) = ((line.To.X - line.From.X) / tile.Width, (line.To.Y - line.From.Y) / tile.Height);
        bool horizontal = QuantityValue.IsZero(up);
        (BigInteger slope, BigInteger rise) = horizontal ? QuantityValue.Zero : QuantityValue.Reduce(across / up);
        (BigInteger dx, BigInteger dy) = horizontal ? (BigInteger.One, BigInteger.Zero) : (slope, rise);
        (BigInteger columns, BigInteger rows) = QuantityValue.IsNegative(horizontal ? across : up) ? (-dx, -dy) : (dx, dy);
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

    internal static Fin<Seq<LineFamily>> Measured(
        (UnitsNet.Length Width, UnitsNet.Length Height) tile, Seq<((UnitsNet.Length X, UnitsNet.Length Y) From, (UnitsNet.Length X, UnitsNet.Length Y) To)> lines, UnitsNet.Length tolerance, int maxTiles) {
        double slack = tolerance.Millimeters.ToDouble();
        Seq<((UnitsNet.Length X, UnitsNet.Length Y) Corner, Complex Along, double Period)> ways = toSeq(
            from rows in Enumerable.Range(0, maxTiles + 1)
            from columns in Enumerable.Range(-maxTiles, 2 * maxTiles + 1)
            where (rows > 0 || columns > 0) && Euclid.GreatestCommonDivisor(columns, rows) is 1
            let corner = (X: tile.Width * columns, Y: tile.Height * rows)
            let way = SheetBounds.Millimeters(corner)
            let period = Complex.Abs(way)
            select (corner, way / period, period)).Strict();
        return lines.Map(static line => (From: SheetBounds.Millimeters(line.From), To: SheetBounds.Millimeters(line.To))).Filter(line => Complex.Abs(line.To - line.From) > slack)
            .Traverse(Placed).As().Map(placed => toSeq(
                from line in placed
                group line by line.Way into alike
                let way = ways[alike.Key]
                let family = Repeated(tile, ((UnitsNet.Length.Zero, UnitsNet.Length.Zero), way.Corner))
                let step = SheetBounds.Millimeters(family.Step)
                from course in alike.Select(line => Projected(line.From, line.To, step, way.Period)).OrderBy(static line => line.Across)
                    .Segment((next, before, _) => !(next.Across - before.Across <= slack))
                select Coursed(family, way.Along, way.Period, toSeq(course))).Strict());

        Fin<(int Way, Complex From, Complex To)> Placed((Complex From, Complex To) line) {
            Complex delta = line.To - line.From;
            (int index, double error) = ways.AsEnumerable().Select((way, index) => (index, Error: double.Abs((Complex.Conjugate(way.Along) * delta).Imaginary))).MinBy(static row => row.Error);
            Complex turn = Complex.Conjugate(ways[index].Along);
            return Fault.Unless(error <= slack, DraftingReason.Range, line).Map(_ => (index, turn * line.From, turn * line.To));
        }

        (double Across, double From, double To) Projected(Complex from, Complex to, Complex step, double period) {
            double across = (from + to).Imaginary / 2d;
            double course = double.Floor((across + slack) / step.Imaginary);
            double start = double.Min(from.Real, to.Real) - course * step.Real;
            double turned = start - double.Floor((start + slack) / period) * period;
            return (across - course * step.Imaginary, turned, turned + double.Abs((to - from).Real));
        }

        LineFamily Coursed(LineFamily family, Complex along, double period, Seq<(double Across, double From, double To)> course) {
            Seq<(double From, double To)> touching = toSeq(course.OrderBy(static line => line.From).Select(static line => (line.From, line.To))
                .Scan((last, line) => line.From <= last.To + slack ? (last.From, double.Max(last.To, line.To)) : line)
                .GroupAdjacent(static line => line.From, static (_, group) => group[^1])).Strict();
            double overlap = touching[^1].To - period;
            int covered = touching.Init.TakeWhile(run => run.From <= overlap + slack).Count();
            Seq<(double From, double To)> runs = covered is 0 ? touching
                : (touching[^1].From - period, double.Max(touching[covered - 1].To, overlap)).Cons(touching.Init.Skip(covered)).Strict();
            Seq<double> dashes = runs.Zip(runs.Tail.Add((runs[0].From + period, 0d)), static (run, next) => Seq(run.To - run.From, run.To - next.From)).Flatten().Strict();
            Complex origin = new Complex(runs[0].From, course.Sum(static line => line.Across * (line.To - line.From)) / course.Sum(static line => line.To - line.From)) * along;
            return family with {
                Origin = SheetBounds.OnPaper(origin),
                Dashes = dashes.Exists(dash => dash < -slack) ? dashes.Map(static dash => UnitsNet.Length.FromMillimeters(dash)).Strict() : [],
            };
        }
    }
}

public closed record HatchFill {
    public sealed record Tinted : HatchFill {
        public static readonly Tinted Solid = new(Ratio.FromPercent(100));

        public Ratio Screening { get; }

        internal Tinted(Ratio screening) => Screening = screening;

        [MethodShape]
        public static Fin<Tinted> Validated(Ratio screening)
            => Fault.Unless(screening > Ratio.Zero && screening <= Solid.Screening, DraftingReason.Range, screening).Map(_ => new Tinted(screening));
    }

    public sealed record Lined : HatchFill {
        public Seq<LineFamily> Families { get; }
        public UnitsNet.Length Pitch { get; }
        public bool TrueSize { get; }
        public Option<LineWidth> Pen { get; }

        internal Lined(Seq<LineFamily> families, UnitsNet.Length pitch, bool trueSize = false, Option<LineWidth> pen = default)
            => (Families, Pitch, TrueSize, Pen) = (families, pitch, trueSize, pen);

        [MethodShape]
        public static Fin<Lined> Validated(Seq<LineFamily> families, UnitsNet.Length pitch, bool trueSize = false, Option<LineWidth> pen = default)
            => (Fault.Unless(!families.IsEmpty, DraftingReason.Empty, nameof(Families)),
                Fault.Unless(SheetBounds.Positive(pitch), DraftingReason.Range, pitch),
                SheetBounds.Dimensions(families.Map(static family => family.Step.Across), SheetBounds.Positive))
                .Apply((_, _, _) => new Lined(families.Strict(), pitch, trueSize, pen)).As();

        public static Fin<Lined> Parallel(Angle angle, UnitsNet.Length spacing, bool trueSize = false, params Seq<UnitsNet.Length> dashes)
            => Fault.Unless(SheetBounds.Positive(spacing), DraftingReason.Range, spacing)
                .Map(_ => Ruled(angle, spacing, [(UnitsNet.Length.Zero, dashes)], trueSize: trueSize));

        public static Fin<Lined> Repeating(
            (UnitsNet.Length Width, UnitsNet.Length Height) tile, UnitsNet.Length pitch,
            Seq<((UnitsNet.Length X, UnitsNet.Length Y) From, (UnitsNet.Length X, UnitsNet.Length Y) To)> lines, bool trueSize = false, Option<LineWidth> pen = default,
            Option<UnitsNet.Length> tolerance = default, int maxTiles = 4)
            => from tiled in Fault.Unless(SheetBounds.Positive(tile.Width) && SheetBounds.Positive(tile.Height)
                   && tolerance.ForAll(slack => SheetBounds.Positive(slack) && maxTiles is > 0 and <= int.MaxValue / 2), DraftingReason.Range, (tile, tolerance, maxTiles))
               from families in tolerance.Match(Some: slack => LineFamily.Measured(tile, lines, slack, maxTiles), None: () => lines.Map(line => LineFamily.Repeated(tile, line)).Strict())
               from lined in Validated(families, pitch, trueSize, pen)
               select lined;

        public static Fin<Lined> Coursed(
            UnitsNet.Length height, UnitsNet.Length joint, Seq<(UnitsNet.Length Offset, Seq<UnitsNet.Length> Units)> courses,
            bool trueSize = true, Option<LineWidth> pen = default) {
            Seq<UnitsNet.Length> units = courses.Bind(static course => course.Units).Strict();
            Seq<Seq<UnitsNet.Length>> ends = courses.Map(course => course.Units.Scan(UnitsNet.Length.Zero, (at, unit) => at + unit + joint).Strict()).Strict();
            Seq<UnitsNet.Length> runs = ends.Map(static course => course[^1]).Distinct().Strict();
            return (Fault.Unless(SheetBounds.Positive(height) && SheetBounds.Measured(joint) && units.ForAll(SheetBounds.Positive), DraftingReason.Range, (height, joint, units)),
                    Fault.Unless(!courses.IsEmpty && courses.ForAll(static course => !course.Units.IsEmpty), DraftingReason.Empty, nameof(courses)),
                    Fault.Unless(runs.Count <= 1, DraftingReason.Uneven, runs))
                .Apply((_, _, _) => {
                    UnitsNet.Length rise = height + joint;
                    (UnitsNet.Length Width, UnitsNet.Length Height) tile = (runs[0], rise * courses.Count);
                    UnitsNet.Length zero = UnitsNet.Length.Zero;
                    LineFamily bed = LineFamily.Repeated(tile, ((zero, zero), (tile.Width, zero)));
                    LineFamily upright = LineFamily.Repeated(tile, ((zero, zero), (zero, height)));
                    (Seq<UnitsNet.Length> faces, UnitsNet.Length pitch) = joint > zero ? (Seq(-joint, zero), UnitMath.Min(height, joint)) : (Seq(zero), height);
                    return new Lined(
                        ends.Map((course, index) => faces.Bind(face =>
                            (bed with { Origin = (zero, rise * (index + 1) + face) }).Cons(course.Tail.Map(at =>
                                upright with { Origin = (courses[index].Offset + at + face, rise * index) })))).Flatten().Strict(),
                        units.Min(pitch), trueSize, pen);
                }).As();
        }

        public Fin<Lined> Combine(Lined other)
            => TrueSize == other.TrueSize && (Pen.IsNone || other.Pen.IsNone || Pen == other.Pen)
                ? new Lined(Families + other.Families, UnitMath.Min(Pitch, other.Pitch), TrueSize, Pen || other.Pen)
                : Fault.Of(DraftingReason.Incompatible, (TrueSize, Pen, other.TrueSize, other.Pen));

        internal static Lined Ruled(Angle angle, UnitsNet.Length repeat, Seq<(UnitsNet.Length Offset, Seq<UnitsNet.Length> Dashes)> lines, Option<LineWidth> pen = default, bool trueSize = false) {
            (double sine, double cosine) = double.SinCos(angle.Radians.ToDouble());
            Seq<UnitsNet.Length> offsets = lines.Map(static line => line.Offset).Strict();
            return new(
                lines.Map(line => new LineFamily(angle, (line.Offset * -sine, line.Offset * cosine), (UnitsNet.Length.Zero, repeat), line.Dashes)).Strict(),
                offsets.Zip(offsets.Tail.Add(offsets[0] + repeat), static (left, right) => right - left).Min(repeat), trueSize, pen);
        }

        public override bool Legible(DrawingScale scale, LineWidth pen)
            => TrueSize ? scale.ToPaper(Pitch) >= pen.MinimumGap : Pen.IsSome || Pitch >= pen.MinimumGap;

        public override HatchFill At(DrawingScale scale, LineWidth pen)
            => TrueSize
                ? Sized(scale.ToPaper, pen)
                : Pen.Map(drawn => UnitMath.Max(Pitch * (pen.Width / drawn.Width), pen.MinimumGap) / Pitch)
                    .Match(Some: ratio => Sized(length => length * ratio, pen), None: () => new Lined(Families, Pitch, pen: pen));

        private Lined Sized(Func<UnitsNet.Length, UnitsNet.Length> size, LineWidth pen) => new(Families.Map(family => family.Sized(size)).Strict(), size(Pitch), pen: pen);
    }

    public sealed record Spanning : HatchFill {
        public static readonly Spanning Quilt = new(
            [toSeq(Generate.LinearSpacedMap(33, 0d, 1d, static at => (
                Along: 0.5d * at + 0.08d * double.SinPi(4d * at),
                Across: 0.5d - 0.5d * double.CosPi(2d * at)))).Strict()],
            repeat: 0.5d);

        public Seq<Seq<(double Along, double Across)>> Figures { get; }
        public Option<double> Repeat { get; }

        internal Spanning(Seq<Seq<(double Along, double Across)>> figures, Option<double> repeat = default) => (Figures, Repeat) = (figures, repeat);

        [MethodShape]
        public static Fin<Spanning> Validated(Seq<Seq<(double Along, double Across)>> figures, Option<double> repeat = default)
            => (Fault.Unless(!figures.IsEmpty && figures.ForAll(static figure => figure.Count > 1), DraftingReason.Empty, nameof(Figures)),
                Fault.Unless(figures.ForAll(static figure => figure.ForAll(static at => double.IsFinite(at.Along) && double.IsFinite(at.Across)))
                    && repeat.ForAll(static length => length is > 0d and < double.PositiveInfinity), DraftingReason.Range, repeat))
                .Apply((_, _) => new Spanning(figures.Strict(), repeat)).As();
    }

    public virtual bool Legible(DrawingScale scale, LineWidth pen) => true;
    public virtual HatchFill At(DrawingScale scale, LineWidth pen) => this;

    public Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> Lines(params Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> outlines) {
        Seq<(Complex From, Complex To)> sides = outlines.Bind(SheetBounds.Sides).Strict();
        Seq<Seq<Complex>> lines = this switch {
            _ when sides.IsEmpty => [],
            Tinted => [],
            Lined { Families: var families } => families.Bind(family => Hatched(family, sides)),
            Spanning spanning => Stretched(spanning, sides),
        };
        return lines.Map(static line => line.Map(SheetBounds.OnPaper).Strict()).Strict();
    }

    private static Seq<Seq<Complex>> Hatched(LineFamily family, Seq<(Complex From, Complex To)> sides) {
        Complex step = SheetBounds.Millimeters(family.Step);
        Seq<double> dashes = family.Dashes.Map(static dash => dash.Millimeters.ToDouble()).Strict();
        Seq<double> starts = dashes.Scan(0d, static (at, dash) => at + double.Abs(dash)).Strict();
        Seq<(double Start, double Length)> marks = starts.Zip(dashes).Filter(static mark => mark.Second >= 0d).Strict();
        double period = starts[^1];
        return Kept(sides, SheetBounds.Millimeters(family.Origin), Complex.FromPolarCoordinates(1d, family.Angle.Radians.ToDouble()), (least, most) =>
            Whole(least.Imaginary / step.Imaginary, most.Imaginary / step.Imaginary).Bind(row => period is 0d
                ? [[new Complex(least.Real, row * step.Imaginary), new Complex(most.Real, row * step.Imaginary)]]
                : Whole((least.Real - row * step.Real) / period - 1d, (most.Real - row * step.Real) / period).Map(cycle => row * step + cycle * period)
                    .Bind(origin => marks.Map(mark => Seq(origin + mark.Start, origin + mark.Start + mark.Length)))));
    }

    private static Seq<Seq<Complex>> Stretched(Spanning fill, Seq<(Complex From, Complex To)> sides) {
        (Complex from, Complex to) = sides.MaxBy(static side => Complex.Abs(side.To - side.From));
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
        return drawn(least, most).Bind(line => toSeq(line.Zip(line.Tail).Bind(leg => Pieces(leg.First, leg.Second))
                .Segment(static (next, before, _) => before.To != next.From))
            .Map(run => run[0].From.Cons(toSeq(run).Map(static piece => piece.To)).Map(at => at * turn + origin)));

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
