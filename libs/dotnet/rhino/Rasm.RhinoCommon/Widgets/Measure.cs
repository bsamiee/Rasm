using System.Collections.Generic;
using Rasm.RhinoCommon.UI.Numeric;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record ValueFormat {
    public sealed record Length : ValueFormat {
        public int Dimension { get; init; } = 1;
    }

    public sealed record Angle(DimensionStyle.AngleDisplayFormat Display) : ValueFormat;

    public sealed record Number : ValueFormat {
        public double Factor { get; init; } = 1d;
        public Option<string> Suffix { get; init; }
    }

    public sealed record Split(params Seq<(double Radix, string Separator, int Padding)> Pieces) : ValueFormat;

    public sealed record Item(Seq<string> Labels) : ValueFormat;
}

public sealed record MeasureComponent(NumberRange Range, ValueFormat Format) {
    public Option<Interval> Soft { get; init; }
    public bool Adaptive { get; init; }

    public Interval Visible => Soft.IfNone(new Interval(Range.Low, Range.High));

    private (double Factor, Option<string> Suffix) Unit
        => Format.SwitchPartially<(double Factor, Option<string> Suffix)>(
            @default: static _ => (1d, None),
            angle: static held => held.Display switch {
                DimensionStyle.AngleDisplayFormat.Radians => (1d, None),
                DimensionStyle.AngleDisplayFormat.Grads => (double.RadiansToDegrees(1d) * 10d / 9d, "g"),
                DimensionStyle.AngleDisplayFormat.DecimalDegrees or DimensionStyle.AngleDisplayFormat.DegMinSec => (double.RadiansToDegrees(1d), "°"),
            },
            number: static held => (held.Factor, held.Suffix));

    public NumberRange Displayed
        => Range with {
            Low = Shown(Range.Low),
            High = Shown(Range.High),
            Step = Range.Step.Map(Shown),
            Origin = Range.Origin.Map(Shown),
            Rest = Range.Rest.Map(Shown),
            Suffix = Unit.Suffix | Range.Suffix,
        };

    public double Shown(double value) => double.Clamp(value * Unit.Factor, double.MinValue, double.MaxValue);

    public double Held(double shown) => shown / Unit.Factor;

    internal Scalar Fraction(Scalar value, Interval across)
        => Range.Scale == NumberScale.Logarithmic ? (value / across.T0).Logarithm(across.T1 / across.T0) : (value - across.T0) / across.Length;
}

public abstract record Measure(Seq<MeasureComponent> Components) {

    // --- [NUMBERS]

    public static Measure<double> Number(NumberRange range, ValueFormat format)
        => new([new MeasureComponent(range, format)], static values => values[0], static (value, values) => values[0] = value);

    public static Measure<double> Length(NumberRange range) => Number(range, new ValueFormat.Length());

    public static Measure<double> Angle(NumberRange range, DimensionStyle.AngleDisplayFormat display) => Number(range, new ValueFormat.Angle(display));

    public static Measure<int> Count(NumberRange range)
        => Number(range with { Step = range.Step | Some(1d), Decimals = Some(0) }, new ValueFormat.Number()).Map(static value => (int)Math.Round(value, MidpointRounding.ToEven), static count => count);

    // --- [CHOICES]

    public static Measure<T> Choice<T>(Seq<T> items, Func<T, string> label) where T : notnull
        => Number(new NumberRange(0d, items.Count - 1d) { Step = 1d, Decimals = 0 }, new ValueFormat.Item(items.Map(label).Strict()))
            .Map(value => items[(int)Math.Round(value, MidpointRounding.ToEven)], item => items.AsSpan().IndexOf(item, EqualityComparer<T>.Default));

    public static Measure<bool> Flag(string off, string on) => Choice([false, true], held => held ? on : off);

    // --- [SPACES]

    private static readonly MeasureComponent s_coordinate = new(new NumberRange(double.MinValue, double.MaxValue), new ValueFormat.Length());

    public static Measure<Interval> Interval(NumberRange range)
        => Length(range).Zip(Length(range)).Map(static pair => new Interval(pair.First, pair.Second), static interval => (interval.T0, interval.T1));

    public static Measure<Point3d> Point { get; } =
        new([s_coordinate, s_coordinate, s_coordinate],
            static values => new Point3d(values[0], values[1], values[2]),
            static (at, values) => (values[0], values[1], values[2]) = (at.X, at.Y, at.Z));

    public static Measure<Vector3d> Vector { get; } = Point.Map(static at => new Vector3d(at), static along => new Point3d(along));

    public static Measure<Plane> Frame { get; } =
        Point.Zip(Vector).Zip(Vector).Map(static held => new Plane(held.First.First, held.First.Second, held.Second), static plane => ((plane.Origin, plane.XAxis), plane.YAxis));

    // --- [COLORS]

    private static readonly MeasureComponent s_fraction = new(new NumberRange(0d, 1d), new ValueFormat.Number { Factor = 100d, Suffix = "%" });

    public static Measure<Unicolour> Color { get; } =
        new([new MeasureComponent(new NumberRange(0d, Math.Tau), new ValueFormat.Angle(DimensionStyle.AngleDisplayFormat.DecimalDegrees)), s_fraction, s_fraction, s_fraction],
            static values => new Unicolour(ColourSpace.Hsb, double.RadiansToDegrees(values[0]), values[1], values[2], values[3]),
            static (color, values) => (values[0], values[1], values[2], values[3]) = (double.DegreesToRadians(color.Hsb.H), color.Hsb.S, color.Hsb.B, color.Alpha.A));
}

public sealed record Measure<T>(Seq<MeasureComponent> Components, Func<ReadOnlySpan<double>, T> Read, Action<T, Span<double>> Write) : Measure(Components) {
    public Measure<TResult> Map<TResult>(Func<T, TResult> to, Func<TResult, T> from)
        => new(Components, values => to(Read(values)), (value, values) => Write(from(value), values));

    public Measure<(T First, TOther Second)> Zip<TOther>(Measure<TOther> other)
        => new(Components + other.Components,
            values => (Read(values[..Components.Count]), other.Read(values[Components.Count..])),
            (pair, values) => {
                Write(pair.First, values[..Components.Count]);
                other.Write(pair.Second, values[Components.Count..]);
            });

    public Measure<T> Each(Func<MeasureComponent, MeasureComponent> change) => this with { Components = Components.Map(change).Strict() };
}
