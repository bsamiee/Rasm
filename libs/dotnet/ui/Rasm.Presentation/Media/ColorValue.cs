using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Presentation.Media;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ColorValue {

    // --- [FACTS]

    public Fraction Alpha { get; init; } = Fraction.MaxValue;
    public Option<ColorValue> Fallback { get; init; }

    public Option<Unicolour> Literal
        => (this switch {
            Fixed { Color: var color } => Some(color),
            Mixed mixed => from start in mixed.From.Literal
                           from end in mixed.To.Literal
                           select start.Mix(end, mixed.Space, (float)mixed.Amount, mixed.Turn),
            Contrasting contrasting => from over in contrasting.Over.Literal
                                       from candidates in contrasting.Candidates.Traverse(static candidate => candidate.Literal).As()
                                       from strongest in Optional(candidates.MaxBy(candidate => candidate.ContrastOver(over)))
                                       select strongest,
            Relative relative => relative.From.Literal.Map(relative.Shifted),
            Ground or Ink or Fill or Hue or Current or Data => None,
        } || Fallback.Bind(static fallback => fallback.Literal))
            .Map(color => color.WithAlpha(color.Alpha.A * (float)Alpha));

    // --- [CASES]

    public sealed record Fixed(Unicolour Color) : ColorValue;

    public sealed record Ground : ColorValue;

    public sealed record Ink(Styling.Ink Level) : ColorValue;

    public sealed record Fill(Option<StyleState> Tone = default) : ColorValue;

    public sealed record Hue(PaletteHue Of) : ColorValue;

    public sealed record Current(Channel Channel) : ColorValue {
        public Option<StyleState> State { get; init; }
    }

    public sealed record Data : ColorValue;

    public sealed record Mixed(ColorValue From, ColorValue To, Fraction Amount) : ColorValue {
        public ColourSpace Space { get; init; } = ColourSpace.Oklab;
        public HueSpan Turn { get; init; } = HueSpan.Shorter;
    }

    public sealed record Contrasting(ColorValue Over, Seq<ColorValue> Candidates) : ColorValue;

    public sealed record Relative(ColorValue From, ColourSpace Space) : ColorValue {
        public Vector256<double> Scale { get; init; } = Vector256<double>.One;
        public Vector256<double> Offset { get; init; }

        internal Unicolour Shifted(Unicolour origin) {
            (double first, double second, double third) = origin.GetRepresentation(Space);
            Vector256<double> channels = Vector256.Create(first, second, third, origin.Alpha.A);
            Vector256<double> shifted = Vector256.FusedMultiplyAdd(Vector256.ConditionalSelect(Vector256.IsNaN(channels), Vector256<double>.Zero, channels), Scale, Offset);
            return new(origin.Configuration, Space, shifted[0], shifted[1], shifted[2], double.Clamp(shifted[3], 0d, 1d));
        }
    }
}

public sealed record DataSeries(uint Ordinal) {
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
}

public sealed record Stop(ColorValue Color, Fraction At);

internal sealed record ColorBoundary {
    private static readonly Configuration s_displayP3 = new(RgbConfiguration.DisplayP3);
    private static readonly Configuration s_rec2020 = new(RgbConfiguration.Rec2020);
    private static readonly Configuration s_a98 = new(RgbConfiguration.A98);

    private readonly float[] _srgbToWorking;

    private ColorBoundary(SKColorSpace destination, SKColorType precision, float headroom, SKColorSpaceXyz toXyzD50, SKColorSpaceTransferFn transfer) {
        (Destination, Precision, Headroom, ToXyzD50, Transfer) = (destination, precision, float.Max(1f, headroom), toXyzD50, transfer);
        InverseTransfer = transfer.Invert();
        SrgbToWorking = SKColorSpaceXyz.Concat(toXyzD50.Invert(), SKColorSpaceXyz.Srgb);
        _srgbToWorking = SrgbToWorking.Values;
        WorkingToSrgb = SKColorSpaceXyz.Concat(SKColorSpaceXyz.Srgb.Invert(), toXyzD50);
        IsSrgb = SKColorSpace.Equal(destination, SkiaColors.Srgb);
        IsLinear = destination.GammaIsLinear;
        IsWideGamut = !IsSrgb && !SKColorSpace.Equal(destination, SkiaColors.LinearSrgb);
        float[] rows = toXyzD50.Values;
        float weight = rows[3] + rows[4] + rows[5];
        Luma = weight > 1e-5f ? new Vector3(rows[3] / weight, rows[4] / weight, rows[5] / weight) : FilterFunction.s_luma;
        Primaries = [rows[0], rows[3], rows[6], rows[1], rows[4], rows[7], rows[2], rows[5], rows[8]];
        float[] back = WorkingToSrgb.Values;
        WorkingToSrgbMatrix = [back[0], back[3], back[6], back[1], back[4], back[7], back[2], back[5], back[8]];
        Configuration = Close(toXyzD50, SKColorSpaceXyz.DisplayP3) ? s_displayP3
            : Close(toXyzD50, SKColorSpaceXyz.Rec2020) ? s_rec2020
            : Close(toXyzD50, SKColorSpaceXyz.AdobeRgb) ? s_a98
            : Configuration.Default;
    }

    internal static ColorBoundary Srgb { get; } = Of(SkiaColors.Srgb, SKColorType.Rgba8888, 1f);

    internal SKColorSpace Destination { get; }
    internal SKColorType Precision { get; }
    internal float Headroom { get; }
    internal SKColorSpaceXyz ToXyzD50 { get; }
    internal SKColorSpaceTransferFn Transfer { get; }
    internal SKColorSpaceTransferFn InverseTransfer { get; }
    internal SKColorSpaceXyz SrgbToWorking { get; }
    internal SKColorSpaceXyz WorkingToSrgb { get; }
    internal bool IsSrgb { get; }
    internal bool IsLinear { get; }
    internal bool IsWideGamut { get; }
    internal bool NeedsExtendedLayer => Headroom > 1f || Precision is SKColorType.RgbaF16 or SKColorType.RgbaF32 || IsWideGamut || IsLinear;
    internal Vector3 Luma { get; }
    internal float[] Primaries { get; }
    internal float[] WorkingToSrgbMatrix { get; }
    internal Configuration Configuration { get; }

    internal static ColorBoundary Of(SKColorSpace? space, SKColorType precision, float headroom = 1f) {
        SKColorSpace resolved = space ?? SkiaColors.Srgb;
        SKColorSpaceXyz xyz = resolved.ToColorSpaceXyz(out SKColorSpaceXyz matrix) ? matrix : SKColorSpaceXyz.Srgb;
        SKColorSpaceTransferFn transfer = resolved.GetNumericalTransferFunction(out SKColorSpaceTransferFn fn) ? fn : SKColorSpaceTransferFn.Srgb;
        return new(resolved, precision, headroom, xyz, transfer);
    }

    internal SKColorF ToWorking(SKColorF extendedSrgb) {
        if (IsSrgb) return extendedSrgb;
        SKColorSpaceTransferFn srgb = SKColorSpaceTransferFn.Srgb;
        float lr = Signed(srgb, extendedSrgb.Red);
        float lg = Signed(srgb, extendedSrgb.Green);
        float lb = Signed(srgb, extendedSrgb.Blue);
        float[] m = _srgbToWorking;
        float wr = m[0] * lr + m[1] * lg + m[2] * lb;
        float wg = m[3] * lr + m[4] * lg + m[5] * lb;
        float wb = m[6] * lr + m[7] * lg + m[8] * lb;
        return new(Signed(InverseTransfer, wr), Signed(InverseTransfer, wg), Signed(InverseTransfer, wb), extendedSrgb.Alpha);
    }

    private static float Signed(SKColorSpaceTransferFn fn, float value) => float.CopySign(fn.Transform(float.Abs(value)), value);

    private static bool Close(SKColorSpaceXyz left, SKColorSpaceXyz right) {
        float[] a = left.Values;
        float[] b = right.Values;
        return Enumerable.Range(0, 9).All(index => float.Abs(a[index] - b[index]) < 0.002f);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SkiaColors {
    private static readonly ConditionalWeakTable<RgbConfiguration, SKColorSpace> s_encoded = [];
    private static readonly ConditionalWeakTable<RgbConfiguration, SKColorSpace> s_linear = [];

    internal static SKColorSpace Srgb { get; } = SKColorSpace.CreateSrgb();
    internal static SKColorSpace LinearSrgb { get; } = SKColorSpace.CreateSrgbLinear();
    internal static SKColorSpace DisplayP3 { get; } = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Srgb, SKColorSpaceXyz.DisplayP3);
    internal static SKColorSpace Rec2020 { get; } = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Rec2020, SKColorSpaceXyz.Rec2020);
    internal static SKColorSpace AdobeRgb { get; } = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.TwoDotTwo, SKColorSpaceXyz.AdobeRgb);

    private static readonly SKRuntimeColorFilterBuilder s_tint = SKRuntimeEffect.BuildColorFilter("""
        layout(color) uniform float4 tint;
        half4 main(half4 drawn) {
            return half4(tint.rgb, 1.0) * half(tint.a * float(drawn.a));
        }
        """);

    internal static SKColorSpace SpaceOf(Configuration gamut, bool linear = false)
        => (linear ? s_linear : s_encoded).GetValue(gamut.Rgb, rgb => {
            SKColorSpaceTransferFn transfer = linear ? SKColorSpaceTransferFn.Linear : SKColorSpaceTransferFn.Srgb;
            return SamePrimaries(rgb, RgbConfiguration.StandardRgb) ? linear ? LinearSrgb : Srgb
                : SamePrimaries(rgb, RgbConfiguration.DisplayP3) ? linear ? SKColorSpace.CreateRgb(transfer, SKColorSpaceXyz.DisplayP3) : DisplayP3
                : SamePrimaries(rgb, RgbConfiguration.Rec2020) ? linear ? SKColorSpace.CreateRgb(transfer, SKColorSpaceXyz.Rec2020) : Rec2020
                : SamePrimaries(rgb, RgbConfiguration.A98) ? linear ? SKColorSpace.CreateRgb(transfer, SKColorSpaceXyz.AdobeRgb) : AdobeRgb
                : Custom(gamut, transfer);

            static SKColorSpace Custom(Configuration source, SKColorSpaceTransferFn fn) {
                Configuration d50 = new(source.Rgb, XyzConfiguration.D50);
                Xyz r = new Unicolour(d50, ColourSpace.RgbLinear, 1d, 0d, 0d).Xyz;
                Xyz g = new Unicolour(d50, ColourSpace.RgbLinear, 0d, 1d, 0d).Xyz;
                Xyz b = new Unicolour(d50, ColourSpace.RgbLinear, 0d, 0d, 1d).Xyz;
                return SKColorSpace.CreateRgb(fn, new SKColorSpaceXyz((float)r.X, (float)g.X, (float)b.X, (float)r.Y, (float)g.Y, (float)b.Y, (float)r.Z, (float)g.Z, (float)b.Z));
            }
        });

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
