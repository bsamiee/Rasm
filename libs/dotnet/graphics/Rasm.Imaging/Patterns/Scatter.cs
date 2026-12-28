using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Scatter(
    [property: Description("Distance between places that can each hold one element")] ShortSideLength Spacing,
    [property: Description("Radius a size of 1 takes")] Varying<ShortSideLength> Size) : IDomains<Scatter> {
    public static Seq<DomainRule<Scatter>> Domains { get; } = [
        DomainRule.Of(static (Scatter scatter) => scatter.Stream, static scatter => (PlaneRole.Known + scatter.Stream.ToSeq()).Distinct()),
    ];

    // --- [PLACEMENT]

    [Description("Share of places that hold an element. Few elements over fine places fall at random")]
    [Range(0d, 1d)]
    public Varying<float> Density { get; init; } = 0.35f;

    [Description("Elements across the frame before masks and fading. Places draw closer than their spacing where too few would fit")]
    public Option<int> ExpectedCount { get; init; }

    [Description("0 leaves which places hold an element to chance, 1 spreads them evenly")]
    [Range(0d, 1d)]
    public float Evenness { get; init; }

    [Description("Least distance between two elements of a level, and none ties it to evenness")]
    public Option<ShortSideLength> Separation { get; init; }

    [Description("Place on the frame one element of a wholly even field stands at, the others a spacing apart from it")]
    public Option<UnitPoint> Anchor { get; init; }

    [Description("Push elements apart until gaps are equal in every direction, with no trace of a grid")]
    public Option<Relaxation> Relaxation { get; init; }

    [Description("Range of density over which an element grows in, and none fades elements only where density changes over time")]
    [Range(0d, 1d)]
    public Option<float> Fade { get; init; }

    [Description("Where elements are drawn to, from 0 to 1")]
    public Option<Coverage> Attractor { get; init; }

    [Description("Short sides an element moves toward the attractor at most, away from it when negative")]
    public float Attraction { get; init; }

    [Description("Levels of elements, each a quarter as many as the level before it and holding the rarer ones")]
    [Range(1, 16)]
    public int Levels { get; init; } = 1;

    [Description("Copies of the field in depth, each farther, smaller and slower")]
    [Range(1, 16)]
    public int Layers { get; init; } = 1;

    [Description("Distance of each layer over the one before it")]
    [Range(1d, 16d)]
    public float Recession { get; init; } = 1.6f;

    public int Seed { get; init; }

    // --- [SIZE_AND_LIGHT]

    [Description("Law radii follow")]
    public Distribution Sizes { get; init; } = Distribution.One;

    [Description("Stops of light an element of brightness 1 gains")]
    public Varying<float> Brightness { get; init; } = 0f;

    [Description("Law brightness follows")]
    public Distribution Lights { get; init; } = Distribution.One;

    [Description("How closely size follows rank, 1 makes the rarest the largest, 0 leaves it to chance, -1 makes them the smallest")]
    [Range(-1d, 1d)]
    public float SizeByRank { get; init; } = 1f;

    [Description("How closely brightness follows rank. Equal to that of size, large elements are bright")]
    [Range(-1d, 1d)]
    public float LightByRank { get; init; } = 1f;

    [Description("How closely tint follows rank")]
    [Range(-1d, 1d)]
    public float TintByRank { get; init; }

    [Description("How closely the phase of motion follows rank")]
    [Range(-1d, 1d)]
    public float PhaseByRank { get; init; }

    [Description("Stops of radius an element departs by, whatever its rank")]
    public float SizeVariation { get; init; }

    [Description("Stops of light an element departs by, whatever its rank")]
    public float BrightnessVariation { get; init; }

    // --- [ORIENTATION]

    public Attitude Attitude { get; init; } = Attitude.Facing;

    [Description("Guide whose first two channels give the direction elements align to")]
    public Option<PlaneRole> Stream { get; init; }

    [Description("Share of that direction a heading takes")]
    [Range(0d, 1d)]
    public float Alignment { get; init; }

    // --- [LIFE]

    [Description("Time an element stays before another takes its place, and none keeps it")]
    public Option<NodaTime.Duration> Life { get; init; }

    [Description("Share of its life an element takes to appear, the rest spent fading")]
    [Range(0d, 1d)]
    public float Onset { get; init; } = 0.5f;

    [Description("Short sides an element flies along its heading over its life")]
    public float Launch { get; init; }

    [Description("Short sides a constant acceleration carries an element over its life")]
    public Vector2 Fall { get; init; }

    [Description("Short sides an element drifts about its place at most")]
    public float Wander { get; init; }

    [Description("Turns that drift takes each second")]
    public float WanderRate { get; init; } = 0.25f;

    // --- [STATE]

    public bool IsEmpty => Density.Value is 0f || (float)Size.Value is 0f || ExpectedCount.Exists(static count => count <= 0);

    public EffectNeeds Needs
        => Size.Needs + Density.Needs + Brightness.Needs + Attractor.Filter(_ => Attraction is not 0f).Map(static pull => pull.Needs).IfNone(EffectNeeds.None)
            + (Alignment > 0f ? new EffectNeeds { Guides = Stream.ToSeq() } : EffectNeeds.None);

    internal bool Moves => Life.Exists(static life => life > NodaTime.Duration.Zero) || Wander * WanderRate is not 0f || Attitude.Rate != Vector3.Zero;

    internal bool IsValid
        => this is {
            Density.Value: >= 0f and <= 1f, Evenness: >= 0f and <= 1f, Levels: >= 1 and <= 16, Layers: >= 1 and <= 16, Recession: >= 1f and < float.PositiveInfinity,
            SizeByRank: >= -1f and <= 1f, LightByRank: >= -1f and <= 1f, TintByRank: >= -1f and <= 1f, PhaseByRank: >= -1f and <= 1f, Onset: >= 0f and <= 1f,
        }
            && Spacing > 0f && Sizes.IsValid && Lights.IsValid && float.IsFinite(BrightnessVariation) && double.IsFinite(float.Exp2(Brightness.Value) * Lights.Largest(0d))
            && Life.ForAll(static life => life >= NodaTime.Duration.Zero) && Fade.ForAll(static range => range is >= 0f and <= 1f);

    internal double Strata => (4d - double.ScaleB(4d, -2 * Levels)) / 3d;

    public EffectNeeds Timed(EffectClock clock) => Moves ? Needs + clock.Needs : Needs;

    public double CountOver(double area)
        => Density.Value * Strata * area / double.Pow(Spacing, 2d) * Enumerable.Range(0, Layers).Sum(layer => double.Pow(Recession, 2 * layer));

    internal Fin<Scatter> Fitted(PixelExtent extent)
        => ExpectedCount.Map(count => int.Max(0, count) / CountOver(extent.Across(1f))).Traverse(share =>
            from spacing in ShortSideLength.Validated((float)(Spacing / double.Sqrt(share is < double.PositiveInfinity ? double.MaxNumber(share, 1d) : 1d)))
            select this with { Density = Density.Map(held => held * (float)double.MinNumber(share, 1d)), Spacing = spacing }).As().Map(fitted => fitted.IfNone(this));
}

public sealed record Clustering(
    [property: Description("Places and radii of clusters. Their light is their richness, over which members multiply")] Scatter Places,
    [property: Description("Members of a cluster of richness 1")] float Members) {
    private static readonly ShortSideLength s_alone = ShortSideLength.Create(16f);

    public ClusterShape Shape { get; init; } = new();

    [Description("Clusters of measured spreads in radius and richness, spread over the frame")]
    public static Clustering Over(ShortSideLength spacing, ShortSideLength radius, float members)
        => new(new Scatter(spacing, radius) {
            Density = 0.4f,
            Sizes = new Distribution.LogNormal(1f, 0.35f) { Least = 0.4f, Most = 2f },
            Lights = new Distribution.Power(1f) { Least = 0.2f, Most = 5f },
            LightByRank = 0.6f,
        }, members);

    [Description("One cluster around a place on the frame")]
    public static Clustering At(UnitPoint place, ShortSideLength radius, float members)
        => new(new Scatter(s_alone, radius) { Density = 1f, Evenness = 1f, Anchor = place }, members);
}
