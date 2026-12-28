using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Extinction(float Start, float AttenuationLength, Option<float> Cutoff = default);

public closed record Fog : IEffect<Fog> {
    public sealed record Veil : Fog {
        public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0.84d, 0.89d, 0.96d);
    }

    public sealed record Depth(
        [property: Description("Deviation of the density around its mean, by the billows")] [property: Range(0d, double.PositiveInfinity)] [property: Usual(0d, 1d)] float Variation = 0f, int Seed = 0) : Fog, IDomains<Depth> {
        public static Seq<DomainRule<Depth>> Domains { get; } = [
            DomainRule.Of(static (Depth state) => state.Density.Value, static _ => Scale.Free.Within(0d, 20d) with { Usual = Some((0d, 3d)) }),
        ];

        [Range(0d, 20d)] public Varying<float> Density { get; init; } = 1f;
        [Description("Distance where fog begins")] public UnitsNet.Length Start { get; init; }
        [Description("Distance beyond the start where five percent of contrast remains at unit density")]
        [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)]
        public UnitsNet.Length Visibility { get; init; } = UnitsNet.Length.FromMeters(300);
        [Description("Rise above the camera that reduces density by a factor of e. Below the camera it is even")]
        [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)]
        public Option<UnitsNet.Length> ScaleHeight { get; init; }
        [Description("Direction toward the sun in world space")]
        public Vector3 Sun { get; init; } = Vector3.UnitZ;
        [Range(0d, double.PositiveInfinity)] public float SunGlow { get; init; }
        [Range(-0.99d, 0.99d)] public float Forward { get; init; } = 0.76f;
        internal double AttenuationLength => Visibility.Meters.ToDouble() / double.Log(20d);
        [Description("Distance past which fog stops")] public Option<UnitsNet.Length> Cutoff { get; init; }
        [Description("Billows, which stay in the world as the camera moves. Their scales count in widths, across the ground and then upward")]
        public NoiseSource Noise { get; init; } = NoiseSource.Default with { ScaleZ = NoiseSource.Default.ScaleX, Octaves = new Octaves { Detail = 4f, Roughness = 0.2f } };
        [Description("Distance from one billow to the next")] [Range(1e-3d, double.PositiveInfinity)] [Usual(1d, 200d)]
        public UnitsNet.Length Width { get; init; } = UnitsNet.Length.FromMeters(30);
        [Description("Places along a ray where the billows are read")] [Range(1, 64)] [Usual(6d, 16d)]
        public int Samples { get; init; } = 12;
        public ColorRamp Colors { get; init; } = Ramps.Solid(new Veil().Color);
        public EffectClock Clock { get; init; } = EffectClock.Default;

        public Fin<Depth> HalfGone(UnitsNet.Length distance)
            => from valid in Fault.Unless(distance > Start && Visibility > UnitsNet.Length.Zero && Cutoff.ForAll(end => distance <= end), ImagingReason.Range, distance)
               from reachable in Fault.Unless(Amount is > 0.5f and <= 1f, ImagingReason.Range, Amount)
               let density = -double.Log(1d - 0.5d / Amount) * AttenuationLength / (distance - Start).Meters.ToDouble()
               from calibrated in Property.Of(static (Depth fog) => fog.Density.Value).Written(this, (float)density)
               select calibrated;
    }

    public static Fog Default { get; } = new Depth { Start = UnitsNet.Length.FromMeters(4), Visibility = UnitsNet.Length.FromMeters(85), Amount = 0.7f };
    public static EffectLook<Fog> GroundFog { get; } = new(nameof(GroundFog), new Veil { Amount = 0.48f }) {
        Where = new Coverage(new CoverageLayer(CoverageSource.Elevation.Default) { Inverted = true }, CoverageSource.Clouds.Default),
    };
    public static Fog Haze { get; } = new Veil {
        Color = new(ColourSpace.RgbLinear, Metering.MiddleGray),
        Amount = 0.35f,
        Diffusion = ShortSideLength.Create(PixelExtent.Reference.Across(0.75f)),
    };

    [Range(0d, 1d)] public float Amount { get; init; } = 1f;
    public Option<ShortSideLength> Diffusion { get; init; }

    private bool Clear => Amount is 0f || this is Depth { Density.Value: 0f };

    public EffectNeeds Needs
        => this is Depth depth && !Clear
            ? depth.Density.Needs + new EffectNeeds { Guides = [PlaneRole.Depth], Time = depth.Variation is not 0f && depth.Noise.Animated && depth.Clock.Needs.Time }
            : EffectNeeds.None;

    [Description("Fog lies along the ray of each pixel, so a window reads its own pixels, those its density follows and those whose light it gathers")]
    public Option<EffectReach> Reach(EffectContext context)
        => from gathered in context.Diffusing(Diffusion)
           from reach in this is Depth depth && !Clear
               ? from reads in context.Reads
                 from place in depth.Density.Follows.Traverse(held => held.Reach(context)).As()
                 from fog in Lying(depth, new Picture.Frame(), context).ToOption()
                 from along in reads(fog).ToOption()
                 select along | place.IfNone(new EffectReach(0))
               : Some(new EffectReach(0))
           select reach | gathered;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => (this switch {
            { Clear: true } => Option<Picture>.None,
            Veil { Color: var color } => context.Associated([context.Working.Linear(color) with { W = Amount }])
                .Map(texel => Some<Picture>(new Picture.Filtered(texel, new ImageFilter.Scale(context.Extent, Resampling.Nearest)))),
            Depth depth => Lying(depth, input, context).Map(fog => Some(context.Generated(fog))),
        }).Map(layer => layer.Map(EffectResult (held) => new EffectResult.Layer(context.Diffused(held, input, Diffusion))));

    private Fin<FogLayer> Lying(Depth depth, Picture input, EffectContext context)
        => from sky in Fault.Unless(depth.SunGlow is 0f || depth.Sun.LengthSquared() > 0f, ImagingReason.Range, depth.Sun)
           from camera in context.View
           from guide in context.Required(PlaneRole.Depth)
           from density in context.Varied(input, depth.Density)
           from ramp in context.Ramp(depth.Colors)
           from colors in Amount is 1f ? ramp : RampTable.From([.. ramp.Samples.Select(sample => sample with { W = sample.W * Amount })], ramp.Offset)
           let extinction = new Extinction((float)depth.Start.Meters, (float)depth.AttenuationLength, depth.Cutoff.Map(static cutoff => (float)cutoff.Meters))
           select new FogLayer(
               camera, guide, colors, context.Encoding, depth.Noise, (float)depth.Width.Meters, depth.Variation, depth.Clock.At(context).Held.TotalSeconds, context.Seeded(depth.Seed),
               extinction, density, depth.ScaleHeight.Map(static value => (float)value.Meters),
               depth.SunGlow is 0f ? Vector3.Zero : Vector3.Normalize(depth.Sun), depth.SunGlow, depth.Forward, depth.Samples);
}

public sealed record FogLayer(
    Camera Camera, Picture Depth, RampTable Colors, ColorEncoding Encoding, NoiseSource Source, float Width, float Variation, double Time,
    HashSeed Seed, Extinction Extinction, VaryingNumber Density, Option<float> Rise, Vector3 Sun, float Glow, float Forward, int Samples)
    : PictureGenerator;
