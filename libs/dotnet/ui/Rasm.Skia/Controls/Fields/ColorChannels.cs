using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Media;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ColorChannels {
    internal static double Turn { get; } = double.RadiansToDegrees(double.Tau);
    private static readonly Scale s_hue = Scale.Angle.Within(0d, double.Tau) with { Curve = new ScaleCurve.Periodic(double.Tau) };
    internal const double OklabAxis = 0.4d;
    internal const double LchChroma = 150d;
    internal const double LabAxis = 125d;

    private readonly Configuration _gamut;
    private readonly (double, double, double) _initial;

    internal ColourSpace Space { get; }
    internal int Hue { get; }
    internal (Seq<(string Name, Scale Scale)> Channels, Seq<int> Sliders, Option<(int X, int Y, bool FlipY)> Plane) Layout { get; }

    internal ColorChannels(ColourSpace space, Unicolour seed) {
        ColourTriplet source = seed.GetRepresentation(space).Triplet;
        (Space, Hue, _gamut, _initial, Layout) = (space, source.HueIndex ?? -1, seed.Configuration, source.Tuple, Describe(space, source.Tuple));
    }

    internal (double, double, double) Read(Unicolour color) {
        Unicolour converted = ColorPicker.In(color, _gamut);
        (double, double, double) held = Space is ColourSpace.Rgb255 ? (converted.Rgb.R * byte.MaxValue, converted.Rgb.G * byte.MaxValue, converted.Rgb.B * byte.MaxValue)
            : converted.GetRepresentation(Space).Tuple;
        return Hue >= 0 ? With(held, Hue, double.DegreesToRadians(double.IsFinite(At(held, Hue)) ? At(held, Hue)
            : double.IsFinite(At(_initial, Hue)) ? At(_initial, Hue) : 0d)) : held;
    }

    internal Unicolour Make((double, double, double) point, double alpha)
        => new(_gamut, Space, Hue >= 0 ? With(point, Hue, double.RadiansToDegrees(At(point, Hue))) : point, alpha);

    internal ColorRamp.Smooth Hues((double, double, double) point)
        => ColorPicker.Ramp(Space, Fraction.Partition(7).Map(at => Make(With(With(point, Hue, (float)at * double.Tau), 1,
            Hue is 2 ? Layout.Channels[1].Scale.Limits.High : Space is ColourSpace.Hwb ? 0d : 1d), 1d)));

    internal Seq<Paint> Ground((double, double, double) point, (int X, int Y, bool FlipY) axes) {
        (double low, double high) = Layout.Channels[axes.X].Scale.Limits;
        (double bottom, double top) = Layout.Channels[axes.Y].Scale.Limits;
        double middle = double.Lerp(bottom, top, 0.5d);
        Unicolour Color(double x, double y, double opacity = 1d) => Make(With(With(point, axes.X, x), axes.Y, y), opacity);
        return Space switch {
            ColourSpace.Hsb or ColourSpace.Okhsv => [
                ColorPicker.Spread(Color(low, top), Color(high, top), Space),
                ColorPicker.Spread(Css.Black.WithAlpha(0d), Css.Black, angle: 90f),
            ],
            ColourSpace.Hwb => [
                ColorPicker.Spread(Color(low, bottom), Color(high, bottom), Space),
                ColorPicker.Spread(Css.Black.WithAlpha(0d), Css.Black, angle: 90f),
            ],
            ColourSpace.Oklab or ColourSpace.Lab => [
                ColorPicker.Spread(Color(low, 0d), Color(high, 0d), Space),
                ColorPicker.Spread(Color(0d, top, 0.5d), Color(0d, bottom, 0.5d), Space, 90f),
            ],
            _ => [
                ColorPicker.Spread(Color(low, middle), Color(high, middle), Space),
                new Paint.Gradient(new ColorRamp.Smooth([
                    new RampStop(Color(low, top), Fraction.MinValue),
                    new RampStop(Color(low, middle, 0d), Fraction.Half),
                    new RampStop(Color(low, bottom), Fraction.MaxValue),
                ]), new GradientShape.Linear(90f)),
            ],
        };
    }

    internal static double At((double First, double Second, double Third) color, int axis)
        => axis switch { 0 => color.First, 1 => color.Second, _ => color.Third };

    internal static (double, double, double) With((double First, double Second, double Third) color, int axis, double value)
        => axis switch { 0 => (value, color.Second, color.Third), 1 => (color.First, value, color.Third), _ => (color.First, color.Second, value) };

    private static (Seq<(string, Scale)>, Seq<int>, Option<(int, int, bool)>) Describe(ColourSpace space, (double First, double Second, double Third) initial) {
        bool cie = space is ColourSpace.Lab or ColourSpace.Lchab or ColourSpace.Lchuv;
        Scale light = cie ? Scale.Free.Within(0d, 100d) : Scale.Percent;
        return space switch {
            ColourSpace.Hsl or ColourSpace.Okhsl => ([("Hue", s_hue), ("Saturation", Scale.Percent), ("Lightness", light)], [1, 2, 0], Some((1, 2, false))),
            ColourSpace.Hwb => ([("Hue", s_hue), ("Whiteness", Scale.Percent), ("Blackness", Scale.Percent)], [1, 2, 0], Some((1, 2, true))),
            ColourSpace.Hsb or ColourSpace.Okhsv => ([("Hue", s_hue), ("Saturation", Scale.Percent), ("Brightness", Scale.Percent)], [0], Some((1, 2, false))),
            ColourSpace.Oklch or ColourSpace.Oklrch or ColourSpace.Lchab or ColourSpace.Lchuv => (
                [("Lightness", light), ("Chroma", Scale.Free.Within(0d, double.Max(cie ? LchChroma : OklabAxis, Finite(initial.Second)))), ("Hue", s_hue)],
                [0, 1, 2], Some((1, 0, false))),
            ColourSpace.Oklab or ColourSpace.Lab => ([("Lightness", light), ("A", Opponent(initial.Second)), ("B", Opponent(initial.Third))], [0, 1, 2], Some((1, 2, false))),
            _ => ([("Red", Rgb(initial.First)), ("Green", Rgb(initial.Second)), ("Blue", Rgb(initial.Third))], [0, 1, 2], None),
        };

        Scale Rgb(double value) => space is ColourSpace.Rgb255 ? Scale.Count.Within(0d, byte.MaxValue)
            : space is ColourSpace.RgbLinear ? Scale.Free.Within(double.Min(0d, Finite(value)), double.Max(1d, Finite(value))) : Scale.Percent;
        Scale Opponent(double value) {
            double reach = double.Max(cie ? LabAxis : OklabAxis, double.Abs(Finite(value)));
            return Scale.Free.Within(-reach, reach);
        }

        static double Finite(double value) => double.IsFinite(value) ? value : 0d;
    }
}
