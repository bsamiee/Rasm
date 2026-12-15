using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Atmosphere;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Fog : IEffect<Fog> {
    private static readonly Unicolour s_gray = new(ColourSpace.Rgb, 0.85098d);

    public sealed record Veil : Fog {
        public Unicolour Color { get; init; } = s_gray;
    }

    public sealed record Depth(float Variation = 0f, int Seed = 0) : Fog {
        [Description("Distance where fog begins")] public Length Start { get; init; }
        [Description("Distance over which light through fog falls to 1/e")] public Length Attenuation { get; init; } = Length.FromFeet(100);
        [Description("Distance past which fog stops")] public Option<Length> Cutoff { get; init; }
        public NoiseSource Noise { get; init; } =
            NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, Octaves.Create(4f, 0.2f, 2f), 0f, Fractal.Fbm, 0f, 1f)) };
        public ColorRamp Colors { get; init; } = Ramps.Solid(s_gray);
        public EffectClock Clock { get; init; } = EffectClock.Default;
    }

    public static Fog Default { get; } = new Depth();
    public static Fog Haze { get; } = new Veil {
        Color = new(ColourSpace.RgbLinear, Metering.MiddleGray),
        Amount = 0.35f,
        Diffusion = ShortSideLength.Across(0.75f, PixelExtent.Reference),
    };

    [Range(0d, 1d)] public float Amount { get; init; } = 1f;
    public Option<ShortSideLength> Diffusion { get; init; }
    public GeneratedLayer Layer { get; init; } = GeneratedLayer.Default;

    public EffectNeeds Needs
        => this switch {
            Veil => EffectNeeds.None,
            Depth depth => new EffectNeeds { Guides = [GuideRole.Depth] } + depth.Clock.Needs,
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (this switch {
            Veil { Color: var color } => context.Associated([context.Working.Linear(color)])
                .Map(texel => Some<PixelPass>(new PixelPass.Filtered(texel, new ImageFilter.Scale(context.Extent, Sampling.Nearest)))),
            Depth depth => RampTable.Of(depth.Colors, context.Working, RampSampling.Endpoint).Map(colors => context.Camera.Bind(camera => context.Guide(GuideRole.Depth).Map(PixelPass (guide) =>
                new PixelPass.Generated(context.Extent, new ProceduralField.Fog(
                    camera.Lens, guide, colors, context.Encoding, depth.Noise, depth.Variation, depth.Clock.At(context).TotalSeconds, FieldPlacement.Default.Frame(context.Extent),
                    HashSeed.Of(NoiseStream.Fog, depth.Seed), new Extinction((float)depth.Start.Meters, (float)depth.Attenuation.Meters, depth.Cutoff.Map(static cutoff => (float)cutoff.Meters))))))),
        }).Map(layer => layer.Map(held => Layer.Over(
            input,
            Diffusion.Fold(held, (veiled, radius) => veiled.Times(new PixelPass.Filtered(input.Straight, new ImageFilter.Gaussian(radius.Pixels(context.Extent) / 3d, WrapMode.Clamp)))),
            Amount)));
}
