using System.Runtime.CompilerServices;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Media;

internal static class SkiaColors {
    private static readonly ConditionalWeakTable<RgbConfiguration, SKColorSpace> s_encoded = [];
    private static readonly ConditionalWeakTable<RgbConfiguration, SKColorSpace> s_linear = [];

    internal static SKColorSpace Srgb { get; } = SKColorSpace.CreateSrgb();
    private static SKColorSpace LinearSrgb { get; } = SKColorSpace.CreateSrgbLinear();

    private static readonly Seq<(Configuration Configuration, SKColorSpaceXyz Matrix, SKColorSpaceTransferFn Transfer)> s_profiles = [
        (new(RgbConfiguration.DisplayP3), SKColorSpaceXyz.DisplayP3, SKColorSpaceTransferFn.Srgb),
        (new(RgbConfiguration.Rec2020), SKColorSpaceXyz.Rec2020, SKColorSpaceTransferFn.Rec2020),
        (new(RgbConfiguration.A98), SKColorSpaceXyz.AdobeRgb, SKColorSpaceTransferFn.TwoDotTwo),
    ];

    private static readonly SKRuntimeColorFilterBuilder s_tint = SKRuntimeEffect.BuildColorFilter("""
        layout(color) uniform float4 tint;
        half4 main(half4 drawn) {
            return half4(tint.rgb, 1.0) * half(tint.a * float(drawn.a));
        }
        """);

    internal static bool IsStandard(Configuration gamut) => SamePrimaries(gamut.Rgb, RgbConfiguration.StandardRgb);

    internal static Configuration Gamut(SKColorSpaceXyz matrix)
        => s_profiles.Find(profile => matrix.Values.Zip(profile.Matrix.Values).All(static pair => float.Abs(pair.First - pair.Second) < 0.002f))
            .Map(static profile => profile.Configuration).IfNone(Configuration.Default);

    internal static SKColorSpace SpaceOf(Configuration gamut, bool linear = false)
        => IsStandard(gamut) ? linear ? LinearSrgb : Srgb
            : (linear ? s_linear : s_encoded).GetValue(gamut.Rgb, rgb =>
                s_profiles.Find(profile => SamePrimaries(profile.Configuration.Rgb, rgb))
                    .Map(profile => SKColorSpace.CreateRgb(linear ? SKColorSpaceTransferFn.Linear : profile.Transfer, profile.Matrix))
                    .IfNone(() => Custom(gamut, linear ? SKColorSpaceTransferFn.Linear : SKColorSpaceTransferFn.Srgb)));

    private static SKColorSpace Custom(Configuration source, SKColorSpaceTransferFn transfer) {
        Configuration d50 = new(source.Rgb, XyzConfiguration.D50);
        Xyz r = new Unicolour(d50, ColourSpace.RgbLinear, 1d, 0d, 0d).Xyz;
        Xyz g = new Unicolour(d50, ColourSpace.RgbLinear, 0d, 1d, 0d).Xyz;
        Xyz b = new Unicolour(d50, ColourSpace.RgbLinear, 0d, 0d, 1d).Xyz;
        return SKColorSpace.CreateRgb(transfer, new SKColorSpaceXyz((float)r.X, (float)g.X, (float)b.X, (float)r.Y, (float)g.Y, (float)b.Y, (float)r.Z, (float)g.Z, (float)b.Z));
    }

    internal static SKShader SolidShader(SKColorF extendedSrgb) => SKShader.CreateColor(extendedSrgb, Srgb);

    internal static SKImageFilter TintFilter(SKColorF extendedSrgb) {
        using SKShader tint = SolidShader(extendedSrgb);
        return SKImageFilter.CreateShader(tint);
    }

    internal static SKPaint Tagged(SKPaint paint, SKColorF color, SKColorSpace? space = null) {
        paint.SetColor(color, space ?? Srgb);
        return paint;
    }

    private static bool SamePrimaries(RgbConfiguration left, RgbConfiguration right)
        => (left.ChromaticityR, left.ChromaticityG, left.ChromaticityB, left.WhitePoint)
            == (right.ChromaticityR, right.ChromaticityG, right.ChromaticityB, right.WhitePoint);

    extension(SKColorF color) {
        internal Unicolour ToUnicolour() => new(ColourSpace.Rgb, color.Red, color.Green, color.Blue, color.Alpha);

        internal Unicolour ToUnicolour(Configuration gamut)
            => gamut == Configuration.Default ? color.ToUnicolour() : color.ToUnicolour().ConvertToConfiguration(gamut);

        internal double Contrast(SKColorF ground) => color.ToUnicolour().ContrastOver(ground.ToUnicolour());

        internal SKColorFilter Tinting() {
            using SKRuntimeEffectUniforms uniforms = new(s_tint.Effect) { ["tint"] = color };
            return s_tint.Effect.ToColorFilter(uniforms);
        }
    }
}

internal static class Unicolours {
    extension(Unicolour colour) {
        internal SKColorF ToSKColorF() {
            Rgb standard = (colour.Configuration == Configuration.Default ? colour : colour.ConvertToConfiguration(Configuration.Default)).Rgb;
            return new((float)standard.R, (float)standard.G, (float)standard.B, (float)colour.Alpha.A);
        }

        internal SKColorF Mapped(Configuration gamut) {
            Unicolour converted = colour.ConvertToConfiguration(gamut);
            RgbLinear linear = converted.RgbLinear;
            double peak = double.Max(linear.R, double.Max(linear.G, linear.B));
            double floor = double.Min(linear.R, double.Min(linear.G, linear.B));
            return (floor >= 0d, peak > 1d) switch {
                (true, _) => converted.ToSKColorF(),
                (false, true) => new Unicolour(gamut, ColourSpace.RgbLinear, linear.R / peak, linear.G / peak, linear.B / peak, colour.Alpha.A)
                    .MapToRgbGamut() is var mapped
                    ? new Unicolour(gamut, ColourSpace.RgbLinear, mapped.RgbLinear.R * peak, mapped.RgbLinear.G * peak, mapped.RgbLinear.B * peak, colour.Alpha.A).ToSKColorF()
                    : converted.ToSKColorF(),
                (false, false) => converted.MapToRgbGamut().ToSKColorF(),
            };
        }

        internal Unicolour WithAlpha(double alpha) => new(colour.Configuration, ColourSpace.Rgb, colour.Rgb.Tuple, alpha);

        internal double ContrastOver(Unicolour ground) {
            Unicolour opaque = ground.WithAlpha(1d);
            return colour.Blend(opaque, BlendMode.Normal).Contrast(opaque);
        }
    }
}
