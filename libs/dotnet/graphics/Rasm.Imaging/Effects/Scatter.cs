using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Scatter(
    [property: Description("Distance between places that can each hold one element")] ShortSideLength Spacing,
    [property: Description("Radius a size of 1 takes")] Varying<ShortSideLength> Size) {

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
    [Range(1, 32)]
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
    public Option<GuideRole> Stream { get; init; }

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
        => Size.Needs + Density.Needs + Brightness.Needs + Attractor.Filter(_ => Attraction is not 0f).Map(static field => field.Needs).IfNone(EffectNeeds.None)
            + (Alignment > 0f ? new EffectNeeds { Guides = Stream.ToSeq() } : EffectNeeds.None);

    internal bool Moves => Life.Exists(static life => life > NodaTime.Duration.Zero) || Wander * WanderRate is not 0f || Attitude.Rate != Vector3.Zero;

    internal bool IsValid
        => this is {
                Density.Value: >= 0f and <= 1f, Evenness: >= 0f and <= 1f, Levels: >= 1 and <= 32, Layers: >= 1 and <= 16, Recession: >= 1f and < float.PositiveInfinity,
                SizeByRank: >= -1f and <= 1f, LightByRank: >= -1f and <= 1f, TintByRank: >= -1f and <= 1f, PhaseByRank: >= -1f and <= 1f, Onset: >= 0f and <= 1f,
            }
            && Spacing > 0f && Sizes.IsValid && Lights.IsValid && float.IsFinite(BrightnessVariation) && double.IsFinite(float.Exp2(Brightness.Value) * Lights.Largest(0d))
            && Life.ForAll(static life => life >= NodaTime.Duration.Zero) && Fade.ForAll(static range => range is >= 0f and <= 1f);

    internal double Strata => (4d - double.ScaleB(4d, -2 * Levels)) / 3d;

    public EffectNeeds Timed(EffectClock clock) => Moves ? Needs + clock.Needs : Needs;

    public double CountOver(double area)
        => Density.Value * Strata * area / double.Pow(Spacing, 2d) * Enumerable.Range(0, Layers).Sum(layer => double.Pow(Recession, 2 * layer));

    internal Scatter Fitted(PixelExtent extent)
        => ExpectedCount.Map(count => {
            double share = int.Max(0, count) / CountOver(extent.Across(1f));
            return this with {
                Density = Density.Map(held => held * (float)double.MinNumber(share, 1d)),
                Spacing = share is > 1d and < double.PositiveInfinity ? ShortSideLength.Create((float)(Spacing / double.Sqrt(share))) : Spacing,
            };
        }).IfNone(this);
}

public sealed record Clustering(
    [property: Description("Places and radii of clusters. Their light is their richness, over which members multiply")] Scatter Places,
    [property: Description("Members of a cluster of richness 1")] float Members) {
    public ClusterShape Shape { get; init; } = new();

    [Description("Clusters of measured spreads in radius and richness, spread over the frame")]
    public static Clustering Over(ShortSideLength spacing, ShortSideLength radius, float members)
        => new(new Scatter(spacing, radius) {
            Density = 0.4f,
            Sizes = new Distribution.LogNormal(1f, 0.35f) { Least = 0.4f, Most = 2f },
            Lights = new Distribution.Power(1f) { Least = 0.2f, Most = 5f },
            LightByRank = 0.6f,
        }, members);

    [Description("One cluster, its center within a quarter of its radius of a place on the frame")]
    public static Clustering At(UnitPoint place, ShortSideLength radius, float members) {
        ShortSideLength spacing = ShortSideLength.Create(radius / 2f);
        ShortSideLength side = ShortSideLength.Create(spacing / 2f);
        return new(new Scatter(spacing, radius) {
            Density = new Varying<float>(1f) {
                Follows = Some<Coverage>(new CoverageSource.Shape(
                    ShapePrimitive.Default with { Kind = ShapeKind.Box, Placement = new FieldPlacement(place, Angle.Zero), Width = side, Height = side }, ShortSideLength.Create(0f))),
            },
            Evenness = 1f,
        }, members);
    }
}

[Description("Thin pieces of one outline scattered over the picture, each turned and tilted by itself")]
public sealed record Flakes(
    [property: Description("Outline of a flake, sized by the elements. None draws discs")] Option<ShapePrimitive> Outline,
    Scatter Elements,
    [property: Description("Colors flakes draw from")] ColorRamp Colors) : IEffect<Flakes>, IDomains<Flakes> {
    public static Seq<DomainRule<Flakes>> Domains { get; } = [
        DomainRule.Of(static (Flakes state) => state.Elements.Density.Value, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    public static Flakes Default { get; } = new(None, new Scatter(ShortSideLength.Create(0.06f), ShortSideLength.Create(0.012f)) {
        Sizes = new Distribution.LogNormal(1f, 0.2f) { Least = 0.5f, Most = 1.6f },
        Attitude = new() { Spread = new Vector3(float.Pi, 0.6f, 0f) },
    }, Ramps.White);

    public static Flakes Petals { get; } = Default with {
        Outline = ShapePrimitive.Default with { Width = ShortSideLength.Create(0.36f) },
        Colors = Ramps.Between(new Unicolour(ColourSpace.RgbLinear, 0.92d, 0.58d, 0.66d), new Unicolour(ColourSpace.RgbLinear, 0.98d, 0.87d, 0.89d)),
    };

    public Option<Clustering> Clusters { get; init; }

    [Description("Thickness of a flake over its width, the least a tilted one narrows to")]
    public Fraction Thinness { get; init; } = Fraction.Clamped(0.04f);

    [Description("Share of a disc's radius over which its rim fades")]
    [Range(0d, 1d)]
    public float Softness { get; init; }

    [Description("0 covers what is behind, 1 adds light to it")]
    [Range(0d, 1d)]
    public float Additivity { get; init; }

    [Description("Flakes of a level one pixel holds before it takes their mean, and 0 draws every flake")]
    public float Crowding { get; init; } = 4f;

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs
        => Elements.IsEmpty ? EffectNeeds.None : Elements.Timed(Clock) + Clusters.Map(held => held.Places.Timed(Clock)).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Elements.IsEmpty ? Option<EffectResult>.None
            : from look in Fault.Unless(this is { Softness: >= 0f and <= 1f, Additivity: >= 0f and <= 1f, Crowding: >= 0f }, ImagingReason.Range, (Softness, Additivity, Crowding))
              from outline in Outline.Traverse(shape => shape.Field(context.Extent).Map(field => Centered(shape, field, context.Extent))).As()
              from colors in context.Ramp(Colors)
              from placed in context.Populated<Flakes>(input, Elements, Clusters, Clock.At(context).Held)
              select Some(context.Layer(new ProceduralField.PopulationLayer(
                  placed, Placement.Frame(context.Extent), Placement.Shares(context.Extent), colors, context.Encoding, outline.Map(static held => held.Field),
                  outline.Map(static held => held.Radius).IfNone(1f), Softness, (float)Thinness, Additivity, Crowding)));

    private static (DistanceField Field, float Radius) Centered(ShapePrimitive shape, DistanceField field, PixelExtent extent) {
        Vector2 center = DistanceField.Point(extent, shape.Placement.Center);
        return (new DistanceField.Placed(field, -center, Angle.Zero), shape.Reach(extent, center));
    }
}
