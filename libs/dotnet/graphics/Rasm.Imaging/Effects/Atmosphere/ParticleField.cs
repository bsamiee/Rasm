using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects.Atmosphere;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ParticleField(
    [property: Range(1, int.MaxValue)] int Layers = 4, float Evolution = 1.6f * (24f * 0.05f * 0.5f) / 3200f, float Depth = 4f,
    float DepthVariation = 1f, float Focus = 1f, float Fringe = 0f, float Fade = 0f, bool Covering = false, float Incandescence = 0f,
    float Twinkle = 0f, float TwinkleRate = 0f, int Seed = 0) : IEffect<ParticleField> {
    private static readonly ColorRamp s_snow = Ramps.Solid(new Wacton.Unicolour.Unicolour(Wacton.Unicolour.ColourSpace.RgbLinear, 0.8d));

    public static ParticleField Default { get; } = new();

    public static ParticleField Rain { get; } = Default with {
        Cells = new(ShortSideLength.Across(0.01f, PixelExtent.Reference), 0.5f, 2f * 0.2f, 0.5f, 1f, 0.5f),
        Heading = Angle.FromDegrees(-90),
        Speed = ShortSideLength.Across(2.5f, PixelExtent.Reference),
        Turbulence = None,
        Aperture = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d),
        Layer = GeneratedLayer.Default,
        Covering = true,
        Radiance = None,
    };

    public static ParticleField Snow { get; } = Rain with {
        Cells = new(ShortSideLength.Across(0.03f, PixelExtent.Reference), 0.5f, 2f * 0.3f, 0.6f, 1.3f, 0.6f),
        Speed = ShortSideLength.Across(0.3f, PixelExtent.Reference),
        Turbulence = ShortSideLength.Across(0.02f / 2f, PixelExtent.Reference),
        Colors = s_snow,
        Coating = s_snow,
    };

    public static ParticleField Sparks { get; } = Default with {
        Cells = Default.Cells with { Density = 0.3f, Size = 2f * 0.1f, Variation = 0.8f, Spread = 2.3f, Softness = 0.3f },
        Heading = Angle.FromDegrees(90),
        Speed = ShortSideLength.Across(0.4f, PixelExtent.Reference),
        Turbulence = ShortSideLength.Across(0.03f / 2f, PixelExtent.Reference),
        Emission = Blackbody.Default with { Cool = Temperature.FromKelvins(1000d) },
        Incandescence = 1f,
    };

    public static ParticleField CellRain { get; } = Default with {
        Covering = true,
        Radiance = None,
        Cells = Default.Cells with { Variation = 0f, Spread = 0f, Softness = 0f },
        Heading = Angle.FromDegrees(-90),
        Defocus = None,
        Aperture = Iris.Create(4, double.Pi / 4d, 0d, 0d, 1d),
    };

    public static ParticleField Starfield { get; } = Rain with {
        Cells = new(ShortSideLength.Across(0.005f, PixelExtent.Reference), 0.12f, 2f * 0.1f, 0.5f, 4f, 1f),
        Layers = 1,
        Depth = 1f,
        Speed = 0f,
        Defocus = None,
        Emission = new(Temperature.FromKelvins(3000d), Temperature.FromKelvins(12_000d)),
        Incandescence = 1f,
        Layer = GeneratedLayer.Added,
        Covering = false,
        Radiance = 0f,
    };

    public PointCells Cells { get; init; } = new(ShortSideLength.Across(1f / 2f / 10f, PixelExtent.Reference), 1f, 2f * 0.2f, 0.5f, 1f, 1f / 1.8f);
    public Angle Heading { get; init; } = Angle.FromRadians(double.Atan2(0.5d, 0.4d));
    public float Speed { get; init; } = 24f * 0.05f * 0.5f * float.Hypot(0.4f, 0.5f) * ShortSideLength.Across(1f / 2f, PixelExtent.Reference);
    public NoiseBasis Basis { get; init; } = NoiseBasis.Perlin.Default;
    public ShortSideLength Eddy { get; init; } = ShortSideLength.Across(1f / 2f / 1.6f, PixelExtent.Reference);
    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d);
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.FromSeconds(0.5d / 24d);
    public ColorRamp Colors { get; init; } = Ramps.White;
    public ColorRamp Coating { get; init; } = Ramps.White;
    public Blackbody Emission { get; init; } = Blackbody.Default;
    public GeneratedLayer Layer { get; init; } = GeneratedLayer.Added with { Exposure = 2f };
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Option<ShortSideLength> Turbulence { get; init; } = ShortSideLength.Across(0.12f / 2f / 2f, PixelExtent.Reference);
    public Option<ShortSideLength> Defocus { get; init; } = ShortSideLength.Across(0.01f, PixelExtent.Reference);
    public Option<float> Radiance { get; init; } = 0f;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (Cells.IsEmpty, Layers, Aperture.Obstruction, Covering || Radiance.IsSome) switch {
            (false, >= 1, not 1d, true) => (RampTable.Of(Colors, context.Working, RampSampling.Endpoint), RampTable.Of(Coating, context.Working, RampSampling.Endpoint))
                .Apply((colors, coating) => Some(Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Particles(
                    Cells, Layers, Heading, Speed, Basis, Eddy, Evolution, Depth, DepthVariation, Focus, Aperture, Fringe, Shutter.TotalSeconds, Fade, Covering, colors, coating,
                    Emission.Glow(context.Working), Incandescence, Twinkle, TwinkleRate, Turbulence.Share, Defocus.Share, Radiance, Clock.At(context).TotalSeconds,
                    HashSeed.Of(NoiseStream.ParticleField, Seed), context.Integration, context.Encoding)))))
                .As(),
            _ => Option<PixelPass>.None,
        };
}
