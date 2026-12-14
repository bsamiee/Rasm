using System.Collections.Generic;
using Rasm.RhinoCommon.UI.Numeric;
using Rhino;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets;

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

    private (double Factor, Option<string> Suffix) Unit
        => Format.Switch(
            length: static _ => (1d, None),
            angle: static held => held.Display switch {
                DimensionStyle.AngleDisplayFormat.Radians => (1d, None),
                DimensionStyle.AngleDisplayFormat.Grads => (RhinoMath.ToDegrees(1d) * 10d / 9d, "g"),
                DimensionStyle.AngleDisplayFormat.DecimalDegrees or DimensionStyle.AngleDisplayFormat.DegMinSec => (RhinoMath.ToDegrees(1d), "°"),
            },
            number: static held => (held.Factor, held.Suffix),
            split: static _ => (1d, None),
            item: static _ => (1d, None));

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
}

public abstract record Measure(Seq<MeasureComponent> Components) {

    // --- [RANGES]

    private static readonly NumberRange s_everywhere = new(double.MinValue, double.MaxValue);
    private static readonly NumberRange s_unit = new(0d, 1d);
    private static readonly ValueFormat s_percent = new ValueFormat.Number { Factor = 100d, Suffix = "%" };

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

    private static readonly MeasureComponent s_coordinate = new(s_everywhere, new ValueFormat.Length());

    public static Measure<Interval> Interval(NumberRange range)
        => new(Length(range).Components + Length(range).Components,
            static values => new Interval(values[0], values[1]),
            static (interval, values) => (values[0], values[1]) = (interval.T0, interval.T1));

    public static Measure<Point3d> Point { get; } =
        new([s_coordinate, s_coordinate, s_coordinate],
            static values => new Point3d(values[0], values[1], values[2]),
            static (at, values) => (values[0], values[1], values[2]) = (at.X, at.Y, at.Z));

    public static Measure<Vector3d> Vector { get; } =
        new(Point.Components,
            static values => new Vector3d(values[0], values[1], values[2]),
            static (along, values) => (values[0], values[1], values[2]) = (along.X, along.Y, along.Z));

    public static Measure<Plane> Frame { get; } =
        new(Point.Components + Vector.Components + Vector.Components,
            static values => new Plane(Point.Read(values), Vector.Read(values[3..]), Vector.Read(values[6..])),
            static (plane, values) => {
                Point.Write(plane.Origin, values);
                Vector.Write(plane.XAxis, values[3..]);
                Vector.Write(plane.YAxis, values[6..]);
            });

    // --- [COLORS]

    private static readonly MeasureComponent s_fraction = new(s_unit, s_percent);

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
