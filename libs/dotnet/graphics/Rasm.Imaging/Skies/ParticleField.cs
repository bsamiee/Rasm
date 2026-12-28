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
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Dust, motes and lights that float between the camera and the scene, in depth, through the opening of a lens and an open shutter")]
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

    [Description("Places, sizes and light of the nearest particles. Farther ones are copies of them, smaller and slower")]
    public Scatter Elements { get; init; } =
        new(ShortSideLength.Create(0.093f), ShortSideLength.Create(0.0024f)) { Density = 0.38f, Brightness = -0.5f, Levels = 3, Sizes = Distribution.PerLevel(1.15f, 3), Lights = Distribution.PerLevel(-0.25f, 3), LightByRank = -1f };

    [Description("Light particles give off, each a color of its own along the ramp")]
    public ColorRamp Colors { get; init; } = Ramps.Between(
        new Unicolour(ColourSpace.RgbLinear, 1d, 0.72d, 0.28d), new Unicolour(ColourSpace.RgbLinear, 1d, 0.90d, 0.62d));

    [Description("Stops of that light, and none lets them only cover")] public Option<float> Radiance { get; init; } = -0.35f;

    [Description("What a particle looks like without its light, with how much it hides")]
    public ColorRamp Coating { get; init; } = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.035d, 0.028d, 0.022d, 0.82d));

    [Description("Whether particles hide what is behind them, or only add light to it")] public bool Covering { get; init; } = true;

    [Description("Width of a particle's soft edge as a share of its radius")]
    [Range(0d, 1d)]
    public float Softness { get; init; } = 0.9f;

    [Description("Radius over which particles gather the light of the picture around them, and none shows them in their own colors")]
    public Option<ShortSideLength> Diffusion { get; init; }

    [Description("Share of its light a particle loses and wins back as it turns")]
    [Range(0d, 1d)] public float Twinkle { get; init; } = 0.4f;

    [Description("How often it does so each second")]
    [Range(0d, double.PositiveInfinity)] public float TwinkleRate { get; init; } = 1.5f;

    [Description("Share of the picture that particles too fine to see singly cover, in which the farther ones fade")]
    [Range(0d, 1d)] public float Haze { get; init; }

    // --- [MOTION]

    public Angle Heading { get; init; } = Angle.FromDegrees(40);
    [Description("Short sides the nearest particles travel each second")] public float ScreenSpeed { get; init; } = 0.02f;
    [Description("Farthest an eddy carries a particle from its way"), Range(0d, double.PositiveInfinity)] public Option<ShortSideLength> Turbulence { get; init; } = ShortSideLength.Create(0.02f);
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public ShortSideLength Eddy { get; init; } = ShortSideLength.Create(0.2f);
    [Description("Turns the eddies take each second")] public float Evolution { get; init; } = 0.16f;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    // --- [DEPTH]

    [Description("Distance of the farthest particles over that of the nearest")]
    [Range(1d, double.PositiveInfinity)]
    public float Depth { get; init; } = 6f;

    [Description("Share of the way to the next layer over which the particles of one are spread")]
    [Range(0d, double.PositiveInfinity)]
    public float DepthVariation { get; init; } = 1f;

    [Description("Distance of the nearest particles, which hides those behind the scene. None lets all lie before it")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)]
    public Option<UnitsNet.Length> Nearest { get; init; }

    [Description("Way from the nearest particles, 0, to the farthest, 1, at which the lens is sharp")] public float Focus { get; init; } = 0.5f;

    // --- [LENS]

    [Description("Exposure over which a particle that travels is drawn as a streak")]
    public Shutter Shutter { get; init; } = Shutter.Cine;

    public Iris Aperture { get; init; } = Iris.Round;
    [Description("Radius the lens adds to a particle far out of focus. None keeps all sharp")] public Option<ShortSideLength> Defocus { get; init; } = ShortSideLength.Create(0.0042f);
    [Description("Difference in radius between red and blue")] public float Fringe { get; init; }
    [Description("Extra light at the rim of each disc out of focus")]
    [Range(0d, double.PositiveInfinity)] public float Rim { get; init; }
    [Description("Share of a disc's radius that rim takes")]
    [Range(0d, 1d)] public float RimWidth { get; init; } = 0.22f;
    [Description("How strongly the pupil clips discs toward the corners")]
    [Range(0d, 1d)] public float CatEye { get; init; }

    // --- [LOWERING]

    private bool Visible => !Elements.IsEmpty && Aperture.Obstruction is not 1f && (Covering || Radiance.IsSome);

    private int Layers => (ScreenSpeed is not 0f || Nearest.IsSome) && DepthVariation > 0f && Depth > 1f ? 4 : 1;

    [Description("The particles, whose light follows a noise as fine as they stand apart")]
    private Scatter Glinting
        => Twinkle is 0f ? Elements : Elements with {
            Brightness = Elements.Brightness with {
                Least = Elements.Brightness.Follows.IsSome ? Elements.Brightness.Least : 0f,
                Follows = new Coverage(Elements.Brightness.Follows.Map(static place => place.Layers).IfNone([]).Add(new CoverageLayer(new CoverageSource.Clouds(NoiseSource.Default with {
                    ScaleX = ShortSideLength.Create((float)Elements.Spacing / 2f),
                    ScaleY = ShortSideLength.Create((float)Elements.Spacing / 2f),
                    Evolution = TwinkleRate,
                }, Elements.Seed) { Clock = Clock }) {
                    Response = ResponseCurve.Validated([new UnitPoint(Fraction.MinValue, Fraction.Clamped(1f - Twinkle)), new UnitPoint(Fraction.MaxValue, Fraction.MaxValue)]).ThrowIfFail(),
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

    [Description("Short sides particles so far away travel each second, right and down")]
    private Vector2 Way(float distance) => ScreenSpeed / distance * new Vector2(float.Cos((float)Heading.Radians), -float.Sin((float)Heading.Radians));

    [Description("A layer whose elements travel so many short sides a second, as the shutter exposes it. None where they stay within a pixel")]
    private Fin<Option<MotionBlur>> Exposed(Picture drawn, EffectContext context, Vector2 travel, uint layer) {
        float crossed = travel.Length() * (float)Shutter.Seconds.TotalSeconds;
        return crossed * context.Canvas.ShortSide <= 0.5f ? Option<MotionBlur>.None
            : from radius in ShortSideLength.Validated(crossed)
              from moved in Picture.Table([new Vector4(travel * context.Canvas.ShortSide, 1f, 0f)])
              select Some(new MotionBlur(drawn, Shutter, NodaTime.Duration.FromSeconds(1), radius, CameraMotionBlur.Default.Taps) {
                  Motion = new Picture.Filtered(moved, new ImageFilter.Scale(context.Extent, Resampling.Nearest)), Seed = context.Seeded(Elements.Seed, layer), Window = context.Window,
              });
    }

    [Description("The mean of the particles in every pixel, as dense as each layer of it needs to be for all of them to cover their share")]
    private Fin<Picture> Veil(RampTable inks, EffectContext context) {
        Vector4 sum = inks.Samples.Aggregate(Vector4.Zero, static (held, ink) => held + new Vector4(ink.AsVector3() * ink.W, ink.W));
        return context.Associated([new Vector4(sum.AsVector3() / sum.W, 1f - float.Pow(1f - Haze, 1f / Layers))])
            .Map(Picture (texel) => new Picture.Filtered(texel, new ImageFilter.Scale(context.Extent, Resampling.Nearest)));
    }

    [Description("Light and cover of a particle in one color")]
    private Vector4 Inked(Vector4 light, Vector4 coating) {
        float cover = Covering ? float.Max(coating.W, 1f / 256f) : 1f;
        Vector3 given = light.AsVector3() * light.W * Radiance.Map(float.Exp2).IfNone(0f);
        return new Vector4(Covering ? coating.AsVector3() + given / cover : given, cover);
    }
}
