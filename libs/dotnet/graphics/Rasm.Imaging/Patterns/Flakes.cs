using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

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

    [Description("None where an element follows the picture, which it reads at its own place, however far that lies from the pixel it covers")]
    public Option<EffectReach> Reach(EffectContext context)
        => Elements.Alone && Clusters.ForAll(static held => held.Places.Alone) ? new EffectReach(0) : Option<EffectReach>.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Elements.IsEmpty ? Option<EffectResult>.None
            : from look in Fault.Unless(Softness is >= 0f and <= 1f && Additivity is >= 0f and <= 1f && Crowding >= 0f, ImagingReason.Range, (Softness, Additivity, Crowding))
              from outline in Outline.Map(static shape => shape with { Placement = shape.Placement with { Center = UnitPoint.Center } })
                  .Traverse(shape => shape.Field(context.Canvas).Map(field => (Field: field, Radius: shape.Reach(context.Canvas, Vector2.Zero)))).As()
              from colors in context.Ramp(Colors)
              from placed in context.Populated(input, Elements, Clusters, Clock.At(context).Held)
              select Some<EffectResult>(new EffectResult.Layer(context.Drawn(new ProceduralField.PopulationLayer(placed, colors) {
                  Center = DistanceField.Point(context.Canvas, Placement.Center), Turn = Placement.Rotation, Outline = outline, Softness = Softness, Thinness = (float)Thinness, Additivity = Additivity, Crowding = Crowding,
              })));
}
