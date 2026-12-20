using MathNet.Numerics;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using UnitsNet.Units;

namespace Rasm.Presentation.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct Limit(double At, Option<Error> Refusal = default) {
    public static Limit Of<TReason>(double at, TReason reason) where TReason : IFaultReason => new(at, Fault.Of(reason, subject: null));

    public static implicit operator Limit(double at) => new(at);

    public static implicit operator double(Limit limit) => limit.At;
}

public sealed record Landmark(double At, string Name) {
    public Option<Key> Of { get; init; }

    public string Title => Name is [var first, .. var rest] ? $"{char.ToUpperInvariant(first)}{rest}" : Name;
}

public sealed record Scale(Notation Notation) {
    public static Scale Free { get; } = new(new Notation.Number());
    public static Scale Count { get; } = new(new Notation.Number()) { Step = 1d };
    public static Scale Percent { get; } = new(new Notation.Physical(RatioUnit.Percent)) { Low = 0d, High = 1d, Step = 0.01d };
    public static Scale Length { get; } = new(new Notation.Spatial());
    public static Scale Angle { get; } = new(new Notation.Angle()) { Step = double.DegreesToRadians(1d) };

    public Notation Notation { get => field.Stepped(Step); init; } = Notation;

    // --- [LIMITS]

    private const double Nearness = 1e-9;

    public Limit Low { get; init; } = double.NegativeInfinity;
    public Limit High { get; init; } = double.PositiveInfinity;
    public bool Signed { get; init; }
    public Option<(double Low, double High)> Usual { get; init; }

    private (double Low, double High) Stated
        => (Curve, Low.At) switch {
            (ScaleCurve.Periodic { Period: var period }, var start) when double.IsPositiveInfinity(High) =>
                (double.IsFinite(start) ? start : Origin, (double.IsFinite(start) ? start : Origin) + period),
            (ScaleCurve.Periodic or ScaleCurve.Linear or ScaleCurve.Log or ScaleCurve.SymmetricLog or ScaleCurve.Power, var low) => (Signed ? -High.At : low, High.At),
        };

    public Scale Within(Limit low, Limit high) => this with { Low = low, High = high };

    public Scale Above(Limit low) => this with { Low = low };

    public Scale Below(Limit high) => this with { High = high };

    public Option<string> Extent(QuantityFormat format)
        => (double.IsFinite(Low), double.IsFinite(High)) switch {
            (true, true) => $"{format.Write(Notation, Low)} to {format.Write(Notation, High)}",
            (true, false) => $"{format.Write(Notation, Low)} or more",
            (false, true) => $"{format.Write(Notation, High)} or less",
            (false, false) => None,
        };

    public Limit Nearest(double value)
        => !double.IsFinite(value)
            ? new(double.IsNegative(value) ? Stated.Low : Stated.High, Some<Error>(Fault.Of(PresentationReason.Range, value)))
            : Passed(value).Match<Limit>(
                Some: limit => new(Held(value, limit), limit.Refusal || Some<Error>(Fault.Of(PresentationReason.Range, value))),
                None: () => Bounded(value));

    private Option<Limit> Passed(double value)
        => (Wraps: Curve is ScaleCurve.Periodic, Size: Sized(value)) switch {
            (false, var size) when !(size >= Low) && !size.AlmostEqualRelative(Low, Nearness) => Low,
            (false, var size) when size > High && !size.AlmostEqualRelative(High, Nearness) => High,
            _ => None,
        };

    private double Bounded(double value)
        => Curve switch {
            ScaleCurve.Periodic { Period: > 0d and var period } => value - period * double.Floor((value - (double.IsFinite(Low.At) ? Low.At : Origin)) / period),
            ScaleCurve.Periodic or ScaleCurve.Linear or ScaleCurve.Log or ScaleCurve.SymmetricLog
                or ScaleCurve.Power => Held(value, double.Min(double.Max(Sized(value), Low), High)),
        };

    public Scale Rescaled(double factor)
        => this with {
            Low = Low with { At = Low.At * factor },
            High = High with { At = High.At * factor },
            Usual = Usual.Map(held => (held.Low * factor, held.High * factor)),
            Grasped = Grasped.Map(held => (held.Low * factor, held.High * factor)),
            Whole = Whole.Map(held => held * factor),
            Landmarks = Landmarks.Map(mark => mark with { At = mark.At * factor }).Strict(),
            Step = Step * factor,
            Origin = Origin * factor,
            Curve = Curve switch {
                ScaleCurve.SymmetricLog { Threshold: var threshold } => new ScaleCurve.SymmetricLog(threshold * factor),
                ScaleCurve.Periodic { Period: var period } => new ScaleCurve.Periodic(period * factor),
                ScaleCurve.Linear or ScaleCurve.Log or ScaleCurve.Power => Curve,
            },
        };

    private double Sized(double value) => Signed ? double.Abs(value) : value;

    private double Held(double value, double size) => Signed ? double.CopySign(size, value) : size;

    // --- [REACH]

    private Option<(double Low, double High)> Grasped { get; init; }

    internal bool Endless => Usual.IsNone && !(double.IsFinite(Stated.Low) && double.IsFinite(Stated.High));

    internal (double Low, double High) Ends => Grasped.IfNone(Stated);
    internal (double Low, double High) Limits => Stated;

    internal Scale Over(Seq<double> values)
        => this with {
            Grasped = Endless
                ? values.Filter(double.IsFinite).Fold((Low: double.PositiveInfinity, High: double.NegativeInfinity),
                    static (held, value) => (double.Min(held.Low, value), double.Max(held.High, value))) switch {
                        (double.PositiveInfinity, _) => Some((Reached(Origin, -1d), Reached(Origin, 1d))),
                        var (low, high) => Some((Reached(low, -1d), Reached(high, 1d))),
                    }
                : Usual,
        };

    private double Reached(double value, double direction) {
        double at = Curve.Warped(value);
        double span = Curve.Warped(value + Grain(value) * 100d) - at;
        double end = Curve.Unwarped(at + direction * span);
        return double.Clamp(double.IsNaN(end) ? value : end, double.Max(double.MinValue, Stated.Low), double.Min(double.MaxValue, Stated.High));
    }

    private double Grain(double value)
        => (Step, Endless, double.Abs(value)) switch {
            ( > 0d and < double.PositiveInfinity, _, _) => Step,
            (_, false, _) => 0d,
            (_, _, > 0d and < double.PositiveInfinity and var size) => double.Pow(10d, double.Floor(double.Log10(size)) - 1d),
            _ => Gear.Fine.Factor,
        };

    // --- [LANDMARKS]

    public Option<double> Whole { get; init; }
    public Seq<Landmark> Landmarks { get => field.Filter(mark => double.IsFinite(mark.At) && Passed(mark.At).IsNone); init; }

    public Option<Landmark> LandmarkAt(double value) => Landmarks.Find(mark => Sized(value).AlmostEqualRelative(mark.At, Nearness));

    // --- [MOVES]

    public double Step { get; init; }
    public double Origin { get; init; }
    public ScaleCurve Curve { get; init; } = new ScaleCurve.Linear();

    internal Seq<double> Sampled((double Low, double High) range, Seq<double> shares, bool centered) {
        (double start, double end) = (Curve.Warped(range.Low), Curve.Warped(range.High));
        double grain = Grain(range.Low);
        return shares.Map(share => Curve.Unwarped(double.Lerp(start, end, share)))
            .Map(value => centered ? Bounded(value) : Caught(Settled(value, grain)));
    }

    public double Moved(double value, double share, Gear gear) {
        (double low, double high) = Ends;
        double span = Curve.Warped(high) - Curve.Warped(low);
        double grid = Endless && Grasped.IsSome ? Grain(low) * Gear.Fine.Factor : Grain(value);
        return span is not 0d and > double.NegativeInfinity and < double.PositiveInfinity
            ? Caught(Settled(Curve.Unwarped(Curve.Warped(value) + share * gear.Factor * span), grid * gear.Factor))
            : value;
    }

    public double Nudged(double value, int steps, Gear gear)
        => (steps, Grain(value)) switch {
            (0, _) => value,
            (_, > 0d and var grain) => Settled(value + steps * grain * gear.Factor, grain * double.Min(1d, gear.Factor)),
            _ => Moved(value, steps * Percent.Step, gear),
        };

    internal bool HasStep => Step is > 0d and < double.PositiveInfinity || Endless;

    public Fin<(int Lane, Limit Value)> Scrubbed(double anchor, double travel, double rise, Factor pitch, Factor spacing, Seq<Factor> steps) {
        int lane = int.Clamp(int.CreateSaturating(double.Floor(rise / (float)spacing)), 0, int.Max(0, steps.Count - 1));
        return from valid in Fault.Unless(double.IsFinite(anchor) && double.IsFinite(travel) && double.IsFinite(rise), PresentationReason.Range, (anchor, travel, rise))
               from step in steps.At(lane).ToFin(Fault.Of(PresentationReason.Missing, steps))
               let value = anchor + double.Round(travel / (float)pitch, MidpointRounding.ToEven) * (float)step
               select (lane, Nearest(value));
    }

    public Fraction Share(double value) {
        (double low, double high) = Ends;
        double start = Curve.Warped(low);
        return (Curve.Warped(high) - start) switch {
            not 0d and > double.NegativeInfinity and < double.PositiveInfinity and var span => Fraction.Clamped((float)((Curve.Warped(value) - start) / span)),
            _ => Fraction.MinValue,
        };
    }

    internal double AtShare(double share) {
        (double low, double high) = Ends;
        return Curve.Unwarped(double.Lerp(Curve.Warped(low), Curve.Warped(high), share));
    }

    internal double Positioned(double share, Gear gear)
        => Settled(AtShare(share), Grain(Ends.Low) * (Endless ? Gear.Fine.Factor : 1d) * gear.Factor);

    private double Settled(double value, double grid)
        => Bounded(double.Clamp(grid switch {
            > 0d and < double.PositiveInfinity => Origin + double.Round((value - Origin) / grid, MidpointRounding.ToEven) * grid,
            _ => value,
        }, double.MinValue, double.MaxValue));

    private double Caught(double value) => Landmarks.Find(mark => double.Abs(Sized(value) - mark.At) <= Step).Map(mark => Held(value, mark.At)).IfNone(value);
}

public closed record ScaleCurve {
    public double Warped(double value)
        => this switch {
            Linear or Periodic => value,
            Log { Base: var radix } => double.Log(value, radix),
            SymmetricLog { Threshold: var threshold } => double.CopySign(SpecialFunctions.Log1p(double.Abs(value) / threshold), value),
            Power { Exponent: var exponent } => double.CopySign(double.Pow(double.Abs(value), exponent), value),
        };

    public double Unwarped(double warped)
        => this switch {
            Linear or Periodic => warped,
            Log { Base: var radix } => double.Pow(radix, warped),
            SymmetricLog { Threshold: var threshold } => double.CopySign(threshold * SpecialFunctions.Expm1(double.Abs(warped)), warped),
            Power { Exponent: var exponent } => double.CopySign(double.Pow(double.Abs(warped), 1d / exponent), warped),
        };

    public sealed record Linear : ScaleCurve;

    public sealed record Log(double Base = 10d) : ScaleCurve;

    public sealed record SymmetricLog(double Threshold) : ScaleCurve;

    public sealed record Power(double Exponent) : ScaleCurve;

    public sealed record Periodic(double Period) : ScaleCurve;
}

[SmartEnum]
public sealed partial class Gear {
    public static readonly Gear Fine = new(factor: 0.1);
    public static readonly Gear Normal = new(factor: 1d);
    public static readonly Gear Coarse = new(factor: 10d);

    public double Factor { get; }

    internal static Gear Adjusting(KeyModifiers modifiers)
        => modifiers.HasFlag(KeyModifiers.Option) ? Fine
            : modifiers.HasFlag(KeyModifiers.Shift) ? Coarse : Normal;
}
