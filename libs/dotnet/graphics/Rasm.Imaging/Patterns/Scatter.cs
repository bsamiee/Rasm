using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Distribution {
    public sealed record Fixed : Distribution;
    public sealed record Uniform : Distribution;
    public sealed record Normal(float Mean, float Deviation) : Distribution;
    public sealed record LogNormal(float Median, [property: Description("Deviation of the logarithm of a draw")] float Spread) : Distribution;
    public sealed record Power([property: Description("Draws above x fall as x to the minus this")] float Exponent) : Distribution;
    public sealed record Gamma(float Shape, float Scale) : Distribution;
    public sealed record Poisson(float Mean) : Distribution;
    public sealed record MarshallPalmer(
        [property: Description("Rainfall in millimeters per hour")] float Rainfall,
        [property: Description("Draws that make one meter of drop diameter")] float PerMeter) : Distribution {
        internal double Scale => PerMeter * 1e-3d * double.Pow(Rainfall, 0.21d) / 4.1d;
    }

    public sealed record Tabulated([property: Description("Values in ascending order, each with the share of draws below it")] Seq<Vector2> Shares) : Distribution;

    private const double Rarest = 1d / (1 << 24);

    public static Distribution One { get; } = new Fixed();

    [Description("Smallest draw")]
    public float Least { get; init; }

    [Description("Largest draw, and none leaves the law its own end")]
    public Option<float> Most { get; init; }

    private double End => Most.IfNone(float.PositiveInfinity);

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
            Poisson { Mean: var mean } => Positive(mean),
            MarshallPalmer(var rainfall, var perMeter) => Positive(rainfall) && Positive(perMeter),
            Tabulated { Shares: var rows } => rows.Count > 1 && rows.Zip(rows.Tail).ForAll(static pair => pair.First.X < pair.Second.X && pair.First.Y <= pair.Second.Y)
                && rows.Head.Exists(static row => row.Y is 0f) && rows.Last.Exists(static row => row.Y is 1f),
        };

    public double Largest(double tail)
        => this switch {
            Fixed => 1d,
            Uniform => double.Lerp(End, Least, tail),
            Normal(var mean, var deviation) => Truncated(tail,
                value => MathNet.Numerics.Distributions.Normal.CDF(mean, deviation, value), share => MathNet.Numerics.Distributions.Normal.InvCDF(mean, deviation, share)),
            LogNormal(var median, var spread) => Truncated(tail,
                value => MathNet.Numerics.Distributions.LogNormal.CDF(double.Log(median), spread, value),
                share => MathNet.Numerics.Distributions.LogNormal.InvCDF(double.Log(median), spread, share)),
            Power { Exponent: 0f } => Least * double.Pow(End / Least, 1d - tail),
            Power { Exponent: var exponent } => double.Min(End, Least * double.Pow(double.Lerp(double.Pow(End / Least, -exponent), 1d, tail), -1d / exponent)),
            Gamma(var shape, var scale) => Truncated(tail,
                value => MathNet.Numerics.Distributions.Gamma.CDF(shape, 1d / scale, value), share => MathNet.Numerics.Distributions.Gamma.InvCDF(shape, 1d / scale, share)),
            Poisson { Mean: var mean } => Truncated(tail, value => MathNet.Numerics.Distributions.Poisson.CDF(mean, value), share => {
                double normal = MathNet.Numerics.Distributions.Normal.InvCDF(0d, 1d, share);
                return mean + normal * double.Sqrt(mean) + (normal * normal + 2d) / 6d;
            }, step: 1d),
            MarshallPalmer { Scale: var scale } => new Gamma(1f, (float)scale) { Least = Least, Most = Most }.Largest(tail),
            Tabulated { Shares: var rows } => double.Clamp(rows.Last.Map(static row => row.X).IfNone(0f), Least, End),
        };

    private double Truncated(double tail, Func<double, double> below, Func<double, double> drawn, double step = 0d) {
        double beyond = Most.Filter(float.IsFinite).Map(most => 1d - below(most)).IfNone(0d);
        return double.Clamp(drawn(1d - double.Max(double.Lerp(beyond, 1d - below(Least - step), tail), Rarest)), Least, End);
    }

    private static bool Positive(float value) => value is > 0f and < float.PositiveInfinity;
}

public sealed record Attitude {
    public static Attitude Facing { get; } = new();

    [Description("Heading in the plane, tilt out of it and spin about the element's own axis, in radians")]
    public Vector3 Turn { get; init; }

    [Description("Farthest an element departs from each angle to either side, in radians")]
    public Vector3 Spread { get; init; }

    [Description("Fastest tumble about each axis, in radians a second")]
    public Vector3 Rate { get; init; }

    public static Attitude Tumbling(float rate) => new() { Spread = new Vector3(float.Pi), Rate = new Vector3(rate) };
}

[Description("Rounds in which the elements of a repeating tile push each other apart")]
public sealed record Relaxation {
    public static Relaxation Default { get; } = new();

    [Description("Places along a side of the tile")]
    [Range(8, 1024)]
    public int Tile { get; init; } = 64;

    [Range(0, 256)]
    public int Rounds { get; init; } = 24;

    [Description("Distance over which elements push each other apart, over that between places")]
    [Range(0.1d, 2d)]
    public float Reach { get; init; } = 1.3f;

    [Description("Farthest an element moves in one round, over the distance between places")]
    [Range(0d, 1d)]
    public float Step { get; init; } = 0.12f;
}

public sealed record PointScatter(Scatter Places, VaryingNumber Density, VaryingNumber Size, VaryingNumber Gain, double Time, HashSeed Seed) {
    public VaryingNumber Attractor { get; init; } = new(0f);
    public Option<Picture> Sites { get; init; }
    public Option<Picture> Stream { get; init; }

    [Description("Short sides the field has moved")]
    public Vector2 Travel { get; init; }

    [Description("Doublings of travel from one level to the next")]
    public float Parallax { get; init; }

    [Description("Levels the view has flown past, and none stays in front of them")]
    public Option<float> Zoom { get; init; }

    public bool Uniform
        => !Density.IsVarying && !Size.IsVarying && !Gain.IsVarying && !Attractor.IsVarying && Sites.IsNone && Stream.IsNone
            && Places is { Sizes: not Distribution.Tabulated, Lights: not Distribution.Tabulated };

    [Description("Largest radius an element of a level takes")]
    public double Largest(int level) => Most(level, Places.Sizes, Places.SizeByRank, Size.Magnitude * double.Exp2(float.Abs(Places.SizeVariation)));

    [Description("Most light or weight an element of a level takes")]
    public double Brightest(int level) => Most(level, Places.Lights, Places.LightByRank, Gain.Magnitude * double.Exp2(float.Abs(Places.BrightnessVariation)));

    private double Most(int level, Distribution law, float rank, double scale) {
        double rarest = double.ScaleB(1d, -2 * Places.Levels);
        return scale * law.Largest(rank switch {
            >= 1f => Above(level + 1),
            <= -1f => 1d - Above(level),
            _ => 0d,
        });

        double Above(int depth) => (double.ScaleB(1d, -2 * depth) - rarest) / (1d - rarest);
    }

    [Description("Most places one pixel looks at, where elements of a level show as far from their place as its reach")]
    public long Visits(Func<int, double> reach) {
        double margin = (double)float.Abs(Places.Attraction) + Places.Launch + Places.Fall.Length() + Places.Wander;
        int first = Zoom.IsSome ? -1 : 0;
        return Places.Layers * toSeq(Range(first, Places.Levels - first)).Sum(level => Walked((margin + reach(int.Max(level, 0))) / double.ScaleB(Places.Spacing, level)));

        static long Walked(double cells) {
            long side = (long)double.Clamp(double.Floor(2d * cells) + 2d, 1d, ShadingTypes.metal_scatter_cells);
            return side * side;
        }
    }

    public long Cells => Visits(Largest);

    public bool Fits(Func<double, double> reach) => Visits(level => reach(Largest(level))) <= ShadingTypes.metal_scatter_visits;
}

public sealed record ClusterShape {
    public static ClusterShape Globular { get; } = new() { Core = 0.08f, Falloff = 1.1f, Segregation = 0.15f, Edge = 0.35f };
    public static ClusterShape Open { get; } = new() { Core = 0.4f, Falloff = 1f, Edge = 0.5f, Flattening = 0.4f, Knots = 0.35f, KnotCount = 4, KnotRadius = 0.22f };
    public static ClusterShape Clump { get; } = new() { Core = 0.3f, Edge = 0.2f };

    [Description("Radius of the dense center as a share of the cluster's")]
    [Range(0d, 1d)]
    public float Core { get; init; } = 0.2f;

    [Description("Exponent of density beyond the core, 0 for an even disc, 1 for a globular halo and 2 for a Plummer sphere")]
    [Range(0d, 8d)]
    public float Falloff { get; init; } = 2f;

    [Description("Outer share of the radius over which members thin to none")]
    [Range(0d, 1d)]
    public float Edge { get; init; } = 0.25f;

    [Description("Largest shortening of one axis")]
    [Range(0d, 0.95d)]
    public float Flattening { get; init; }

    [Description("Halvings of the core from one level to the next, so bright members sink")]
    [Range(0d, 4d)]
    public float Segregation { get; init; }

    [Description("Share of members held in smaller clusters inside")]
    [Range(0d, 1d)]
    public float Knots { get; init; }

    [Description("Radius of those as a share of the cluster's")]
    [Range(0d, 1d)]
    public float KnotRadius { get; init; } = 0.2f;

    [Description("Smaller clusters inside each cluster")]
    [Range(0, 16)]
    public int KnotCount { get; init; }

    internal double Pitch(int level) {
        double core = double.Max(Core, double.Sqrt(float.BitIncrement(1f) - 1f)) * double.Exp2(-Segregation * level);
        double rim = 1d + 1d / (core * core);
        double bend = Falloff - 1d;
        double held = bend is 0d ? double.Log(rim) : (1d - double.Pow(rim, -bend)) / bend;
        double knotted = Knots > 0f && KnotCount > 0 ? double.Min(1d, KnotRadius * double.Sqrt(KnotCount / Knots)) : 1d;
        return core * double.Sqrt(held) * (1d - Flattening) * knotted;
    }
}

public sealed record PointPopulation(PointScatter Elements, Option<(PointScatter Places, ClusterShape Shape)> Clusters = default) {
    public bool Uniform => Elements.Uniform && Clusters.ForAll(static held => held.Places.Uniform);

    [Description("Distance between places where elements stand closest")]
    public double Pitch
        => Clusters.Map(held => double.Min(Elements.Places.Spacing,
                held.Places.Size.Value * double.Sqrt(double.Pi * Elements.Density.Value * Elements.Places.Strata / held.Places.Gain.Value)
                    * Enumerable.Range(0, Elements.Places.Levels).Min(level => double.ScaleB(held.Shape.Pitch(level), level))))
            .IfNone(Elements.Places.Spacing) * double.Pow(Elements.Places.Recession, 1 - Elements.Places.Layers);
}

[Description("Opening that spreads each element out of focus, by how far its layer lies from the focal one")]
public sealed record PopulationLens(Iris Aperture) {
    [Description("Radius in short sides an element gains for each unit its scale departs from the focal one")] public float Defocus { get; init; }
    [Description("Scale of elements in focus, 1 for the nearest layer")] public float Focus { get; init; } = 1f;
    [Description("Distance of the farthest element of a layer over the nearest one")] public float Spread { get; init; } = 1f;
    [Description("Difference in radius between red and blue")] public float Fringe { get; init; }
    [Description("Share of the opening the barrel hides at the edge of the picture")] public float Clipping { get; init; }
    [Description("Light a bright rim adds")] public float Rim { get; init; }
    [Description("Share of the radius that rim takes")] public float RimWidth { get; init; } = 0.22f;
}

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

    [Description("The same elements so many times as far away, smaller and closer together")]
    internal Scatter Receded(float distance)
        => this with {
            Spacing = ShortSideLength.Create((float)Spacing / distance),
            Size = Size.Map(size => ShortSideLength.Create((float)size / distance)),
            Separation = Separation.Map(gap => ShortSideLength.Create((float)gap / distance)),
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
