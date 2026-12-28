using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Distribution {
    public sealed record Fixed : Distribution;
    public sealed record Uniform : Distribution;
    public sealed record Normal(float Mean, float Deviation) : Distribution;
    public sealed record LogNormal(float Median, float Spread) : Distribution;
    public sealed record Power(float Exponent) : Distribution;
    public sealed record Gamma(float Shape, float Scale) : Distribution;
    public sealed record Weibull(float Shape, float Scale) : Distribution;
    public sealed record Poisson(float Mean) : Distribution;
    public sealed record MarshallPalmer(
        float Rainfall,
        float PerMeter) : Distribution;

    public sealed record Tabulated(Seq<Vector2> Shares) : Distribution;

    public static Distribution One { get; } = new Fixed();

    public float Least { get; init; }

    public Option<float> Most { get; init; }

    public double End
        => this switch {
            Tabulated { Shares: var rows } => double.Clamp(rows.Last.Map(static row => row.X).IfNone(0f), Least, Most.IfNone(float.PositiveInfinity)),
            Fixed or Uniform or Normal or LogNormal or Power or Gamma or Weibull or Poisson or MarshallPalmer => Most.IfNone(float.PositiveInfinity),
        };

    public static Distribution Between(float least, float most) => new Uniform { Least = least, Most = most };

    public static Distribution PerLevel(float stops, int levels) {
        float span = float.Exp2(stops * levels);
        return stops is 0f ? One : new Power(2f / stops) { Least = float.Min(1f, span), Most = float.Max(1f, span) };
    }

    public bool IsValid
        => Least >= 0f && Most.ForAll(most => most >= Least) && this switch {
            Fixed => true,
            Uniform => Most.Exists(float.IsFinite),
            Normal(var mean, var deviation) => float.IsFinite(mean) && Positive(deviation),
            LogNormal(var median, var spread) => Positive(median) && Positive(spread),
            Power { Exponent: var exponent } => float.IsFinite(exponent) && Least > 0f && Most.Exists(float.IsFinite),
            Gamma(var shape, var scale) => Positive(shape) && Positive(scale),
            Weibull(var shape, var scale) => Positive(shape) && Positive(scale),
            Poisson { Mean: var mean } => Positive(mean),
            MarshallPalmer(var rainfall, var perMeter) => Positive(rainfall) && Positive(perMeter),
            Tabulated { Shares: var rows } => rows.Count > 1 && rows.Zip(rows.Tail).ForAll(static pair => pair.First.X < pair.Second.X && pair.First.Y <= pair.Second.Y)
                && rows.Head.Exists(static row => row.Y is 0f) && rows.Last.Exists(static row => row.Y is 1f),
        };

    private static bool Positive(float value) => value is > 0f and < float.PositiveInfinity;
}

public sealed record Attitude {
    public static Attitude Facing { get; } = new();

    public Vector3 Turn { get; init; }

    public Vector3 Spread { get; init; }

    public Vector3 Rate { get; init; }

    public static Attitude Tumbling(float rate) => new() { Spread = new Vector3(float.Pi), Rate = new Vector3(rate) };
}

public sealed partial record Relaxation {
    [Range(8, 1024)]
    public int Tile { get; init; } = 64;
}

public sealed record PointScatter(Scatter Places, VaryingNumber Density, VaryingNumber Size, VaryingNumber Gain, double Time, HashSeed Seed) {
    public VaryingNumber Attractor { get; init; } = new(0f);
    public Option<Picture> Sites { get; init; }
    public Option<Picture> Stream { get; init; }
    public Option<UnitRect> StreamArea { get; init; }

    public Vector2 Travel { get; init; }

    public float Parallax { get; init; }

    public Option<float> Zoom { get; init; }

    public bool Uniform
        => !Density.IsVarying && !Size.IsVarying && !Gain.IsVarying && !Attractor.IsVarying && Sites.IsNone && Stream.IsNone
            && Places is { Sizes: not Distribution.Tabulated, Lights: not Distribution.Tabulated };
}

public sealed partial record Cluster {
    internal double Pitch(int level) {
        double core = double.Max(Core, double.Sqrt(float.BitIncrement(1f) - 1f)) * double.Exp2(-Segregation * level);
        double rim = 1d + 1d / (core * core);
        double bend = Falloff - 1d;
        double held = bend is 0d ? double.Log(rim) : (1d - double.Pow(rim, -bend)) / bend;
        double knotted = Knots > 0f && KnotCount > 0 ? double.Min(1d, KnotRadius * double.Sqrt(KnotCount / Knots)) : 1d;
        return core * double.Sqrt(held) * (1d - Flattening) * knotted;
    }
}

public sealed record PointPopulation(PointScatter Elements, Option<(PointScatter Places, Cluster Shape)> Clusters = default) {
    public bool Uniform => Elements.Uniform && Clusters.ForAll(static held => held.Places.Uniform);

    public double Pitch
        => Clusters.Map(held => double.Min(Elements.Places.Spacing,
                held.Places.Size.Value * double.Sqrt(double.Pi * Elements.Density.Value * Elements.Places.Strata / held.Places.Gain.Value)
                    * Enumerable.Range(0, Elements.Places.Levels).Min(level => double.ScaleB(held.Shape.Pitch(level), level))))
            .IfNone(Elements.Places.Spacing) * double.Pow(Elements.Places.Recession, 1 - Elements.Places.Layers);
}

public sealed record ScatterSites(uint Seed, Relaxation Relaxation) : PictureGenerator;

public sealed record PopulationLayer(PointPopulation Points, RampTable Colors) : PictureGenerator {
    public Vector2 Center { get; init; }
    public Angle Turn { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public Option<(DistanceField Field, float Radius)> Outline { get; init; }
    public Option<(ShapeStyle Style, float Band)> Style { get; init; }
    public Vector4 Ink { get; init; }
    public Option<PopulationLens> Lens { get; init; }
    public (float Strength, float Eddy, float Turns) Wind { get; init; }
    public float Softness { get; init; }
    public float Thinness { get; init; }
    public float Additivity { get; init; }
    public float Crowding { get; init; }

    internal Option<EffectReach> Reach(EffectContext context) {
        Seq<PointScatter> groups = Points.Elements.Cons(Points.Clusters.Map(static cluster => cluster.Places).ToSeq());
        Seq<Coverage> sources = groups.Bind(static group => group.Places.Followed);
        return sources.IsEmpty && groups.ForAll(static group => group.Stream.IsNone) ? new EffectReach(0)
            : from sites in context.Reach(this)
              from places in EffectReach.Widest(sources, source => source.Reach(context))
              select sites + places;
    }
}

public sealed record PopulationLens(Iris Aperture) {
    public float Defocus { get; init; }
    public float Focus { get; init; } = 1f;
    public float Spread { get; init; } = 1f;
    public float Fringe { get; init; }
    public float Clipping { get; init; }
    public float Rim { get; init; }
    public float RimWidth { get; init; } = 0.22f;
}

public sealed record Scatter(
    ShortSideLength Spacing,
    Varying<ShortSideLength> Size) : IDomains<Scatter> {
    public static Seq<DomainRule<Scatter>> Domains { get; } = [
        DomainRule.Of(static (Scatter scatter) => scatter.Stream, static scatter => (PlaneRole.Known + scatter.Stream.ToSeq()).Distinct()),
    ];

    // --- [PLACEMENT]

    [Range(0d, 1d)]
    public Varying<float> Density { get; init; } = 0.35f;

    public Option<int> ExpectedCount { get; init; }

    [Range(0d, 1d)]
    public float Evenness { get; init; }

    public Option<ShortSideLength> Separation { get; init; }

    public Option<UnitPoint> Anchor { get; init; }

    public Option<Relaxation> Relaxation { get; init; }

    [Range(0d, 1d)]
    public Option<float> Fade { get; init; }

    public Option<Coverage> Attractor { get; init; }

    public float Attraction { get; init; }

    [Range(1, 16)]
    public int Levels { get; init; } = 1;

    [Range(1, 16)]
    public int Layers { get; init; } = 1;

    [Range(1d, 16d)]
    public float Recession { get; init; } = 1.6f;

    public int Seed { get; init; }

    // --- [SIZE_AND_LIGHT]

    public Distribution Sizes { get; init; } = Distribution.One;

    public Varying<float> Brightness { get; init; } = 0f;

    public Distribution Lights { get; init; } = Distribution.One;

    [Range(-1d, 1d)]
    public float SizeByRank { get; init; } = 1f;

    [Range(-1d, 1d)]
    public float LightByRank { get; init; } = 1f;

    [Range(-1d, 1d)]
    public float TintByRank { get; init; }

    [Range(-1d, 1d)]
    public float PhaseByRank { get; init; }

    public float SizeVariation { get; init; }

    public float BrightnessVariation { get; init; }

    // --- [ORIENTATION]

    public Attitude Attitude { get; init; } = Attitude.Facing;

    public Option<PlaneRole> Stream { get; init; }

    [Range(0d, 1d)]
    public float Alignment { get; init; }

    // --- [LIFE]

    public Option<NodaTime.Duration> Life { get; init; }

    [Range(0d, 1d)]
    public float Onset { get; init; } = 0.5f;

    public float Launch { get; init; }

    public Vector2 Fall { get; init; }

    public float Wander { get; init; }

    public float WanderRate { get; init; } = 0.25f;

    // --- [STATE]

    public bool IsEmpty => Density.Value is 0f || (float)Size.Value is 0f || ExpectedCount.Exists(static count => count <= 0);

    internal Seq<Coverage> Followed => Seq(Size.Follows, Density.Follows, Brightness.Follows, Attractor.Filter(_ => Attraction is not 0f)).Somes();

    public EffectNeeds Needs
        => Followed.Fold(Alignment > 0f ? new EffectNeeds { Guides = Stream.ToSeq() } : EffectNeeds.None, static (held, place) => held + place.Needs);

    internal bool Moves => Life.Exists(static life => life > NodaTime.Duration.Zero) || Wander * WanderRate is not 0f || Attitude.Rate != Vector3.Zero;

    internal bool IsValid
        => this is {
            Density.Value: >= 0f and <= 1f, Evenness: >= 0f and <= 1f, Levels: >= 1 and <= 16, Layers: >= 1 and <= 16, Recession: >= 1f and < float.PositiveInfinity,
            SizeByRank: >= -1f and <= 1f, LightByRank: >= -1f and <= 1f, TintByRank: >= -1f and <= 1f, PhaseByRank: >= -1f and <= 1f, Onset: >= 0f and <= 1f,
        }
            && Spacing > 0f && Sizes.IsValid && Lights.IsValid && float.IsFinite(BrightnessVariation) && float.IsFinite(float.Exp2(Brightness.Value))
            && Life.ForAll(static life => life >= NodaTime.Duration.Zero) && Fade.ForAll(static range => range is >= 0f and <= 1f);

    internal double Strata => (4d - double.ScaleB(4d, -2 * Levels)) / 3d;

    internal Fin<Scatter> Receded(float distance)
        => from spacing in ShortSideLength.Validated((float)Spacing / distance)
           from size in ShortSideLength.Validated((float)Size.Value / distance)
           from separation in Separation.Traverse(gap => ShortSideLength.Validated((float)gap / distance)).As()
           select this with {
               Spacing = spacing,
               Size = Size with { Value = size },
               Separation = separation,
               Attraction = Attraction / distance,
               Launch = Launch / distance,
               Fall = Fall / distance,
               Wander = Wander / distance,
           };

    public EffectNeeds Timed(EffectClock clock) => Moves ? Needs + clock.Needs : Needs;

    public double CountOver(double area)
        => Density.Value * Strata * area / double.Pow(Spacing, 2d) * Enumerable.Range(0, Layers).Sum(layer => double.Pow(Recession, 2 * layer));

    internal Fin<Scatter> Fitted(PixelExtent extent)
        => ExpectedCount.Map(count => int.Max(0, count) / CountOver(extent.Across(1f))).Traverse(share =>
            from spacing in ShortSideLength.Validated((float)(Spacing / double.Sqrt(share is < double.PositiveInfinity ? double.MaxNumber(share, 1d) : 1d)))
            select this with { Density = Density.Map(held => held * (float)double.MinNumber(share, 1d)), Spacing = spacing }).As().Map(fitted => fitted.IfNone(this));
}

public sealed record Clustering(
    Scatter Places,
    [property: Range(1d, double.PositiveInfinity)] float Members) {
    private static readonly ShortSideLength s_alone = ShortSideLength.Create(16f);

    public Cluster Shape { get; init; } = new();

    public static Clustering Over(ShortSideLength spacing, ShortSideLength radius, float members)
        => new(new Scatter(spacing, radius) {
            Density = 0.4f,
            Sizes = new Distribution.LogNormal(1f, 0.35f) { Least = 0.4f, Most = 2f },
            Lights = new Distribution.Power(1f) { Least = 0.2f, Most = 5f },
            LightByRank = 0.6f,
        }, members);

    public static Clustering At(UnitPoint place, ShortSideLength radius, float members)
        => new(new Scatter(s_alone, radius) { Density = 1f, Evenness = 1f, Anchor = place }, members);
}
