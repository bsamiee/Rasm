using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Editing.Values;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Media;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ColorBoundary {
    internal static ColorBoundary Srgb { get; } = Of(SkiaColors.Srgb, SKColorType.Rgba8888, 1f);

    internal SKColorSpace Destination { get; }
    internal float Headroom { get; }
    internal bool IsLinear { get; }
    internal bool PreservesExtendedRange { get; }
    internal bool NeedsExtendedLayer { get; }
    internal Vector3 Luma { get; }
    internal ReadOnlyMemory<float> Primaries { get; }
    internal Configuration Configuration { get; }
    internal Option<ColourSpace> Encoding { get; }

    private ColorBoundary(SKColorSpace destination, SKColorType precision, float headroom, SKColorSpaceXyz primaries) {
        Destination = destination;
        Headroom = headroom is > 1f and < float.PositiveInfinity ? headroom : 1f;
        IsLinear = destination.GammaIsLinear;
        PreservesExtendedRange = Headroom > 1f || precision is SKColorType.Bgr101010xXR or SKColorType.Bgra10101010XR
            or SKColorType.RgbaF16 or SKColorType.RgbF16F16F16x or SKColorType.RgbaF32;
        NeedsExtendedLayer = PreservesExtendedRange || !destination.IsSrgb
            || precision is SKColorType.Rgba1010102 or SKColorType.Bgra1010102 or SKColorType.Rgb101010x or SKColorType.Bgr101010x;
        Configuration = SkiaColors.GamutOf(destination, primaries);
        Encoding = SkiaColors.Matches(destination, primaries, SkiaColors.SpaceOf(Configuration)) ? Some(IsLinear ? ColourSpace.RgbLinear : ColourSpace.Rgb) : None;
        float[] xyz = primaries.Values;
        Primaries = (float[])[xyz[0], xyz[3], xyz[6], xyz[1], xyz[4], xyz[7], xyz[2], xyz[5], xyz[8]];
        Luma = new(Luminance(1d, 0d, 0d), Luminance(0d, 1d, 0d), Luminance(0d, 0d, 1d));

        float Luminance(double red, double green, double blue) => (float)new Unicolour(Configuration, ColourSpace.RgbLinear, red, green, blue).RelativeLuminance;
    }

    internal static ColorBoundary Of(SKColorSpace space, SKColorType precision, float headroom)
        => new(space, precision, headroom, space.ToColorSpaceXyz(out SKColorSpaceXyz matrix) ? matrix : SKColorSpaceXyz.Srgb);

    internal SKColorF ToWorking(Unicolour color)
        => Encoding.Filter(_ => color.Configuration == Configuration).Match(
            Some: encoding => {
                (double red, double green, double blue) = color.GetRepresentation(encoding);
                return new((float)red, (float)green, (float)blue, (float)color.Alpha.A);
            },
            None: () => ToWorking(color.ToSKColorF()));

    internal SKColorF ToWorking(SKColorF color) {
        return Destination.IsSrgb ? color : Converted();

        SKColorF Converted() {
            SKImageInfo source = new(1, 1, SKColorType.RgbaF32, SKAlphaType.Unpremul, SkiaColors.Srgb);
            using SKData buffer = SKData.Create(2 * source.RowBytes);
            Span<SKColorF> pixels = MemoryMarshal.Cast<byte, SKColorF>(buffer.Span);
            pixels[0] = color;
            using SKPixmap pixel = new(source, buffer.Data, source.RowBytes);
            return pixel.ReadPixels(source.WithColorSpace(Destination), buffer.Data + source.RowBytes, source.RowBytes) ? pixels[1] : color;
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SkiaColors {
    private const double Toe = 1d / 4096d;
    private const int RoundTrip = 6;
    private static readonly float[] s_probes = [1f / 64f, 0.05f, 0.25f, 0.5f, 0.75f];
    private static readonly ConditionalWeakTable<RgbConfiguration, SKColorSpace> s_fitted = [];

    internal static SKColorSpace Srgb { get; } = SKColorSpace.CreateSrgb();

    private static readonly Seq<(Configuration Gamut, SKColorSpace Space)> s_profiles = [
        (Configuration.Default, Srgb),
        (new(RgbConfiguration.DisplayP3), SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Srgb, SKColorSpaceXyz.DisplayP3)),
        (new(RgbConfiguration.Rec2020), SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Rec2020, SKColorSpaceXyz.Rec2020)),
        (new(RgbConfiguration.Rec2100Pq), SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Pq, SKColorSpaceXyz.Rec2020)),
        (new(RgbConfiguration.Rec2100Hlg), SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Hlg, SKColorSpaceXyz.Rec2020)),
    ];

    private static readonly SKRuntimeEffect s_tint = SKRuntimeEffect.CreateColorFilter("""
        layout(color) uniform float4 tint;
        uniform int mask;
        half4 main(half4 drawn) {
            float alpha = float(drawn.a);
            float3 coverage = mask != 0 ? float3(alpha) : float3(drawn.rgb);
            return half4(float4(tint.rgb * coverage, alpha) * tint.a);
        }
        """, out _);

    internal static bool ExceedsSrgb(Configuration gamut) {
        RgbConfiguration standard = RgbConfiguration.StandardRgb;
        RgbConfiguration rgb = gamut.Rgb;
        return Outside(rgb.ChromaticityR) || Outside(rgb.ChromaticityG) || Outside(rgb.ChromaticityB);

        bool Outside(Chromaticity at) => Side(standard.ChromaticityR, standard.ChromaticityG, at) < 0d
            || Side(standard.ChromaticityG, standard.ChromaticityB, at) < 0d
            || Side(standard.ChromaticityB, standard.ChromaticityR, at) < 0d;

        static double Side(Chromaticity start, Chromaticity end, Chromaticity at)
            => (end.X - start.X) * (at.Y - start.Y) - (end.Y - start.Y) * (at.X - start.X);
    }

    internal static bool Matches(SKColorSpace space, SKColorSpaceXyz primaries, SKColorSpace profile)
        => SKColorSpace.Equal(space, profile) || (space.GammaIsLinear && profile.ToColorSpaceXyz() == primaries);

    internal static Configuration GamutOf(SKColorSpace space, SKColorSpaceXyz primaries)
        => s_profiles.Find(profile => Matches(space, primaries, profile.Space))
            .Map(static profile => profile.Gamut)
            .IfNone(() => {
                SKColorSpaceTransferFn decode = space.GetNumericalTransferFunction(out SKColorSpaceTransferFn curve) ? curve : SKColorSpaceTransferFn.Srgb;
                SKColorSpaceTransferFn encode = decode.Invert();
                float[] xyz = primaries.Values;
                (Chromaticity red, Chromaticity green, Chromaticity blue) = (At(0), At(1), At(2));
                return Finite(red) && Finite(green) && Finite(blue)
                    ? new(new RgbConfiguration(red, green, blue, new WhitePoint(
                        (double)xyz[0] + xyz[1] + xyz[2], (double)xyz[3] + xyz[4] + xyz[5], (double)xyz[6] + xyz[7] + xyz[8]),
                        light => encode.Transform((float)light), sample => decode.Transform((float)sample)))
                    : Configuration.Default;

                Chromaticity At(int column) {
                    double total = (double)xyz[column] + xyz[column + 3] + xyz[column + 6];
                    return new(xyz[column] / total, xyz[column + 3] / total);
                }

                static bool Finite(Chromaticity at) => double.IsFinite(at.X) && double.IsFinite(at.Y) && at.Y is not 0d;
            });

    internal static SKColorSpace SpaceOf(Configuration gamut)
        => s_profiles.Find(profile => ReferenceEquals(profile.Gamut.Rgb, gamut.Rgb)).Map(static profile => profile.Space)
            .IfNone(() => s_fitted.GetValue(gamut.Rgb, static rgb => {
                double gamma = -double.Log2(rgb.ToLinear(0.5d, DynamicRange.High));
                double slope = rgb.ToLinear(Toe, DynamicRange.High) / Toe;
                SKColorSpaceTransferFn power = new((float)gamma, 1f, 0f, (float)slope, (float)double.Pow(slope, 1d / (gamma - 1d)), 0f, 0f);
                SKColorSpaceTransferFn transfer = Seq(SKColorSpaceTransferFn.Linear, SKColorSpaceTransferFn.Srgb, SKColorSpaceTransferFn.Rec2020, power)
                    .MinBy(curve => s_probes.Sum(probe => double.Abs(rgb.ToLinear(probe, DynamicRange.High) - curve.Transform(probe))));
                SKColorSpacePrimaries primaries = new(
                    (float)rgb.ChromaticityR.X, (float)rgb.ChromaticityR.Y, (float)rgb.ChromaticityG.X, (float)rgb.ChromaticityG.Y,
                    (float)rgb.ChromaticityB.X, (float)rgb.ChromaticityB.Y, (float)rgb.WhitePoint.Chromaticity.X, (float)rgb.WhitePoint.Chromaticity.Y);
                return Optional(SKColorSpace.CreateRgb(transfer, primaries.ToColorSpaceXyz())).IfNone(Srgb);
            }));

    internal static SKPaint Tagged(SKPaint paint, SKColorF color) {
        paint.SetColor(color, Srgb);
        return paint;
    }

    extension(SKColorF color) {
        internal Unicolour ToUnicolour() => new(ColourSpace.Rgb, color.Red, color.Green, color.Blue, color.Alpha);

        internal Unicolour ToUnicolour(Configuration gamut)
            => gamut == Configuration.Default ? color.ToUnicolour() : color.ToUnicolour().ConvertToConfiguration(gamut);

        internal double Contrast(SKColorF ground) => color.ToUnicolour().ContrastOver(ground.ToUnicolour());

        internal SKColorFilter Tinting(bool mask = true) {
            using SKRuntimeEffectUniforms uniforms = new(s_tint) { ["tint"] = color, [nameof(mask)] = mask ? 1 : 0 };
            return s_tint.ToColorFilter(uniforms);
        }
    }

    extension(Unicolour colour) {
        internal SKColorF ToSKColorF() {
            Rgb standard = (colour.Configuration == Configuration.Default ? colour : colour.ConvertToConfiguration(Configuration.Default)).Rgb;
            return new((float)standard.R, (float)standard.G, (float)standard.B, (float)colour.Alpha.A);
        }

        internal SKColorF Mapped(Configuration gamut) => colour.GamutMapped(gamut).ToSKColorF();

        internal Unicolour GamutMapped(Configuration gamut) {
            Unicolour converted = colour.Configuration == gamut ? colour : colour.ConvertToConfiguration(gamut);
            RgbLinear linear = converted.RgbLinear;
            double peak = double.Max(1d, double.Max(linear.R, double.Max(linear.G, linear.B)));
            return (double.Round(double.Min(linear.R, double.Min(linear.G, linear.B)), RoundTrip, MidpointRounding.ToEven) >= 0d, double.IsFinite(peak)) switch {
                (true, _) => converted,
                (false, true) => Scaled(Scaled(linear, 1d / peak).MapToRgbGamut().RgbLinear, peak),
                (false, false) => converted.MapToRgbGamut(),
            };

            Unicolour Scaled(RgbLinear light, double factor)
                => new(gamut, ColourSpace.RgbLinear, light.R * factor, light.G * factor, light.B * factor, colour.Alpha.A);
        }

        internal double ContrastOver(Unicolour ground) {
            Unicolour opaque = ground.Alpha.A is 1d ? ground : ground.WithAlpha(1d);
            return (colour.Alpha.A is 1d ? colour : colour.Blend(opaque, BlendMode.Normal)).Contrast(opaque);
        }
    }
}
