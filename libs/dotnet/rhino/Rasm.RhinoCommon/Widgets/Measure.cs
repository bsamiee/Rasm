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

    public sealed record Split(params Seq<SplitPiece> Pieces) : ValueFormat;

    public sealed record Item(Seq<string> Labels) : ValueFormat;

    internal Option<DimensionStyle.AngleDisplayFormat> Turned => SwitchPartially(@default: static _ => None, angle: static held => Some(held.Display));
}

public sealed record SplitPiece {
    public SplitPiece(double radix, string separator) => (Radix, Separator) = (radix, separator);

    public double Radix { get; init => field = Fault.Unless(double.IsFinite(value) && value > 0d, RhinoReason.OutOfRange, value).Map(_ => value).ThrowIfFail(); }

    public string Separator { get; init; }

    public Option<int> Digits {
        get;
        init => field = value.Traverse(static digits => Fault.Unless(digits >= 0, RhinoReason.OutOfRange, digits).Map(_ => digits)).As().ThrowIfFail();
    }

    internal int Padding => Digits.IfNone(() => int.Max(0, (int)Math.Ceiling(Math.Log10(Radix))));
}

public sealed record MeasureComponent(NumberRange Range, ValueFormat Format) {
    public NumberRange Range { get; } = Range;

    public Option<Interval> Soft {
        get;
        init => field = value.Traverse(soft => Fault.Unless(soft.IsValid && Range.Low <= soft.T0 && soft.T0 <= soft.T1 && soft.T1 <= Range.High, RhinoReason.OutOfRange, soft).Map(_ => soft)).As().ThrowIfFail();
    }

    public bool Adaptive { get; init; }

    public Interval Visible => Soft.IfNone(new Interval(Range.Low, Range.High));

    private (double Factor, Option<string> Suffix) Unit
        => Format.SwitchPartially(
            @default: static _ => (1d, None),
            angle: static held => held.Display switch {
                DimensionStyle.AngleDisplayFormat.Radians => (1d, None),
                DimensionStyle.AngleDisplayFormat.Grads => (double.RadiansToDegrees(1d) * 10d / 9d, "g"),
                DimensionStyle.AngleDisplayFormat.DecimalDegrees or DimensionStyle.AngleDisplayFormat.DegMinSec => (double.RadiansToDegrees(1d), "°"),
            },
            number: static held => (held.Factor, held.Suffix));

    public NumberRange Displayed {
        get {
            (double factor, Option<string> suffix) = Unit;
            return Range.Within(Scaled(Range.Low, factor), Scaled(Range.High, factor)) with {
                Step = Range.Step.Map(step => Scaled(step, factor)),
                Origin = Range.Origin.Map(origin => Scaled(origin, factor)),
                Rest = Range.Rest.Map(rest => Scaled(rest, factor)),
                Suffix = suffix | Range.Suffix,
            };
        }
    }

    private static double Scaled(double value, double factor) => double.Clamp(value * factor, double.MinValue, double.MaxValue);

    public double Shown(double value) => Scaled(value, Unit.Factor);

    public double Held(double shown) => shown / Unit.Factor;

    internal bool Discrete => Format.SwitchPartially(Range, @default: static (range, _) => range.Decimals == Some(0), item: static (_, _) => true);

    internal Seq<(double Value, Readout Label)> Choices
        => Format.SwitchPartially(
            this,
            @default: static (component, _) => component.Range.Stops.Map(value => (value, new Readout(new ReadoutRun.Value(value, component.Format)))).Strict(),
            item: static (_, held) => held.Labels.Map(static (label, index) => ((double)index, (Readout)label)).Strict());

    internal Scalar Fraction(Scalar value, Interval across)
        => across.IsSingleton ? 0d
        : Range.Scale == NumberScale.Logarithmic ? (value / across.T0).Logarithm(across.T1 / across.T0) : double.IsFinite(across.Length) ? (value - across.T0) / across.Length
        : (value * 0.5d - across.T0 * 0.5d) / (across.T1 * 0.5d - across.T0 * 0.5d);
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
        => new([new MeasureComponent(new NumberRange(0d, double.Max(0d, items.Count - 1d)) { Step = 1d, Decimals = 0 }, new ValueFormat.Item(items.Map(label).Strict()))],
            values => Chosen(items, (int)Math.Round(values[0], MidpointRounding.ToEven)),
            (item, values) => values[0] = Conversions.Unset(Conversions.Present(items.AsSpan().IndexOf(item, EqualityComparer<T>.Default)).Map(static index => (double)index)));

    private static Fin<T> Chosen<T>(Seq<T> items, int index) => Conversions.Within(index, items.Count).Map(_ => items[index]);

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

public sealed record Measure<T>(Seq<MeasureComponent> Components, Func<ReadOnlySpan<double>, Fin<T>> Read, Action<T, Span<double>> Write) : Measure(Components) {
    public Measure<TResult> Map<TResult>(Func<T, TResult> to, Func<TResult, T> from)
        => new(Components, values => Read(values).Map(to), (value, values) => Write(from(value), values));

    public Measure<(T First, TOther Second)> Zip<TOther>(Measure<TOther> other)
        => new(Components + other.Components,
            values => (Read(values[..Components.Count]), other.Read(values[Components.Count..])).Apply(static (first, second) => (first, second)).As(),
            (pair, values) => {
                Write(pair.First, values[..Components.Count]);
                other.Write(pair.Second, values[Components.Count..]);
            });

    public Measure<T> Each(Func<MeasureComponent, MeasureComponent> change) => this with { Components = Components.Map(change).Strict() };
}
