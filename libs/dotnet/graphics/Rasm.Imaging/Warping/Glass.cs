using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json.Serialization;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Glass(
    float Strength = 0.06f,
    [property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float RefractiveIndex = 1.5f,
    [property: Description("Fractional change of refraction between green and either end of the spectrum")] float Dispersion = 0f, int Seed = 0) : IEffect<Glass>, IDomains<Glass> {
    public static Seq<DomainRule<Glass>> Domains { get; } = [
        DomainRule.Of(static (Glass state) => state.Strength, static _ => Scale.Free with { Usual = Some((0d, 2d)) }),
    ];

    public GlassSurface Texture { get; init; } = GlassSurface.Raindrops.Default;
    public ShortSideLength Pitch { get; init; } = ShortSideLength.Create(0.085f);
    public ShortSideLength Smoothness { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1.5d));
    public Option<Iris> Aperture { get; init; }
    public Option<ShortSideLength> Blur { get; init; } = Some(ShortSideLength.Create(PixelExtent.Reference.Share(1.2d)));
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static Glass Default { get; } = new();
    public static EffectLook<Glass> WetGlass { get; } = new(nameof(WetGlass), Default with {
        Aperture = Some(Defocus.Default.Aperture),
        Blur = Some(Defocus.Default.Radius.Value),
    }) { Where = Coverage.Banks };

    public EffectNeeds Needs
        => Texture is GlassSurface.Raindrops { Elements.IsEmpty: false } rain
            ? rain.Fall is 0f ? rain.Elements.Timed(Clock) : rain.Elements.Needs + Clock.Needs
            : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Texture switch {
            GlassSurface.Raindrops { Elements.IsEmpty: true } => Option<EffectResult>.None,
            not GlassSurface.Raindrops when Strength is 0f && Blur.IsNone => Option<EffectResult>.None,
            _ when (float)Pitch is 0f => Fault.Of(ImagingReason.Range, Pitch),
            _ when RefractiveIndex is not (> 0f and < float.PositiveInfinity) || !float.IsFinite(Dispersion) => Fault.Of(ImagingReason.Range, (RefractiveIndex, Dispersion)),
            GlassSurface.Raindrops or GlassSurface.Blocks or GlassSurface.Canvas or GlassSurface.Frosted or GlassSurface.TinyLens =>
                from drops in Texture is GlassSurface.Raindrops rain
                    ? context.Scattered<Glass>(input, rain.Elements with { Seed = rain.Elements.Seed ^ Seed }, Clock.At(context).Held,
                            reach: rain.Trails > 0f ? rain.Length : 1f)
                        .Map(placed => {
                            (double sine, double cosine) = double.SinCos(rain.Direction.Radians);
                            return Some(placed with { Travel = new Vector2((float)cosine, (float)-sine) * (rain.Fall * (float)placed.Time) });
                        })
                    : Option<PointScatter>.None
                let surface = context.Field(new ProceduralField.Surface(Texture, Pitch, HashSeed.Of<Glass>(Seed), drops))
                let sigma = Smoothness.Pixels(context.Extent)
                let pitch = drops.Map(static placed => placed.Size.Value).IfNone((float)Pitch) * context.Extent.ShortSide
                let gain = Matrix3x2.CreateScale(-Strength * pitch * context.Extent.ShortSide / 8f)
                from light in Blur.Map(length => length.Pixels(context.Extent)).IfNone(0d) switch {
                    0d => input,
                    var radius => Aperture.Match(
                        Some: iris => Bokeh.Uniform(input, context.Extent, new BokehShape(iris), new VaryingNumber((float)radius), Sampler.Across),
                        None: () => new PixelPass.Filtered(input, new ImageFilter.Gaussian(radius, Sampler.Across))),
                }
                select Some<EffectResult>(new EffectResult.Movement(new CoordinateMap.Gradient(
                    sigma > 0d ? new PixelPass.Filtered(surface, new ImageFilter.Gaussian(sigma, WrapMode.Clamp)) : surface,
                    gain, Sampler) {
                    Plane = Some(surface), Light = Some(light), Refraction = 1f - 1f / RefractiveIndex, Dispersion = Dispersion,
                })),
        };
}

[JsonDerivedType(typeof(Raindrops), nameof(Raindrops))]
[JsonDerivedType(typeof(Blocks), nameof(Blocks))]
[JsonDerivedType(typeof(Canvas), nameof(Canvas))]
[JsonDerivedType(typeof(Frosted), nameof(Frosted))]
[JsonDerivedType(typeof(TinyLens), nameof(TinyLens))]
public closed record GlassSurface {
    public sealed record Raindrops(
        Scatter Elements,
        [property: Description("Fall in short sides per second")] float Fall = 0.015f,
        [property: Range(0f, 1f)] float Variation = 0.3f,
        [property: Range(0f, 1f)] float Softness = 0.15f,
        float Lens = 2f,
        [property: Range(0f, 1f)] float Trails = 0.3f,
        [property: Description("Trail length in drop radii")][property: Range(1f, float.MaxValue)] float Length = 2.5f) : GlassSurface {
        public Angle Direction { get; init; } = Angle.FromDegrees(-90);

        public static Raindrops Default { get; } = new(new Scatter(ShortSideLength.Create(0.027f), ShortSideLength.Create(0.0045f)) {
            Density = 0.7f, Levels = 3, Sizes = Distribution.PerLevel(1f, 3), Evenness = 0.3f, Life = Some(NodaTime.Duration.FromSeconds(6)),
        });
    }

    public sealed record Blocks : GlassSurface;

    public sealed record Canvas : GlassSurface;

    public sealed record Frosted(Octaves Octaves) : GlassSurface;

    public sealed record TinyLens : GlassSurface;
}
