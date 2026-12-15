using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Effects.Print;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Mosaic : IEffect<Mosaic> {
    public sealed record Square : Mosaic;

    public sealed record Cellular(
        [property: Description("Exponent of the Minkowski distance to each site, 2 measuring straight-line distance"), Range(0f, float.MaxValue, MinimumIsExclusive = true)]
        float Exponent = 2f,
        [property: Description("0 places sites on a square lattice, 1 scatters each across its cell"), Range(0f, 1f)] float Randomness = 1f,
        int Seed = 0) : Mosaic {
        public EffectClock Clock { get; init; } = EffectClock.Default with { Pace = 0f };
        public Hold Hold { get; init; } = Hold.MinValue;
    }

    [Description("Side of each square cell, or spacing of cellular sites")]
    public ShortSideLength Size { get; init; } = ShortSideLength.Of(9.6d, PixelExtent.Reference);

    public static Mosaic Default { get; } = new Square();

    public EffectNeeds Needs
        => this switch {
            Square => EffectNeeds.None,
            Cellular { Clock: var clock } => clock.Needs,
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Square => Some<PixelPass>(new PixelPass.Generated(context.Extent, new ProceduralField.MosaicCells(input, Size.Pixels(context.Extent)))),
            Cellular cellular => VoronoiNoise.TryCreate(
                NoiseDimensions.Two, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.F1, cellular.Exponent, cellular.Randomness, 0f, out VoronoiNoise? sites, out Fault<ImagingReason>? fault)
                ? Some<PixelPass>(new PixelPass.Generated(context.Extent, new ProceduralField.MosaicSites(
                    input, (float)Size.Pixels(context.Extent), new NoiseBasis.Voronoi(sites), HashSeed.Of(NoiseStream.Mosaic, cellular.Seed, cellular.Hold.Period(cellular.Clock.At(context))))))
                : fault,
        };
}
