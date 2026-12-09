using Rasm.Rhino.UI.Numeric;
using Rhino;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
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

    public (NumberRange Range, Func<double, double> Shown, Func<double, double> Held) Displayed =>
        Format.Switch(
            Range,
            length: static (range, _) => Scaled(range, 1d, None),
            angle: static (range, held) => held.Display switch {
                DimensionStyle.AngleDisplayFormat.Radians => Scaled(range, 1d, None),
                DimensionStyle.AngleDisplayFormat.Grads => Scaled(range, RhinoMath.ToDegrees(1d) * 10d / 9d, "g"),
                DimensionStyle.AngleDisplayFormat.DecimalDegrees or DimensionStyle.AngleDisplayFormat.DegMinSec => Scaled(range, RhinoMath.ToDegrees(1d), "°"),
            },
            number: static (range, held) => Scaled(range, held.Factor, held.Suffix),
            split: static (range, _) => Scaled(range, 1d, None),
            item: static (range, _) => Scaled(range, 1d, None));

    private static (NumberRange Range, Func<double, double> Shown, Func<double, double> Held) Scaled(NumberRange range, double factor, Option<string> suffix) =>
        (range with {
            Low = Times(range.Low, factor),
            High = Times(range.High, factor),
            Step = range.Step.Map(step => Times(step, factor)),
            Origin = range.Origin.Map(origin => Times(origin, factor)),
            Rest = range.Rest.Map(rest => Times(rest, factor)),
            Suffix = suffix | range.Suffix,
        },
            value => Times(value, factor),
            value => value / factor);

    private static double Times(double value, double factor) => double.Clamp(value * factor, double.MinValue, double.MaxValue);
}

public abstract record Measure(Seq<MeasureComponent> Components);

public sealed record Measure<T>(Seq<MeasureComponent> Components, Func<ReadOnlySpan<double>, T> Read, Action<T, Span<double>> Write) : Measure(Components) {
    public Measure<TResult> Map<TResult>(Func<T, TResult> to, Func<TResult, T> from) =>
        new(Components, values => to(Read(values)), (value, values) => Write(from(value), values));

    public Measure<(T First, TOther Second)> Zip<TOther>(Measure<TOther> other) =>
        new(Components + other.Components,
            values => (Read(values[..Components.Count]), other.Read(values[Components.Count..])),
            (pair, values) => {
                Write(pair.First, values[..Components.Count]);
                other.Write(pair.Second, values[Components.Count..]);
            });

    public Measure<T> Each(Func<MeasureComponent, MeasureComponent> change) => this with { Components = Components.Map(change) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Measures {

    // --- [RANGES]

    private static readonly NumberRange s_everywhere = new(double.MinValue, double.MaxValue);
    private static readonly NumberRange s_unit = new(0d, 1d);
    private static readonly ValueFormat s_percent = new ValueFormat.Number { Factor = 100d, Suffix = "%" };

    // --- [NUMBERS]

    public static Measure<double> Number(NumberRange range, ValueFormat format) =>
        new([new MeasureComponent(range, format)], static values => values[0], static (value, values) => values[0] = value);

    public static Measure<double> Length(NumberRange range) => Number(range, new ValueFormat.Length());

    public static Measure<double> Angle(NumberRange range, DimensionStyle.AngleDisplayFormat display) => Number(range, new ValueFormat.Angle(display));

    public static Measure<int> Count(NumberRange range) =>
        Number(range with { Step = range.Step | Some(1d), Decimals = Some(0) }, new ValueFormat.Number()).Map(static value => (int)Math.Round(value, MidpointRounding.ToEven), static count => count);

    // --- [CHOICES]

    public static Measure<T> Choice<T>(Seq<T> items, Func<T, string> label) where T : notnull =>
        Number(new NumberRange(0d, items.Count - 1d) { Step = 1d, Decimals = 0 }, new ValueFormat.Item(items.Map(label)))
            .Map(value => items[(int)Math.Round(value, MidpointRounding.ToEven)], item => items.TakeWhile(held => !held.Equals(item)).Count);

    public static Measure<bool> Flag(string off, string on) => Choice([false, true], held => held ? on : off);

    // --- [SPACES]

    public static Measure<Interval> Interval(NumberRange range) =>
        Length(range).Zip(Length(range)).Map(static pair => new Interval(pair.First, pair.Second), static interval => (interval.T0, interval.T1));

    public static Measure<Point3d> Point { get; } =
        Length(s_everywhere).Zip(Length(s_everywhere)).Zip(Length(s_everywhere))
            .Map(static held => new Point3d(held.First.First, held.First.Second, held.Second), static at => ((at.X, at.Y), at.Z));

    public static Measure<Vector3d> Vector { get; } = Point.Map(static at => (Vector3d)at, static along => (Point3d)along);

    public static Measure<Plane> Frame { get; } =
        Point.Zip(Vector).Zip(Vector).Map(static held => new Plane(held.First.First, held.First.Second, held.Second), static plane => ((plane.Origin, plane.XAxis), plane.YAxis));

    // --- [COLORS]

    public static Measure<Unicolour> Color { get; } =
        Angle(new NumberRange(0d, Math.Tau), DimensionStyle.AngleDisplayFormat.DecimalDegrees).Zip(Number(s_unit, s_percent)).Zip(Number(s_unit, s_percent)).Zip(Number(s_unit, s_percent))
            .Map(static held => new Unicolour(ColourSpace.Hsb, double.RadiansToDegrees(held.First.First.First), held.First.First.Second, held.First.Second, held.Second),
                static color => (((double.DegreesToRadians(color.Hsb.H), color.Hsb.S), color.Hsb.B), color.Alpha.A));
}
