using System.ComponentModel;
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
    public sealed record LogNormal(float Median, [property: Description("Deviation of the logarithm of a draw")] float Spread) : Distribution;
    public sealed record Power([property: Description("Draws above x fall as x to the minus this")] float Exponent) : Distribution;
    public sealed record Gamma(float Shape, float Scale) : Distribution;
    [Description("Sizes of crushed and sieved grains by mass")]
    public sealed record Weibull(float Shape, float Scale) : Distribution;
    public sealed record Poisson(float Mean) : Distribution;
    public sealed record MarshallPalmer(
        [property: Description("Rainfall in millimeters per hour")] float Rainfall,
        [property: Description("Draws that make one meter of drop diameter")] float PerMeter) : Distribution;

    public sealed record Tabulated([property: Description("Values in ascending order, each with the share of draws below it")] Seq<Vector2> Shares) : Distribution;

    public static Distribution One { get; } = new Fixed();

    [Description("Smallest draw")]
    public float Least { get; init; }

    [Description("Largest draw, and none leaves the law its own end")]
    public Option<float> Most { get; init; }

    [Description("Where draws end: at the largest one stated, or before it at the last value of a table")]
    public double End
        => this switch {
            Tabulated { Shares: var rows } => double.Clamp(rows.Last.Map(static row => row.X).IfNone(0f), Least, Most.IfNone(float.PositiveInfinity)),
            _ => Most.IfNone(float.PositiveInfinity),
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
    [Description("Part of the frame the stream covers, and none for the whole frame")]
    public Option<UnitRect> StreamArea { get; init; }

    [Description("Short sides the field has moved")]
    public Vector2 Travel { get; init; }

    [Description("Doublings of travel from one level to the next")]
    public float Parallax { get; init; }

    [Description("Levels the view has flown past, and none stays in front of them")]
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

    [Description("Distance between places where elements stand closest")]
    public double Pitch
        => Clusters.Map(held => double.Min(Elements.Places.Spacing,
                held.Places.Size.Value * double.Sqrt(double.Pi * Elements.Density.Value * Elements.Places.Strata / held.Places.Gain.Value)
                    * Enumerable.Range(0, Elements.Places.Levels).Min(level => double.ScaleB(held.Shape.Pitch(level), level))))
            .IfNone(Elements.Places.Spacing) * double.Pow(Elements.Places.Recession, 1 - Elements.Places.Layers);
}

public sealed record ScatterSites(uint Seed, Relaxation Relaxation) : PictureGenerator;

[Description("Elements scattered over nothing, each a soft disc or a shape, sharp or spread by a lens, still or swayed by wind. Linear light in the primaries of its colors")]
public sealed record PopulationLayer(PointPopulation Points, RampTable Colors) : PictureGenerator {
    [Description("Middle of the field in short sides from that of the picture, up")] public Vector2 Center { get; init; }
    [Description("Turn of the field about that middle")] public UnitsNet.Angle Turn { get; init; }
    [Description("Larger picture this one is a part of, with the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    [Description("Shape of an element with its radius in its own units. None draws discs")] public Option<(DistanceField Field, float Radius)> Outline { get; init; }
    [Description("Feather, outline and rough edge, with the width over which an edge blends")] public Option<(ShapeStyle Style, float Band)> Style { get; init; }
    [Description("Color of the outline, straight")] public Vector4 Ink { get; init; }
    public Option<PopulationLens> Lens { get; init; }
    [Description("Short sides an eddy carries an element at most, the size of the eddies, and the turns they have taken")] public (float Strength, float Eddy, float Turns) Wind { get; init; }
    [Description("Share of a disc's radius over which its rim fades")] public float Softness { get; init; }
    [Description("Thickness over width, the least an element narrows to when edge-on")] public float Thinness { get; init; }
    [Description("0 covers what is behind, 1 adds light to it")] public float Additivity { get; init; }
    [Description("Elements of a level a pixel holds before it takes their mean, 0 for never")] public float Crowding { get; init; }

    internal Option<EffectReach> Reach(EffectContext context) {
        Seq<PointScatter> groups = Points.Elements.Cons(Points.Clusters.Map(static cluster => cluster.Places).ToSeq());
        Seq<Coverage> sources = groups.Bind(static group => group.Places.Followed);
        return sources.IsEmpty && groups.ForAll(static group => group.Stream.IsNone) ? new EffectReach(0)
            : from reads in context.Reads
              from places in sources.Traverse(source => source.Reach(context)).As()
              from sites in reads(this).ToOption()
              select sites + places.Fold(new EffectReach(0), static (held, place) => held | place);
    }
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
    [property: Description("Members of a cluster of richness 1")][property: Range(1d, double.PositiveInfinity)] float Members) {
    private static readonly ShortSideLength s_alone = ShortSideLength.Create(16f);

    public Cluster Shape { get; init; } = new();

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
