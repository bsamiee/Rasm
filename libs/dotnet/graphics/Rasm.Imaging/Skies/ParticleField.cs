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

public sealed record ParticleField : IEffect<ParticleField>, IDomains<ParticleField> {
    public static Seq<DomainRule<ParticleField>> Domains { get; } = [
        DomainRule.Of(static (ParticleField state) => state.Elements.Density.Value, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    public static ParticleField Default { get; } = new();

    public static ParticleField BokehLights { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.21f), ShortSideLength.Create(0.033f)) {
            Evenness = 0.4f, Density = 0.32f, Brightness = -0.8f, Levels = 3, Sizes = Distribution.PerLevel(1.15f, 3), Lights = Distribution.PerLevel(0.25f, 3),
        },
        Depth = 2.6f,
        DepthVariation = 0.85f,
        Focus = 1f,
        Fringe = 0.05f,
        ScreenSpeed = 0.007f,
        Defocus = ShortSideLength.Create(0.018f),
        Turbulence = None,
        Softness = 0.25f,
        Rim = 0.55f,
        CatEye = 0.45f,
        Radiance = -0.25f,
        Twinkle = 0f,
        Shutter = Shutter.Instant,
        Colors = Ramps.Between(
            new Unicolour(ColourSpace.RgbLinear, 1d, 0.46d, 0.09d), new Unicolour(ColourSpace.RgbLinear, 0.16d, 0.52d, 1d)),
        Coating = Ramps.Between(
            new Unicolour(ColourSpace.RgbLinear, 0.04d, 0.0184d, 0.0036d, 0.4d), new Unicolour(ColourSpace.RgbLinear, 0.0064d, 0.0208d, 0.04d, 0.4d)),
    };

    public static ParticleField DustInLight { get; } = Default with {
        Elements = Default.Elements with {
            Density = new Varying<float>(0.85f) {
                Follows = Some<Coverage>(new CoverageSource.Shape(ShapePrimitive.Default with {
                    Width = ShortSideLength.Create(0.64f),
                    Height = ShortSideLength.Create(0.11f),
                    Placement = FieldPlacement.Default with { Rotation = Angle.FromDegrees(28) },
                }, ShortSideLength.Create(0.1f))),
            },
        },
        Colors = Ramps.Between(
            new Unicolour(ColourSpace.RgbLinear, 1d, 0.62d, 0.16d), new Unicolour(ColourSpace.RgbLinear, 1d, 0.82d, 0.42d)),
        Coating = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.025d, 0.02d, 0.015d, 0.9d)),
        Radiance = -0.15f,
    };

    // --- [MATTER]

    public Scatter Elements { get; init; } =
        new(ShortSideLength.Create(0.093f), ShortSideLength.Create(0.0024f)) { Density = 0.38f, Brightness = -0.5f, Levels = 3, Sizes = Distribution.PerLevel(1.15f, 3), Lights = Distribution.PerLevel(-0.25f, 3), LightByRank = -1f };

    public ColorRamp Colors { get; init; } = Ramps.Between(
        new Unicolour(ColourSpace.RgbLinear, 1d, 0.72d, 0.28d), new Unicolour(ColourSpace.RgbLinear, 1d, 0.90d, 0.62d));

    public Option<float> Radiance { get; init; } = -0.35f;

    public ColorRamp Coating { get; init; } = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.035d, 0.028d, 0.022d, 0.82d));

    public bool Covering { get; init; } = true;

    [Range(0d, 1d)]
    public float Softness { get; init; } = 0.9f;

    public Option<ShortSideLength> Diffusion { get; init; }

    [Range(0d, 1d)] public float Twinkle { get; init; } = 0.4f;

    [Range(0d, double.PositiveInfinity)] public float TwinkleRate { get; init; } = 1.5f;

    [Range(0d, 1d)] public float Haze { get; init; }

    // --- [MOTION]

    public Angle Heading { get; init; } = Angle.FromDegrees(40);
    public float ScreenSpeed { get; init; } = 0.02f;
    [Range(0d, double.PositiveInfinity)] public Option<ShortSideLength> Turbulence { get; init; } = ShortSideLength.Create(0.02f);
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public ShortSideLength Eddy { get; init; } = ShortSideLength.Create(0.2f);
    public float Evolution { get; init; } = 0.16f;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    // --- [DEPTH]

    [Range(1d, double.PositiveInfinity)]
    public float Depth { get; init; } = 6f;

    [Range(0d, double.PositiveInfinity)]
    public float DepthVariation { get; init; } = 1f;

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)]
    public Option<UnitsNet.Length> Nearest { get; init; }

    public float Focus { get; init; } = 0.5f;

    // --- [LENS]

    public Shutter Shutter { get; init; } = Shutter.Cine;

    public Iris Aperture { get; init; } = Iris.Round;
    public Option<ShortSideLength> Defocus { get; init; } = ShortSideLength.Create(0.0042f);
    public float Fringe { get; init; }
    [Range(0d, double.PositiveInfinity)] public float Rim { get; init; }
    [Range(0d, 1d)] public float RimWidth { get; init; } = 0.22f;
    [Range(0d, 1d)] public float CatEye { get; init; }

    // --- [LOWERING]

    private bool Visible => !Elements.IsEmpty && Aperture.Obstruction is not 1f && (Covering || Radiance.IsSome);

    private int Layers => (ScreenSpeed is not 0f || Nearest.IsSome) && DepthVariation > 0f && Depth > 1f ? 4 : 1;

    private Scatter Glinting
        => Twinkle is 0f ? Elements : Elements with {
            Brightness = Elements.Brightness with {
                Least = Elements.Brightness.Follows.IsSome ? Elements.Brightness.Least : 0f,
                Follows = new Coverage(Elements.Brightness.Follows.Map(static place => place.Layers).IfNone([]).Add(new CoverageLayer(new CoverageSource.Clouds(NoiseSource.Default with {
                    ScaleX = ShortSideLength.Create((float)Elements.Spacing / 2f),
                    ScaleY = ShortSideLength.Create((float)Elements.Spacing / 2f),
                    Evolution = TwinkleRate,
                }, Elements.Seed) { Clock = Clock }) {
                    Response = ResponseCurve.Sampled(2, at => Fraction.Clamped(1f - Twinkle * (float)at.Complement)),
                })),
            },
        };

    public EffectNeeds Needs
        => Visible ? Glinting.Needs + (ScreenSpeed is 0f && Turbulence.IsNone && Twinkle * TwinkleRate is 0f ? Elements.Timed(Clock) : Clock.Needs)
            + new EffectNeeds { Guides = Nearest.IsSome ? [PlaneRole.Depth] : [] } : EffectNeeds.None;

    public Option<EffectReach> Reach(EffectContext context)
        => !Visible ? new EffectReach(0)
            : from layers in Motes(new Picture.Frame(), context).ToOption()
              from gathered in context.Diffusing(Diffusion)
              from reach in EffectReach.Widest(layers, layer =>
                  from sites in layer.Population.Reach(context)
                  from streaked in layer.Exposure.Traverse((MotionBlur blur) => context.Reach(blur)).As()
                  select sites + streaked.IfNone(new EffectReach(0)))
              select reach + gathered;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => !Visible ? Option<EffectResult>.None
            : from scene in Nearest.Traverse(_ => context.Required(PlaneRole.Depth)).As()
              from layers in Motes(input, context)
              from veil in Covering && Haze > 0f ? Veil(layers[0].Population.Colors, context).Map(static even => Some(even)) : Option<Picture>.None
              let laid = layers.Map(layer => {
                  Picture streaked = layer.Exposure.Map(context.Generated).IfNone(layer.Drawn);
                  Picture covered = veil.Fold(streaked, static (motes, even) => BlendingMode.Normal.Composite(even, motes, 1f, []));
                  return (from plane in scene
                          from near in Nearest
                          let meters = (float)near.Meters * layer.Distance
                          select (Picture)new Picture.Masked(covered, [new Mask(MaskOperation.Multiply, MaskKey.Rising(PixelMeasure.Red, meters, meters * Spread), Some(plane), Inverted: false)])).IfNone(covered);
              })
              select Some<EffectResult>(new EffectResult.Layer(context.Diffused(laid.Aggregate((under, over) =>
                  BlendingMode.Normal.Composite(under, over, 1f, [], Covering ? AlphaComposition.SrcOver : AlphaComposition.Light, Some(context.Blending))), input, Diffusion)) { AddsLight = !Covering });

    // --- [LAYERS]

    private float Spread => float.Pow(Depth, DepthVariation / Layers);

    private Fin<Seq<(PopulationLayer Population, Picture Drawn, Option<MotionBlur> Exposure, float Distance)>> Motes(Picture input, EffectContext context) {
        float step = float.Pow(Depth, 1f / Layers);
        NodaTime.Duration time = Clock.At(context).Held;
        float seconds = (float)time.TotalSeconds;
        return from colors in context.Ramp(Colors)
               from coating in context.Ramp(Coating)
               from inks in RampTable.From([.. colors.Samples.Zip(coating.Samples, Inked)])
               from places in (Glinting with { Layers = Layers, Recession = step }).Fitted(context.Canvas)
               from layers in toSeq(Range(0, Layers)).Rev().Traverse(layer => {
                   float distance = float.Pow(step, layer);
                   Vector2 way = Way(distance);
                   return from receded in (places with { Layers = 1, ExpectedCount = None }).Receded(distance)
                          from placed in context.Scattered(input, receded, time, draw: (uint)layer)
                          let population = new PopulationLayer(new PointPopulation(placed with { Travel = placed.Travel + seconds * new Vector2(way.X, -way.Y) }), inks) {
                              Softness = Softness, Additivity = Covering ? 0f : 1f, Wind = (Turbulence.Share, Eddy, Evolution * seconds),
                              Lens = Defocus.Map(radius => new PopulationLens(Aperture) {
                                  Defocus = (float)radius / distance, Focus = distance * float.Pow(Depth, -Focus), Spread = Spread, Fringe = Fringe, Clipping = CatEye, Rim = Rim, RimWidth = RimWidth,
                              }),
                          }
                          let drawn = context.Drawn(population)
                          from exposure in Exposed(drawn, context, way, (uint)layer)
                          select (population, drawn, exposure, distance);
               }).As()
               select layers;
    }

    private Vector2 Way(float distance) => ScreenSpeed / distance * new Vector2(float.Cos((float)Heading.Radians), -float.Sin((float)Heading.Radians));

    private Fin<Option<MotionBlur>> Exposed(Picture drawn, EffectContext context, Vector2 travel, uint layer) {
        float crossed = travel.Length() * (float)Shutter.Seconds.TotalSeconds;
        return crossed * context.Canvas.ShortSide <= 0.5f ? Option<MotionBlur>.None
            : from radius in ShortSideLength.Validated(crossed)
              from moved in Picture.Table([new Vector4(travel * context.Canvas.ShortSide, 1f, 0f)])
              select Some(new MotionBlur(drawn, Shutter, NodaTime.Duration.FromSeconds(1), radius, CameraMotionBlur.Default.Taps) {
                  Motion = new Picture.Filtered(moved, new ImageFilter.Scale(context.Extent, Resampling.Nearest)), Seed = context.Seeded(Elements.Seed, layer), Window = context.Window,
              });
    }

    private Fin<Picture> Veil(RampTable inks, EffectContext context) {
        Vector4 sum = inks.Samples.Aggregate(Vector4.Zero, static (held, ink) => held + new Vector4(ink.AsVector3() * ink.W, ink.W));
        return context.Associated([new Vector4(sum.AsVector3() / sum.W, 1f - float.Pow(1f - Haze, 1f / Layers))])
            .Map(Picture (texel) => new Picture.Filtered(texel, new ImageFilter.Scale(context.Extent, Resampling.Nearest)));
    }

    private Vector4 Inked(Vector4 light, Vector4 coating) {
        float cover = Covering ? float.Max(coating.W, 1f / 256f) : 1f;
        Vector3 given = light.AsVector3() * light.W * Radiance.Map(float.Exp2).IfNone(0f);
        return new Vector4(Covering ? coating.AsVector3() + given / cover : given, cover);
    }
}
