using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using System.Numerics;
using MathNet.Numerics;
using UnitsNet;

namespace Rasm.Drafting.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public enum HatchSpace {
    Paper,
    Model,
}

public sealed record LineFamily(
    Angle Angle, (UnitsNet.Length X, UnitsNet.Length Y) Origin, (UnitsNet.Length Along, UnitsNet.Length Across) Step, params Seq<UnitsNet.Length> Dashes) {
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
        internal Lined(Seq<LineFamily> families, UnitsNet.Length pitch, HatchSpace space = HatchSpace.Paper, Option<LineWidth> pen = default)
            => (Families, Pitch, Space, Pen) = (families, pitch, space, pen);

        public Seq<LineFamily> Families { get; }
        public UnitsNet.Length Pitch { get; }
        public HatchSpace Space { get; }
        public Option<LineWidth> Pen { get; }

        [MethodShape]
        public static Fin<Lined> Validated(Seq<LineFamily> families, UnitsNet.Length pitch, HatchSpace space = HatchSpace.Paper, Option<LineWidth> pen = default)
            => (Fault.Unless(!families.IsEmpty, DraftingReason.Empty, nameof(Families)),
                Fault.Unless(SheetBounds.Positive(pitch), DraftingReason.Range, pitch),
                families.Map(static (family, index) => Fault.Unless(SheetBounds.Positive(family.Step.Across), DraftingReason.Range, family.Step.Across, index))
                    .Traverse(static held => held).As())
                .Apply((_, _, _) => new Lined(families.Strict(), pitch, space, pen)).As();

        public static Fin<Lined> Parallel(Angle angle, UnitsNet.Length spacing, HatchSpace space = HatchSpace.Paper, params Seq<UnitsNet.Length> dashes)
            => Fault.Unless(SheetBounds.Positive(spacing), DraftingReason.Range, spacing)
                .Map(_ => new Lined(Ruled(angle, spacing, [(UnitsNet.Length.Zero, dashes)]).Families, spacing, space));

        public static Fin<Lined> Repeating(
            (UnitsNet.Length Width, UnitsNet.Length Height) tile, UnitsNet.Length pitch,
            Seq<((UnitsNet.Length X, UnitsNet.Length Y) From, (UnitsNet.Length X, UnitsNet.Length Y) To)> lines, HatchSpace space = HatchSpace.Paper, Option<LineWidth> pen = default)
            => Fault.Unless(SheetBounds.Positive(tile.Width) && SheetBounds.Positive(tile.Height), DraftingReason.Range, tile)
                .Bind(_ => Validated(lines.Map(line => LineFamily.Repeated(tile, line)).Strict(), pitch, space, pen));

        public static Fin<Lined> Coursed(
            UnitsNet.Length height, UnitsNet.Length joint, Seq<(UnitsNet.Length Offset, Seq<UnitsNet.Length> Units)> courses,
            HatchSpace space = HatchSpace.Model, Option<LineWidth> pen = default) {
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
                        units.Fold(joint > UnitsNet.Length.Zero ? UnitMath.Min(height, joint) : height, static (least, unit) => UnitMath.Min(least, unit)), space, pen);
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

        public Lined Combine(Lined other) => new(Families + other.Families, UnitMath.Min(Pitch, other.Pitch), Space, Pen);

        internal Lined Resolved(DrawingScale scale, LineWidth pen)
            => Space switch {
                HatchSpace.Model => Sized(scale.ToPaper),
                HatchSpace.Paper => Pen.Map(drawn => UnitMath.Max(Pitch * (pen.Width / drawn.Width), pen.MinimumGap) / Pitch)
                    .Map(ratio => Sized(length => length * ratio)).IfNone(this),
            };

        private Lined Sized(Func<UnitsNet.Length, UnitsNet.Length> size) => new(Families.Map(family => family.Sized(size)).Strict(), size(Pitch));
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
}
