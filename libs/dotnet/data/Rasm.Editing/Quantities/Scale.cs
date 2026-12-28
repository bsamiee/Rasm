using System.ComponentModel;
using MathNet.Numerics;
using Rasm.Editing.Values;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Editing.Quantities;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct Limit(double At, Option<Error> Refusal = default) {
    [Description("Whether the limit itself is refused, as 0 is for a width that divides")]
    public bool Excluded { get; init; }

    public static Limit Of<TReason>(double at, TReason reason) where TReason : IFaultReason => new(at, Fault.Of(reason, subject: null));

    public static implicit operator Limit(double at) => new(at);

    public static implicit operator double(Limit limit) => limit.At;
}

public sealed record Detent(double At, string Name) {
    public Option<Key> Of { get; init; }

    public string Title => Name is [var first, .. var rest] ? $"{char.ToUpperInvariant(first)}{rest}" : Name;
}

public sealed record Scale(Notation Notation) {
    public static Scale Free { get; } = new(new Notation.Number());
    public static Scale Count { get; } = Free.Stepped(1d);
    public static Scale Percent { get; } = Of(RatioUnit.Percent, 1d).Within(0d, 1d);
    public static Scale Length { get; } = new(new Notation.Spatial());
    public static Scale Angle { get; } = new Scale(new Notation.Angle()).Stepped(1d);

    private static readonly Seq<Scale> s_presets = [Free, Count, Percent, Length, Angle];

    private Notation BaseNotation { get; init; } = Notation;
    private Option<double> CustomOrigin { get; init; }
    private double Rescaling { get; init; } = 1d;
    private Option<(Notation Notation, double Step)> Grid { get => field.Filter(_ => Step is not > 0d); init; }

    public Notation Notation {
        get => Grid.Match(
            Some: grid => grid.Notation.UnitInfo == BaseNotation.UnitInfo ? BaseNotation.Precise(grid.Step) : BaseNotation,
            None: () => BaseNotation.Stepped(Step));
        init => BaseNotation = value;
    }

    public Limit Low { get; init; } = double.NegativeInfinity;
    public Limit High { get; init; } = double.PositiveInfinity;
    public bool Signed { get; init; }
    public Option<(double Low, double High)> Usual { get; init; }
    public Option<double> Tolerance { get; init; }

    private Option<(double Low, double High)> Grasped { get; init; }

    public Option<double> Whole { get; init; }
    public Seq<Detent> Detents { get => field.Filter(mark => double.IsFinite(mark.At) && Passed(mark.At).IsNone); init; }

    public double Step { get; init; }

    public double Origin {
        get => CustomOrigin.IfNone(BaseNotation.ZeroBase * Rescaling);
        init => CustomOrigin = Some(value);
    }

    public ScaleCurve Curve { get; init; } = new ScaleCurve.Linear();

    public static Scale Of(Notation notation)
        => s_presets.Find(preset => preset.Notation == notation with { Stored = None }).Map(preset => notation.Stored.IsNone ? preset
            : new Scale(notation).Within(notation.Kept(preset.Low), notation.Kept(preset.High)) with { Step = notation.Kept(preset.Step) })
            .IfNone(() => new Scale(notation));

    public static Scale Storing(UnitKey unit) => Of(Notation.Storing(unit));

    public static Scale Of<TUnit>(TUnit unit, double step = 0d) where TUnit : struct, Enum
        => new Scale(Notation.Of(unit)).Stepped(step);

    public static Scale Of<TQuantity>(TQuantity low, TQuantity high, double step = 0d) where TQuantity : IQuantityOfType<TQuantity> {
        double first = Notation.BinaryValue(Notation.Converted(low.Value, TQuantity.Info[low.UnitKey]));
        double last = Notation.BinaryValue(Notation.Converted(high.Value, TQuantity.Info[high.UnitKey]));
        return new Scale(Notation.Of(low.UnitKey)).Within(double.Min(first, last), double.Max(first, last)).Stepped(step);
    }

    public Option<Scale> In(UnitKey unit) => BaseNotation.In(unit).Map(next => this with { Notation = next });

    public Scale Stepped(double step)
        => this with {
            Step = step > 0d && BaseNotation.Uniform && double.Abs(BaseNotation.DeltaToBase(step)) * Rescaling is > 0d and < double.PositiveInfinity and var based
                ? based : 0d,
            Grid = step is > 0d and < double.PositiveInfinity && !BaseNotation.Uniform ? Some((BaseNotation, step)) : None,
        };

    // --- [LIMITS]

    private Option<double> Turn => Curve is ScaleCurve.Periodic { Period: > 0d and < double.PositiveInfinity and var period } ? Some(period) : None;

    private double PeriodicStart => double.IsFinite(Low.At) ? Low.At : Origin;

    private (double Low, double High) Stated
        => Turn.Filter(_ => double.IsPositiveInfinity(High)).Map(period => (PeriodicStart, PeriodicStart + period)).IfNone((Signed ? -High.At : Low.At, High.At));

    public Scale Within(Limit low, Limit high) => this with { Low = low, High = high };

    public Scale Above(Limit low) => this with { Low = low };

    public Scale Below(Limit high) => this with { High = high };

    public Option<string> Extent(QuantityFormat format) {
        Seq<(string Name, Limit End)> ends = [("low", Low), ("high", High)];
        return ((double.IsFinite(Low), Low.Excluded), (double.IsFinite(High), High.Excluded)) switch {
            ((true, false), (true, false)) => Said("Extent.Between"),
            ((true, true), (true, false)) => Said("Extent.OverUpTo"),
            ((true, false), (true, true)) => Said("Extent.FromUnder"),
            ((true, true), (true, true)) => Said("Extent.Inside"),
            ((true, false), (false, _)) => Said("Extent.Above"),
            ((true, true), (false, _)) => Said("Extent.Over"),
            ((false, _), (true, false)) => Said("Extent.Below"),
            ((false, _), (true, true)) => Said("Extent.Under"),
            ((false, _), (false, _)) => None,
        };

        Option<string> Said(string key)
            => Messages.Of(typeof(Scale).Assembly).Write(format.Culture, key,
                ends.Filter(static limit => double.IsFinite(limit.End)).Map(limit => (limit.Name, (MessageValue)format.Write(Notation, limit.End))));
    }

    [Description("A refused number stops at the limit it passed, or one step inside a limit that is itself refused. With no step such a limit stays refused")]
    public Limit Nearest(double value)
        => !double.IsFinite(value)
            ? new(double.IsNegative(value) ? Stated.Low : Stated.High, Some<Error>(Fault.Of(EditingReason.Range, value)))
            : Passed(value).Match<Limit>(
                Some: limit => new(Held(value, Stopped(limit)), limit.Refusal || Some<Error>(Fault.Of(EditingReason.Range, value))),
                None: () => Bounded(value));

    private Option<Limit> Passed(double value)
        => (Wraps: Turn.IsSome, Size: Sized(value)) switch {
            (false, var size) when (Low.Excluded ? !(size > Low) : !(size >= Low) && !Near(size, Low)) => Low,
            (false, var size) when (High.Excluded ? size >= High : size > High && !Near(size, High)) => High,
            _ => None,
        };

    private double Stopped(Limit limit)
        => Pitch.Filter(_ => limit.Excluded).Map(step => Settled(limit, step, limit.At.Equals(High.At) ? -1d : 1d)).IfNone(limit);

    private bool Near(double value, double at)
        => double.IsFinite(at) && double.Abs(value - at) <= Tolerance.IfNone(() => Precision.SinglePrecision
            * double.Max(double.Max(double.Abs(value), double.Abs(at)), Step is > 0d and < double.PositiveInfinity ? Step : double.Min(Rescaling, High.At - Low.At)));

    private double Bounded(double value) {
        double start = PeriodicStart;
        return Turn.Match(
            Some: period => Wrapped(value, start, period),
            None: () => Held(value, double.Min(double.Max(Sized(value), Low), High)));

        static double Wrapped(double value, double start, double period) {
            double offset = value - start;
            double phase = (double.IsFinite(offset) ? offset : double.Ieee754Remainder(value, period) - double.Ieee754Remainder(start, period)) % period;
            double wrapped = start + (phase < 0d ? phase + period : phase);
            return wrapped >= start + period ? start : wrapped;
        }
    }

    public Scale Rescaled(double factor)
        => factor is not 1d && Rescaling * factor is > 0d and < double.PositiveInfinity and var rescaling
            ? this with {
                Low = Low with { At = Low.At * factor },
                High = High with { At = High.At * factor },
                Usual = Usual.Map(held => (held.Low * factor, held.High * factor)),
                Grasped = Grasped.Map(held => (held.Low * factor, held.High * factor)),
                Whole = Whole.Map(held => held * factor),
                Detents = Detents.Map(mark => mark with { At = mark.At * factor }).Strict(),
                Step = Step * factor,
                Tolerance = Tolerance.Map(held => held * factor),
                CustomOrigin = CustomOrigin.Map(held => held * factor),
                Rescaling = rescaling,
                Curve = Curve switch {
                    ScaleCurve.SymmetricLog { Threshold: var threshold } => new ScaleCurve.SymmetricLog(threshold * factor),
                    ScaleCurve.Periodic { Period: var period } => new ScaleCurve.Periodic(period * factor),
                    ScaleCurve.Linear or ScaleCurve.Log or ScaleCurve.Power => Curve,
                },
            }
            : this;

    private double Sized(double value) => Signed ? double.Abs(value) : value;

    private double Held(double value, double size) => Signed ? double.CopySign(size, value) : size;

    // --- [REACH]

    public bool Endless => Usual.IsNone && !(double.IsFinite(Stated.Low) && double.IsFinite(Stated.High));

    public (double Low, double High) Ends => Grasped.IfNone(Stated);
    public (double Low, double High) Limits => Stated;

    public Scale Over(Seq<double> values)
        => this with {
            Grasped = Endless
                ? Some(values.Filter(double.IsFinite).Fold((Low: double.PositiveInfinity, High: double.NegativeInfinity),
                    static (held, value) => (double.Min(held.Low, value), double.Max(held.High, value))) switch {
                        (double.PositiveInfinity, _) => (Reached(Bounded(Origin), -1d), Reached(Bounded(Origin), 1d)),
                        var (low, high) => (Reached(low, -1d), Reached(high, 1d)),
                    })
                : Usual,
        };

    private double Reached(double value, double direction) {
        double at = Curve.Warped(value);
        double span = Curve.Warped(value + (Grid.IsSome ? Magnitude(value) : Grain(value)) * (StepSize.Coarse.Factor / StepSize.Fine.Factor)) - at;
        double end = Curve.Unwarped(at + direction * span);
        return double.Clamp(double.IsFinite(end) ? end : value, double.Max(double.MinValue, Stated.Low), double.Min(double.MaxValue, Stated.High));
    }

    private double Grain((double Low, double High) range) => Grain(double.Max(double.Abs(range.Low), double.Abs(range.High)));

    private double Grain(double value) => Pitch.IfNone(() => Endless ? Magnitude(value) : 0d);

    private static double Magnitude(double value)
        => double.Abs(value) is > 0d and < double.PositiveInfinity and var size ? double.Pow(10d, double.Floor(double.Log10(size)) - 1d) : StepSize.Fine.Factor;

    // --- [DETENTS]

    public Option<Detent> DetentAt(double value) => Detents.Find(mark => Near(Sized(value), mark.At));

    private double Caught(double value) {
        double sized = Sized(value);
        return Pitch.Bind(reach => Optional(Detents.MinBy(Distance)).Filter(mark => Distance(mark) <= reach)).Map(mark => Held(value, mark.At)).IfNone(value);

        double Distance(Detent mark) => double.Abs(Coordinate(sized) - Coordinate(mark.At));
    }

    // --- [MOVES]

    private Option<double> Pitch => Step is > 0d and < double.PositiveInfinity ? Some(Step) : Grid.Map(static grid => grid.Step);

    internal Seq<double> Sampled((double Low, double High) range, Seq<double> shares, bool centered) {
        double grain = Grain(range);
        return Projected(range).Map(axis => shares.Map(share => Unprojected(axis, share))
            .Map(value => centered ? Bounded(value) : Caught(Settled(value, grain)))).IfNone([]);
    }

    [Description("Samples around a value at the given spacing, shifting the window at either limit and keeping the value in its nearest slot")]
    public Seq<double> Around(double value, double spacing, int count) {
        return count switch {
            <= 0 => [],
            _ when !double.IsFinite(value) || Passed(value).IsSome || spacing is not (> 0d and < double.PositiveInfinity) => [],
            1 => [value],
            _ => Window(count - 1),
        };

        Seq<double> Window(int intervals) {
            double lower = Low.Excluded ? double.BitIncrement(Low) : Low;
            double upper = High.Excluded ? double.BitDecrement(High) : High;
            (double low, double high) = Signed switch {
                false => (lower, upper),
                true when lower <= 0d => (-upper, upper),
                _ => value < 0d ? (-upper, -lower) : (lower, upper),
            };
            double left = double.Max(0d, value - double.Max(double.MinValue, low));
            double right = double.Max(0d, double.Min(double.MaxValue, high) - value);
            double PitchAt(int slot) => double.Min(spacing, double.Min(slot is 0 ? spacing : left / slot, slot == intervals ? spacing : right / (intervals - slot)));

            int first = Turn.IsSome ? intervals / 2 : Enumerable.Range(0, count).MaxBy(slot => (PitchAt(slot), -int.Abs(slot - intervals / 2)));
            double step = Turn.Map(period => double.Min(spacing, period / count)).IfNone(() => PitchAt(first));
            return toSeq(Range(0, count)).Map(index => index == first ? value : Sample(double.FusedMultiplyAdd(index - first, step, value)))
                .Filter(at => double.IsFinite(at) && Passed(at).IsNone).Distinct();

            double Sample(double at) => Turn.IsSome ? Bounded(at) : double.Clamp(at, low, high);
        }
    }

    public double Moved(double value, double share, StepSize size) {
        double grid = Endless && Grasped.IsSome ? Grain(Ends) * StepSize.Fine.Factor : Grain(value);
        return double.IsFinite(value)
            ? Projected(Ends).Filter(static axis => axis.Span is not 0d)
                .Map(axis => Caught(Settled(Curve.Unwarped(Curve.Warped(value) + share * size.Factor * axis.Span), grid * size.Factor)))
                .IfNone(value)
            : value;
    }

    public double Nudged(double value, int steps, StepSize size)
        => !double.IsFinite(value)
            ? value
            : (steps, Grain(value)) switch {
                (0, _) => value,
                (_, > 0d and var grain) when double.IsFinite(Coordinate(value)) => Settled(value, grain * double.Min(1d, size.Factor), steps * double.Max(1d, size.Factor)),
                _ => Moved(value, steps * Percent.Step, size),
            };

    public bool HasStep => Pitch.IsSome || Endless;

    public Fin<(int Lane, double Requested, Limit Value)> Scrubbed(double anchor, double travel, double rise, Factor pitch, Factor spacing, Seq<Factor> steps)
        => from valid in Fault.Unless(double.IsFinite(anchor) && double.IsFinite(travel) && double.IsFinite(rise), EditingReason.Range, (anchor, travel, rise))
           let lane = int.Clamp(int.CreateSaturating(double.Floor(rise / (float)spacing)), 0, int.Max(0, steps.Count - 1))
           from step in steps.At(lane).ToFin(Fault.Of(EditingReason.Missing, steps))
           let value = anchor + double.Round(travel / (float)pitch, MidpointRounding.ToEven) * (float)step
           select (lane, value, Nearest(value));

    public Fraction Share(double value)
        => Projected(Ends).Filter(static axis => axis.Span is not 0d)
            .Map(axis => Fraction.Clamped((float)((Curve.Warped(value) - axis.Start) / axis.Span)))
            .IfNone(Fraction.MinValue);

    public double AtShare(double share)
        => Projected(Ends).Map(axis => Unprojected(axis, share)).IfNone(double.NaN);

    public double Positioned(double share, StepSize size)
        => Projected(Ends).Map(axis => Settled(Unprojected(axis, share), Grain(Ends) * (Endless ? StepSize.Fine.Factor : 1d) * size.Factor)).IfNone(double.NaN);

    private Option<(double Start, double End, double Span)> Projected((double Low, double High) range) {
        (double start, double end) = (Curve.Warped(range.Low), Curve.Warped(range.High));
        double span = end - start;
        return double.IsFinite(start) && double.IsFinite(end) && double.IsFinite(span) ? Some((start, end, span)) : None;
    }

    private double Unprojected((double Start, double End, double Span) axis, double share)
        => Curve.Unwarped(double.Lerp(axis.Start, axis.End, share));

    private double Coordinate(double value) => Grid.Map(grid => grid.Notation.FromBase(value / Rescaling)).IfNone(value);

    private double Settled(double value, double grid, double ticks = 0d) {
        double at = Coordinate(value);
        double origin = Coordinate(Origin) is var zero && double.IsFinite(zero) ? zero : 0d;
        double travel = Grid.Exists(held => held.Notation.DeltaFromBase(double.Abs(value) / 2d, value) < 0d) ? -ticks : ticks;
        double position = (at - origin) / grid;
        double nearest = double.Round(position, MidpointRounding.ToEven);
        double onGrid = double.FusedMultiplyAdd(nearest, grid, origin);
        double resolution = at - double.BitDecrement(at);
        double index = travel switch {
            _ when position == nearest || (double.IsFinite(resolution) && double.Abs(at - onGrid) <= resolution) => nearest,
            > 0d => double.Floor(position),
            < 0d => double.Ceiling(position),
            _ => nearest,
        };
        double moved = grid is > 0d and < double.PositiveInfinity && double.IsFinite(index)
            ? double.FusedMultiplyAdd(index + travel, grid, origin) : double.FusedMultiplyAdd(travel, double.IsFinite(grid) ? grid : 0d, at);
        return Bounded(double.Clamp(Grid.Match(
            Some: held => held.Notation.ToBase(moved) * Rescaling is var based && double.IsFinite(based) && double.IsNegative(based) == double.IsNegative(value) ? based : value,
            None: () => moved), double.MinValue, double.MaxValue));
    }
}

[SmartEnum]
public sealed partial class StepSize {
    public static readonly StepSize Fine = new(factor: 0.1);
    public static readonly StepSize Normal = new(factor: 1d);
    public static readonly StepSize Coarse = new(factor: 10d);

    public double Factor { get; }
}
