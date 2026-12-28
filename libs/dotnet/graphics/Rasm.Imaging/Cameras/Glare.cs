using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LensDirt(float Coverage = 0.2f, int Seed = 0) {
    public ShortSideLength Scale { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.05f));

    public Picture Soil(PixelExtent extent, HashSeed seed) => new Picture.Generated(extent, new ProceduralField.Spectral(2d, Scale.Pixels(extent), Coverage, seed));
}

public sealed record Bloom([property: Range(0d, double.PositiveInfinity)] float DirtGain = 1f) : IEffect<Bloom>, IDomains<Bloom> {
    public static Seq<DomainRule<Bloom>> Domains { get; } = [
        DomainRule.Of(static (Bloom state) => state.Strength, static _ => Scale.Percent with { Usual = Some((0d, 0.25d)) }),
        DomainRule.Of(static (Bloom state) => state.Size, static _ => Scale.Percent with { High = double.PositiveInfinity, Usual = Some((0d, 1d)) }),
        DomainRule.Of(static (Bloom state) => state.Threshold, static _ => Scale.Free.Stepped(0.01d) with { Signed = true, Usual = Some((-4d, 4d)) }),
        DomainRule.Of(static (Bloom state) => state.Falloff, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 8d)) }),
    ];

    public static Bloom Default { get; } = new();

    [Display(Name = "Spread")]
    [Description("Reach of the outermost halo as a share of a picture's short side")]
    public ShortSideLength Size { get; init; } = ShortSideLength.Create(0.5f);
    [Range(0d, 1d)] public float Strength { get; init; } = 0.12f;
    public Option<LensDirt> Dirt { get; init; }
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    [Description("Stops above diffuse white where the bloom begins, or none for all light")]
    public Option<float> Threshold { get; init; }
    [Description("Stops lost with each doubling of halo radius")]
    [Range(0d, double.PositiveInfinity)] public float Falloff { get; init; } = 0.25f;
    [Description("Weight of the sharp core relative to the innermost halo")]
    [Range(0d, double.PositiveInfinity)] public float Core { get; init; } = 1f;
    public Unicolour Tint { get; init; } = new(ColourSpace.RgbLinear, 1d);
    [Range(0d, double.PositiveInfinity)] public float Knee { get; init; }
    [Description("Pyramid levels that suppress isolated bright samples before spreading their light")]
    [Range(0, int.MaxValue)]
    public int OutlierSuppressionLevels { get; init; } = ImageFilter.Bloom.InitialOutlierSuppressionLevels;

    public EffectNeeds Needs => Strength is 0f ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        PixelExtent extent = context.Extent;
        double support = double.Clamp(Size.Pixels(extent), 1d, int.Max(extent.Width, extent.Height));
        double octaves = double.Max(0d, double.Log2(support) - 1d);
        return Fault.Unless(Strength is >= 0f and <= 1f, ImagingReason.Range, Strength).Bind(_ =>
            context.Spread(input, From, Strength * (float)double.Min(1d, octaves), Threshold.Map(float.Exp2).IfNone(0f), Knee, (bright, size) =>
            from valid in Fault.Unless(Falloff is >= 0f and < float.PositiveInfinity && Core is >= 0f and < float.PositiveInfinity && DirtGain is >= 0f and < float.PositiveInfinity
                && OutlierSuppressionLevels >= 0, ImagingReason.Range, (Falloff, Core, DirtGain, OutlierSuppressionLevels))
            let levels = (int)double.Ceiling(octaves)
            let glow = new Picture.Filtered(bright, new ImageFilter.Bloom(levels, Core, Falloff) {
                Tint = context.Working.Linear(Tint).AsVector3(),
                OutermostWeight = levels is 1 ? 1f : (float)(1d + octaves - levels),
                OutlierSuppressionLevels = OutlierSuppressionLevels,
            })
            select Dirt.Fold<Picture>(glow, (light, dirt) => Glare.Dirt(light, dirt.Soil(size, context.Seeded(dirt.Seed)), DirtGain))));
    }
}

public sealed record VeilingGlare(
    [property: Description("Angular field of view from widest to narrowest")][property: Range(0d, 1d)] float Size = 0.5f) : IEffect<VeilingGlare>, IDomains<VeilingGlare> {
    public static Seq<DomainRule<VeilingGlare>> Domains { get; } = [
        DomainRule.Of(static (VeilingGlare state) => state.Size, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    public static VeilingGlare Default { get; } = new();

    [Description("Angle a frame's greater side spans at size 0")] public Angle Widest { get; init; } = Angle.FromDegrees(180);
    [Description("Angle a frame's greater side spans at size 1")] public Angle Narrowest { get; init; } = Angle.FromDegrees(10);
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    [Range(0d, 1d)] public float Strength { get; init; } = 1f;
    [Range(0d, double.PositiveInfinity)] public float Threshold { get; init; }
    [Range(0d, double.PositiveInfinity)] public float Knee { get; init; }

    public EffectNeeds Needs => Strength is 0f ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Spread(input, From, Strength, Threshold, Knee, (bright, size) =>
            new PointSpread.Veiling(double.Lerp((double)Widest.Degrees, (double)Narrowest.Degrees, double.Cbrt(Size)) / int.Max(size.Width, size.Height))
                .Convolved(bright, size, WrapMode.Black));
}

public sealed record StarGlare : IEffect<StarGlare>, IDomains<StarGlare> {
    public static Seq<DomainRule<StarGlare>> Domains { get; } = [
        DomainRule.Of(static (StarGlare state) => state.Radius, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 0.02d)) }),
    ];

    public static StarGlare Default { get; } = new();

    public static StarGlare Sparkle { get; } = Default with {
        Aperture = Iris.Create(4, double.Pi / 4d, 0d, 0d, 1d),
        From = new Coverage(
            CoverageSource.Peaks.Default,
            new CoverageLayer(new CoverageSource.Scattered(new Scatter(ShortSideLength.Create(0.06f), ShortSideLength.Create(0.06f)) {
                Density = 0.8f, Life = NodaTime.Duration.FromSeconds(1.2d),
            })) {
                Response = ResponseCurve.Validated([new UnitPoint(Fraction.MinValue, Fraction.Clamped(0.4f)), new UnitPoint(Fraction.MaxValue, Fraction.MaxValue)]).ThrowIfFail(),
            }),
        Radius = ShortSideLength.Create(0.003f),
        Recovery = 5f,
    };

    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d);
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(2d));
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;
    [Description("Stops of light that clipped highlights regain before they spread")] public float Recovery { get; init; }

    [Range(0d, 1d)] public float Strength { get; init; } = 1f;
    [Range(0d, 1d)] public float SpectralSpread { get; init; } = 1f;
    [Range(0d, double.PositiveInfinity)] public float Threshold { get; init; }
    [Range(0d, double.PositiveInfinity)] public float Knee { get; init; }

    private bool Dark => Strength is 0f || (float)Radius is 0f || Aperture.Obstruction is 1d;

    public EffectNeeds Needs => Dark ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Dark ? Option<EffectResult>.None : context.Spread(input, From, Strength, Threshold, Knee, (bright, size) =>
            Fault.Unless(SpectralSpread is >= 0f and <= 1f && float.IsFinite(Recovery), ImagingReason.Range, (SpectralSpread, Recovery))
                .Bind(_ => new PointSpread.Diffraction(Aperture, Radius.Pixels(size), context.Working, SpectralSpread)
                    .Convolved(bright.Exposed(Recovery), size, WrapMode.Black)), Radius.Pixels(context.Canvas));
}

public sealed record Ghosts(
    [property: Range(0d, double.PositiveInfinity)] float Threshold = 0.78f, [property: Range(0d, double.PositiveInfinity)] float Knee = 0.12f,
    [property: Range(0, int.MaxValue)] int Copies = 3, float Modulation = 0.25f) : IEffect<Ghosts>, IDomains<Ghosts> {
    public static Seq<DomainRule<Ghosts>> Domains { get; } = [
        DomainRule.Of(static (Ghosts state) => state.Modulation, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
        DomainRule.Of(static (Ghosts state) => state.Threshold, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 4d)) }),
    ];

    public static Ghosts Default { get; } = new();

    public ShortSideLength Softness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));
    public Iris Aperture { get; init; } = StarGlare.Default.Aperture;
    public float First { get; init; } = 2.13f;
    public float Last { get; init; } = -0.97f;
    [Description("Red and blue displacement as a share of distance from the optical axis")]
    public float ColorShift { get; init; } = 0.012f;
    [Description("Width of the last reflection relative to the first")]
    [Range(0d, double.PositiveInfinity)] public float Spread { get; init; } = 2f;
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;

    public EffectNeeds Needs => Copies is 0 || Aperture.Obstruction is 1d ? EffectNeeds.None : From.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Copies is 0 || Aperture.Obstruction is 1d ? Option<EffectResult>.None :
            from valid in Fault.Unless(
                Threshold is >= 0f and < float.PositiveInfinity && Knee is >= 0f and < float.PositiveInfinity
                && Modulation is >= 0f and <= 1f && Spread is >= 0f and < float.PositiveInfinity
                && float.IsFinite(First) && float.IsFinite(Last) && float.IsFinite(ColorShift),
                ImagingReason.Range, (Threshold, Knee, Modulation, Spread, First, Last, ColorShift))
            from masks in From.Masks(input, context)
            let bright = Glare.Bright(input, Threshold, Knee, masks)
            let radius = (float)Softness.Pixels(context.Canvas)
            from narrow in Bokeh.Uniform(bright, context.Extent, new BokehShape(Aperture), new VaryingNumber(radius), WrapMode.Black)
            from wide in Copies is 1 || Spread is 1f ? narrow : Bokeh.Uniform(bright, context.Extent, new BokehShape(Aperture), new VaryingNumber(radius * Spread), WrapMode.Black)
            select Some<EffectResult>(new EffectResult.Light(new Picture.Filtered(narrow, new ImageFilter.Ghosts(wide, Copies, First, Last, Modulation, ColorShift))));
}
