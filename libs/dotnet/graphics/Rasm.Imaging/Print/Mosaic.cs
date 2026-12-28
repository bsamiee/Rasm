using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record Tiling {
    public sealed record MosaicCells(PixelPass Input, double Cell, float Grout, float Bevel, Vector2 Light, Unicolour GroutColor, ColorEncoding Encoding) : Tiling;

    public sealed record MosaicSites(
        PixelPass Input, float Pitch, NoiseBasis Sites, HashSeed Seed, float Grout, float Bevel, Vector2 Light, Unicolour GroutColor, ColorEncoding Encoding) : Tiling;
}

public closed record Mosaic : IEffect<Mosaic>, IDomains<Mosaic> {
    public sealed record Square : Mosaic;

    public sealed record Cellular(
        [property: Description("Exponent of the Minkowski distance to each site, 2 measuring straight-line distance")][property: Range(0f,
            float.MaxValue, MinimumIsExclusive = true)]
        float Exponent = 2f,
        [property: Description("0 places sites on a square lattice, 1 scatters each across its cell")][property: Range(0f, 1f)] float Randomness = 1f,
        int Seed = 0) : Mosaic {
        public EffectClock Clock { get; init; } = EffectClock.Default with { Pace = 0f, Hold = Hold.MinValue };
    }

    public static Seq<DomainRule<Mosaic>> Domains { get; } = [
        DomainRule.Of(static (Mosaic state) => state.Size, static _ => Scale.Free with { Usual = Some((0.002d, 0.08d)) }),
    ];

    [Description("Side of each square cell, or spacing of cellular sites")]
    public ShortSideLength Size { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(24d));

    [Description("Width of the joint between adjacent tiles")]
    public Option<ShortSideLength> Grout { get; init; }

    public Unicolour GroutColor { get; init; } = Css.Black;

    [Description("Width of the beveled rim of a tile")]
    public Option<ShortSideLength> Bevel { get; init; }

    [Description("Direction of the light along the tile surface")]
    public Angle Lighting { get; init; } = Angle.FromDegrees(-45d);

    [Description("Change in exposure across the beveled rim in stops")]
    public float Relief { get; init; } = 0.65f;

    public static Mosaic Default { get; } = new Square();

    public EffectNeeds Needs
        => this switch {
            Square => EffectNeeds.None,
            Cellular { Clock: var clock } => clock.Reseeding,
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from size in Fault.Unless(Size > 0f && float.IsFinite((float)Lighting.Radians) && float.IsFinite(Relief), ImagingReason.Range, (Size, Lighting, Relief))
           let pitch = Size.Pixels(context.Extent)
           let heading = float.SinCos((float)Lighting.Radians)
           let light = new Vector2(heading.Cos, heading.Sin) * Relief
           let grout = (float)Grout.Pixels(context.Extent)
           let bevel = (float)Bevel.Pixels(context.Extent)
           from field in this switch {
               Square => Fin.Succ<Tiling>(new Tiling.MosaicCells(input, pitch, grout, bevel, light, GroutColor, context.Encoding)),
               Cellular cellular => VoronoiNoise.TryCreate(
                   NoiseDimensions.Two, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.F1, cellular.Exponent,
                   cellular.Randomness, 0f, out VoronoiNoise? sites, out Fault<ImagingReason>? fault)
                   ? new Tiling.MosaicSites(
                       input, (float)pitch, new NoiseBasis.Voronoi(sites), HashSeed.Of<Tiling.MosaicSites>(cellular.Seed, cellular.Clock.At(context).Period),
                       grout, bevel, light, GroutColor, context.Encoding)
                   : fault,
           }
           select Some(context.Picture(field));
}
