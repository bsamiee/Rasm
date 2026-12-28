using System.Globalization;
using Rasm.Editing.Quantities;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Controls.Fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ColorText {
    private static readonly Configuration s_d50 = new(xyzConfig: XyzConfiguration.D50);
    private static readonly Configuration s_p3 = new(RgbConfiguration.DisplayP3);
    private static readonly Configuration s_a98 = new(RgbConfiguration.A98);
    private static readonly Configuration s_proPhoto = new(RgbConfiguration.ProPhoto);
    private static readonly Configuration s_rec2020 = new(RgbConfiguration.Rec2020);

    internal static string Written(Unicolour color, ColourSpace space) {
        (ColourSpace syntax, string name) = space switch {
            ColourSpace.Oklch or ColourSpace.Oklrch => (ColourSpace.Oklch, "oklch"),
            ColourSpace.Oklab => (ColourSpace.Oklab, "oklab"),
            ColourSpace.Hsl or ColourSpace.Okhsl => (ColourSpace.Hsl, "hsl"),
            ColourSpace.Hwb => (ColourSpace.Hwb, "hwb"),
            ColourSpace.Lchab or ColourSpace.Lchuv => (ColourSpace.Lchab, "lch"),
            ColourSpace.Lab => (ColourSpace.Lab, "lab"),
            ColourSpace.RgbLinear => (ColourSpace.RgbLinear, "color"),
            _ => (ColourSpace.Rgb, "rgb"),
        };
        Unicolour srgb = ColorPicker.In(color, syntax is ColourSpace.Lab or ColourSpace.Lchab ? s_d50 : Configuration.Default);
        Alpha alpha = srgb.Alpha.Clipped;
        return (syntax, srgb.IsInRgbGamut) switch {
            (ColourSpace.Rgb, true) when srgb.Rgb.Tuple == ((double)srgb.Rgb.Byte255.R / byte.MaxValue, (double)srgb.Rgb.Byte255.G / byte.MaxValue,
                (double)srgb.Rgb.Byte255.B / byte.MaxValue) && alpha.A == (double)alpha.A255 / byte.MaxValue
                => alpha.A < 1d ? srgb.Hex + alpha.Hex : srgb.Hex,
            (ColourSpace.Rgb or ColourSpace.Hsl or ColourSpace.Hwb, false) => Format(srgb, ColourSpace.RgbLinear, "color", alpha.A),
            (ColourSpace.Oklch or ColourSpace.Oklab, _) when srgb.Oklab.L is < 0d or > 1d => Format(srgb, ColourSpace.RgbLinear, "color", alpha.A),
            _ => Format(srgb, syntax, name, alpha.A),
        };
    }

    private static string Format(Unicolour color, ColourSpace space, string name, double alpha) {
        (double first, double second, double third) = color.GetRepresentation(space).Tuple;
        static double Shown(double value) => double.IsFinite(value) ? value : 0d;
        string body = space switch {
            ColourSpace.Hsl or ColourSpace.Hwb => string.Create(CultureInfo.InvariantCulture, $"{Shown(first):R} {second * 100d:R}% {third * 100d:R}%"),
            ColourSpace.Rgb => string.Create(CultureInfo.InvariantCulture, $"{first * byte.MaxValue:R} {second * byte.MaxValue:R} {third * byte.MaxValue:R}"),
            ColourSpace.RgbLinear => string.Create(CultureInfo.InvariantCulture, $"srgb-linear {first:R} {second:R} {third:R}"),
            _ => string.Create(CultureInfo.InvariantCulture, $"{Shown(first):R} {Shown(second):R} {Shown(third):R}"),
        };
        return alpha < 1d ? string.Create(CultureInfo.InvariantCulture, $"{name}({body} / {alpha:R})") : $"{name}({body})";
    }

    internal static Fin<Unicolour> Read(string typed, Configuration gamut, CultureInfo culture) {
        string input = typed.Trim();
        int open = input.IndexOf('(', StringComparison.Ordinal);
        return (open > 0 && input.EndsWith(')')
            ? Function(input[..open].Trim().ToUpperInvariant(), QuantityFormat.DecimalDigits(input[(open + 1)..^1]), culture).ToFin(Fault.Of(SkiaReason.Unreadable, input))
            : Optional(Css.FromName(input)).Match(
                Some: static named => named,
                None: () => Try.lift(() => new Unicolour(Expanded(input))).Run().MapFail(error => Fault.Of(SkiaReason.Unreadable, input, inner: error))))
            .Map(color => ColorPicker.In(color, gamut));
    }

    private static string Expanded(string raw)
        => (raw.StartsWith('#') ? raw[1..] : raw) is { Length: 3 or 4 } digits && digits.All(char.IsAsciiHexDigit)
            ? string.Concat(digits.SelectMany(static digit => new string(digit, 2))) : raw;

    private static Option<Unicolour> Function(string name, string body, CultureInfo culture) {
        return body.Split('/').Select(static side => side.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)).ToArray() switch {
            [var coordinates] => Modern(coordinates, "1") || Legacy(body.Split(',', StringSplitOptions.TrimEntries)),
            [var coordinates, [var opacity]] => Modern(coordinates, opacity),
            _ => None,
        };

        Option<Unicolour> Modern(string[] coordinates, string opacity)
            => (name, coordinates) switch {
                ("COLOR", [var profile, var x, var y, var z]) => Profile(profile).Bind(syntax => Channels(syntax, x, y, z, opacity)),
                (_, [var x, var y, var z]) => Syntax(name).Bind(syntax => Channels(syntax, x, y, z, opacity)),
                _ => None,
            };

        Option<Unicolour> Legacy(string[] coordinates)
            => coordinates switch {
                [var x, var y, var z] => Modern([x, y, z], "1"),
                [var x, var y, var z, var opacity] => Syntax(name).Bind(syntax => Channels(syntax, x, y, z, opacity)),
                _ => None,
            };

        Option<Unicolour> Channels((ColourSpace Space, Configuration Gamut) syntax, string x, string y, string z, string alpha)
            => from first in ReadAxis(syntax.Space, x, 0).Filter(double.IsFinite)
               from second in ReadAxis(syntax.Space, y, 1).Filter(double.IsFinite)
               from third in ReadAxis(syntax.Space, z, 2).Filter(double.IsFinite)
               from opacity in Ratio(alpha, 1d)
               select new Unicolour(syntax.Gamut, syntax.Space, first, second, third, double.Clamp(opacity, 0d, 1d));

        static Option<(ColourSpace, Configuration)> Profile(string profile) => profile.ToUpperInvariant() switch {
            "SRGB" => (ColourSpace.Rgb, Configuration.Default),
            "SRGB-LINEAR" => (ColourSpace.RgbLinear, Configuration.Default),
            "DISPLAY-P3" => (ColourSpace.Rgb, s_p3),
            "A98-RGB" => (ColourSpace.Rgb, s_a98),
            "PROPHOTO-RGB" => (ColourSpace.Rgb, s_proPhoto),
            "REC2020" => (ColourSpace.Rgb, s_rec2020),
            "XYZ" or "XYZ-D65" => (ColourSpace.Xyz, Configuration.Default),
            "XYZ-D50" => (ColourSpace.Xyz, s_d50),
            _ => None,
        };

        static Option<(ColourSpace, Configuration)> Syntax(string function) => function switch {
            "RGB" or "RGBA" => (ColourSpace.Rgb255, Configuration.Default),
            "HSL" or "HSLA" => (ColourSpace.Hsl, Configuration.Default),
            "HSB" or "HSV" => (ColourSpace.Hsb, Configuration.Default),
            "HWB" => (ColourSpace.Hwb, Configuration.Default),
            "OKLAB" => (ColourSpace.Oklab, Configuration.Default),
            "OKLCH" => (ColourSpace.Oklch, Configuration.Default),
            "LAB" => (ColourSpace.Lab, s_d50),
            "LCH" => (ColourSpace.Lchab, s_d50),
            _ => None,
        };

        Option<double> ReadAxis(ColourSpace space, string token, int index)
            => (space, index) switch {
                (ColourSpace.Hsb or ColourSpace.Hsl or ColourSpace.Hwb, 0) or (ColourSpace.Oklch or ColourSpace.Lchab, 2) => Angle(token),
                (ColourSpace.Hsb or ColourSpace.Hsl or ColourSpace.Hwb, _) => Ratio(token, 1d).Map(static value => double.Clamp(value, 0d, 1d)),
                (ColourSpace.Rgb255, _) => Ratio(token, byte.MaxValue).Map(static value => double.Clamp(value, 0d, byte.MaxValue)),
                (ColourSpace.Oklch or ColourSpace.Oklab, 0) => Ratio(token, 1d).Map(static value => double.Clamp(value, 0d, 1d)),
                (ColourSpace.Lchab or ColourSpace.Lab, 0) => Ratio(token, 100d).Map(static value => double.Clamp(value, 0d, 100d)),
                (ColourSpace.Oklch, _) => Ratio(token, ColorChannels.OklabAxis).Map(static value => double.Max(0d, value)),
                (ColourSpace.Lchab, _) => Ratio(token, ColorChannels.LchChroma).Map(static value => double.Max(0d, value)),
                (ColourSpace.Lab, _) => Ratio(token, ColorChannels.LabAxis),
                (ColourSpace.Rgb or ColourSpace.RgbLinear or ColourSpace.Xyz, _) => Ratio(token, 1d),
                _ => Ratio(token, ColorChannels.OklabAxis),
            };

        Option<double> Ratio(string token, double basis)
            => token.EndsWith('%') ? Number(token[..^1]).Map(value => value * (basis / 100d)) : Number(token);

        Option<double> Angle(string token) => token.ToUpperInvariant() switch {
            [.. var amount, 'T', 'U', 'R', 'N'] => Number(amount).Map(static value => value * ColorChannels.Turn),
            [.. var amount, 'G', 'R', 'A', 'D'] => Number(amount).Map(static value => value * (ColorChannels.Turn / 400d)),
            [.. var amount, 'R', 'A', 'D'] => Number(amount).Map(double.RadiansToDegrees),
            [.. var amount, 'D', 'E', 'G'] => Number(amount),
            _ => Number(token),
        };

        Option<double> Number(string token)
            => string.Equals(token, "none", StringComparison.OrdinalIgnoreCase) ? Some(0d)
                : (double.TryParse(token, NumberStyles.Float, CultureInfo.InvariantCulture, out double value) || double.TryParse(token, NumberStyles.Float, culture, out value))
                    && double.IsFinite(value) ? Some(value) : None;
    }
}
