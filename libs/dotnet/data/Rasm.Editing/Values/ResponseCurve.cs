using System.ComponentModel;
using Rasm.Editing.Properties;
using Wacton.Unicolour;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IInterpolated<TSelf> where TSelf : IInterpolated<TSelf> {
    public Option<TSelf> Toward(TSelf to, float progress);

    public float Distance(TSelf to);
}

public sealed record Knot<T>(double At, T Value) where T : notnull;

public sealed record CurveSpan(Knot<double> From, Knot<double> To, double Leaving, double Arriving) {
    public double At(double at) {
        double run = To.At - From.At;
        double steepness = (To.Value - From.Value) / run;
        double bend = (3d * steepness - 2d * Leaving - Arriving) / run;
        double twist = (Leaving + Arriving - 2d * steepness) / (run * run);
        double reach = at - From.At;
        return From.Value + reach * (Leaving + reach * (bend + reach * twist));
    }
}

[SmartEnum<string>]
public sealed partial class ResponseBlend {
    private static readonly (Func<double, double> Mixed, Func<double, double> Seen) s_light = (identity, identity);

    public static readonly ResponseBlend Smooth = new("smooth", ColourSpace.RgbLinear, s_light, Curved);
    public static readonly ResponseBlend Linear = new("linear", ColourSpace.RgbLinear, s_light, Straight);
    public static readonly ResponseBlend Step = new("step", ColourSpace.RgbLinear, s_light, static (_, from, to, _) => new CurveSpan(from, to with { Value = from.Value }, 0d, 0d));
    public static readonly ResponseBlend Pigment = new("pigment", ColourSpace.RgbLinear, (Absorbed, Reflected), Straight);
    public static readonly ResponseBlend Perceptual = new("perceptual", ColourSpace.Oklab, s_light, Straight);

    private readonly ColourSpace _space;
    private readonly (Func<double, double> Mixed, Func<double, double> Seen) _medium;

    [Description("The ways a kind of value runs between points: colors in every way, numbers without a mix of paints, and the rest in steps")]
    public static Seq<ResponseBlend> Of<T>() where T : notnull
        => typeof(T) == typeof(Unicolour) ? toSeq(Items) : Numbers<T>.Derived.IsSome ? [Smooth, Linear, Step] : [Step];

    [UseDelegateFromConstructor]
    internal partial CurveSpan Span(Knot<double> before, Knot<double> from, Knot<double> to, Knot<double> after);

    internal Numbers<Unicolour> Colors(Configuration shared) {
        return new(Read, (_, numbers) => numbers is [var first, var second, var third, var alpha]
            ? new Unicolour(shared, _space, _medium.Seen(first), _medium.Seen(second), _medium.Seen(third), alpha)
            : Fault.Of(EditingReason.Unfit, numbers));

        Seq<double> Read(Unicolour color) {
            (double first, double second, double third) = (color.Configuration == shared ? color : color.ConvertToConfiguration(shared)).GetRepresentation(_space);
            return [_medium.Mixed(first), _medium.Mixed(second), _medium.Mixed(third), color.Alpha.A];
        }
    }

    // --- [CURVES]

    private static CurveSpan Straight(Knot<double> before, Knot<double> from, Knot<double> to, Knot<double> after) {
        double steepness = (to.Value - from.Value) / (to.At - from.At);
        return new(from, to, steepness, steepness);
    }

    private static CurveSpan Curved(Knot<double> before, Knot<double> from, Knot<double> to, Knot<double> after) {
        double run = to.At - from.At;
        double steepness = (to.Value - from.Value) / run;
        return new(from, to, Joined(from.At - before.At, from.Value - before.Value), Joined(after.At - to.At, after.Value - to.Value));

        double Joined(double width, double rise) {
            double other = rise / width;
            double parabola = (steepness * width + other * run) / (width + run);
            return width > 0d
                ? (double.Sign(steepness) + double.Sign(other)) * double.Min(double.Min(double.Abs(steepness), double.Abs(other)), 0.5d * double.Abs(parabola))
                : steepness;
        }
    }

    // --- [PIGMENTS]

    private static double Absorbed(double reflectance) {
        double seen = double.Clamp(reflectance switch { > 1d => 1d / reflectance, _ => reflectance }, 1e-3d, 1d);
        return double.CopySign((1d - seen) * (1d - seen) / (2d * seen), 1d - reflectance);
    }

    private static double Reflected(double absorption) {
        double depth = double.Abs(absorption);
        double seen = 1d / (1d + depth + double.Sqrt(depth * (depth + 2d)));
        return absorption < 0d ? 1d / seen : seen;
    }
}

[ComplexValueObject]
[ValidationError<Fault<EditingReason>>]
public sealed partial class ResponseCurve {
    public static ResponseCurve Identity { get; } = new([UnitPoint.Start, UnitPoint.BottomTrailing], ResponseBlend.Smooth);

    [Description("Samples a response at two or more evenly spaced positions. A periodic response omits the repeated endpoint")]
    public static ResponseCurve Sampled(int count, Func<Fraction, Fraction> level, bool periodic = false)
        => new(Fraction.Partition(int.Max(2, count), periodic).Map(at => new UnitPoint(at, level(at))).Strict(), ResponseBlend.Smooth);

    public Seq<UnitPoint> Knots { get; }
    public ResponseBlend Blend { get; }

    [IgnoreMember]
    public Response<double> Response => field ??= new(Knots.Map(static knot => new Knot<double>((float)knot.X, (float)knot.Y))) { Blend = Blend };

    public Fraction At(Fraction input) => Level((float)input);

    internal Fraction Level(double input) => Fraction.Clamped((float)Response.At(input).IfNone(input));

    // --- [CHANGES]

    public Fin<ResponseCurve> Reversed()
        => Validated(Blend == ResponseBlend.Step
            ? Knots.Rev().Zip(Fraction.MinValue.Cons(Knots.Tail.Rev().Map(static knot => knot.X.Complement)), static (knot, at) => knot with { X = at })
            : Knots.Rev().Map(static knot => knot with { X = knot.X.Complement }), Blend);

    public Fin<ResponseCurve> With(Seq<UnitPoint> knots) => Validated(knots, Blend);

    public Fin<ResponseCurve> With(ResponseBlend blend) => Validated(Knots, blend);

    [MethodShape]
    public static Fin<ResponseCurve> Validated(Seq<UnitPoint> knots, ResponseBlend blend)
        => TryCreate(knots, blend, out ResponseCurve? curve, out Fault<EditingReason>? fault) ? curve : fault;

    public static Fin<ResponseCurve> Validated(Seq<UnitPoint> knots) => Validated(knots, ResponseBlend.Smooth);

    public static Fin<ResponseCurve> Of(Response<double> response)
        => Validated(response.Knots.Map(static knot => new UnitPoint(Fraction.Clamped((float)knot.At), Fraction.Clamped((float)knot.Value))), response.Blend);

    static partial void ValidateFactoryArguments(ref Fault<EditingReason>? validationError, ref Seq<UnitPoint> knots, ref ResponseBlend blend)
        => (validationError, knots) = knots.Strict() switch {
            { Count: < 2 } few => (Fault.Of(EditingReason.Missing, few), few),
            var strict when strict.Zip(strict.Tail).ForAll(static pair => pair.First.X <= pair.Second.X) => (null, strict),
            var strict => (Fault.Of(EditingReason.Order, strict), strict),
        };
}
