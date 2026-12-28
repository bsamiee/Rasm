using Rasm.Editing.Properties;
using Wacton.Unicolour;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Knot<T>(double At, T Value) where T : notnull;

[SmartEnum<string>]
public sealed partial class Interpolation {
    private static readonly (Func<double, double> Mixed, Func<double, double> Seen) s_light = (identity, identity);
    private static readonly (Func<double, double> Mixed, Func<double, double> Seen) s_paint = (Absorbed, Reflected);

    public static readonly Interpolation Smooth = new("smooth", ColourSpace.RgbLinear, s_light, Curved);
    public static readonly Interpolation Linear = new("linear", ColourSpace.RgbLinear, s_light, Straight);
    public static readonly Interpolation Step = new("step", ColourSpace.RgbLinear, s_light, static (_, from, _, _, _) => from.Value);
    public static readonly Interpolation Pigment = new("pigment", ColourSpace.RgbLinear, s_paint, Straight);
    public static readonly Interpolation Perceptual = new("perceptual", ColourSpace.Oklab, s_light, Straight);

    private readonly ColourSpace _space;
    private readonly (Func<double, double> Mixed, Func<double, double> Seen) _medium;

    [UseDelegateFromConstructor]
    internal partial double Between(Knot<double> before, Knot<double> from, Knot<double> to, Knot<double> after, double at);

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

    private static double Straight(Knot<double> before, Knot<double> from, Knot<double> to, Knot<double> after, double at)
        => double.Lerp(from.Value, to.Value, (at - from.At) / (to.At - from.At));

    private static double Curved(Knot<double> before, Knot<double> from, Knot<double> to, Knot<double> after, double at) {
        double run = to.At - from.At;
        double steepness = (to.Value - from.Value) / run;
        double entering = Joined(from.At - before.At, from.Value - before.Value);
        double leaving = Joined(after.At - to.At, after.Value - to.Value);
        double bend = (3d * steepness - 2d * entering - leaving) / run;
        double twist = (entering + leaving - 2d * steepness) / (run * run);
        double reach = at - from.At;
        return from.Value + reach * (entering + reach * (bend + reach * twist));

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
        double seen = double.Clamp(double.Min(reflectance, 1d / double.Max(reflectance, double.Epsilon)), 1e-3d, 1d);
        return double.CopySign((1d - seen) * (1d - seen) / (2d * seen), 1d - reflectance);
    }

    private static double Reflected(double absorption) {
        double depth = double.Abs(absorption);
        double seen = 1d / (1d + depth + double.Sqrt(depth * (depth + 2d)));
        return absorption < 0d ? 1d / seen : seen;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SortedPlaces {
    extension<T>(Seq<T> sorted) {
        internal int Reached(double at, Func<T, double> place) {
            return Within(0, sorted.Count);

            int Within(int low, int high) {
                int middle = low + (high - low) / 2;
                return low == high ? low : place(sorted[middle]) <= at ? Within(middle + 1, high) : Within(low, middle);
            }
        }
    }
}
