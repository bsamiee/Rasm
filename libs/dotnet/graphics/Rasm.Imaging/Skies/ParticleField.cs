using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Dust, motes and lights that float between the camera and the scene, in depth and through the opening of a lens")]
public sealed record ParticleField : IEffect<ParticleField>, IDomains<ParticleField> {
    private const int Layers = 4;

    public static Seq<DomainRule<ParticleField>> Domains { get; } = [
        DomainRule.Of(static (ParticleField state) => state.Elements.Density.Value, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    public static ParticleField Default { get; } = new();

    public static ParticleField BokehLights { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.21f), ShortSideLength.Create(0.033f)) {
            Evenness = 0.4f, Density = 0.32f, Brightness = -0.8f, Levels = 3, Sizes = Patterns.Distribution.PerLevel(1.15f, 3), Lights = Patterns.Distribution.PerLevel(0.25f, 3),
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
        new(ShortSideLength.Create(0.093f), ShortSideLength.Create(0.0024f)) { Density = 0.38f, Brightness = -0.5f, Levels = 3, Sizes = Patterns.Distribution.PerLevel(1.15f, 3), Lights = Patterns.Distribution.PerLevel(-0.25f, 3), LightByRank = -1f };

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

    // --- [MOTION]

    public Angle Heading { get; init; } = Angle.FromDegrees(40);
    [Description("Short sides the nearest particles travel each second")] public float ScreenSpeed { get; init; } = 0.02f;
    [Description("Farthest an eddy carries a particle from its way")] public Option<ShortSideLength> Turbulence { get; init; } = ShortSideLength.Create(0.02f);
    public ShortSideLength Eddy { get; init; } = ShortSideLength.Create(0.2f);
    [Description("Turns the eddies take each second")] public float Evolution { get; init; } = 0.16f;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    // --- [DEPTH]

    [Description("Distance of the farthest particles over that of the nearest")]
    [Range(1d, double.PositiveInfinity)]
    public float Depth { get; init; } = 6f;

    [Description("Share of the way to the next layer over which the particles of one are spread")]
    [Range(0d, double.PositiveInfinity)]
    public float DepthVariation { get; init; } = 1f;

    [Description("Way from the nearest particles, 0, to the farthest, 1, at which the lens is sharp")] public float Focus { get; init; } = 0.5f;

    // --- [LENS]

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

    private bool Deep => ScreenSpeed is not 0f && DepthVariation > 0f && Depth > 1f;

    public EffectNeeds Needs => Visible ? Elements.Needs + (ScreenSpeed is 0f && Turbulence.IsNone ? Elements.Timed(Clock) : Clock.Needs) : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => !Visible ? Option<EffectResult>.None
            : from depths in Fault.Unless(Depth is >= 1f and < float.PositiveInfinity && DepthVariation is >= 0f and < float.PositiveInfinity, ImagingReason.Range, (Depth, DepthVariation))
              from optics in Fault.Unless(Softness is >= 0f and <= 1f && Rim is >= 0f and < float.PositiveInfinity && RimWidth is >= 0f and <= 1f && CatEye is >= 0f and <= 1f,
                  ImagingReason.Range, (Softness, Rim, RimWidth, CatEye))
              from eddies in Fault.Unless(Turbulence.ForAll(sway => sway >= 0f && Eddy > 0f), ImagingReason.Range, (Turbulence, Eddy))
              let seconds = Clock.At(context).Held
              let layers = Deep ? Layers : 1
              from placed in context.Scattered(input, Elements with { Layers = layers, Recession = float.Pow(Depth, 1f / layers) }, seconds, reach: 0f)
              from colors in context.Ramp(Colors)
              from coating in context.Ramp(Coating)
              from inks in RampTable.From([.. colors.Samples.Zip(coating.Samples, Inked)])
              let heading = double.SinCos(Heading.Radians)
              let layer = context.Drawn(new ProceduralField.PopulationLayer(new PointPopulation(placed with {
                  Travel = placed.Travel + ScreenSpeed * (float)seconds.TotalSeconds * new Vector2((float)heading.Cos, (float)heading.Sin),
              }), inks) {
                  Softness = Softness, Additivity = Covering ? 0f : 1f, Wind = (Turbulence.Share, Eddy, Evolution * (float)seconds.TotalSeconds),
                  Lens = Defocus.Map(radius => new PopulationLens(Aperture) {
                      Defocus = radius, Focus = float.Pow(Depth, -Focus), Spread = float.Pow(Depth, DepthVariation / layers), Fringe = Fringe, Clipping = CatEye, Rim = Rim, RimWidth = RimWidth,
                  }),
              })
              select Some<EffectResult>(new EffectResult.Layer(context.Diffused(layer, input, Diffusion)) { AddsLight = !Covering });

    [Description("Light and cover of a particle in one color")]
    private Vector4 Inked(Vector4 light, Vector4 coating) {
        float cover = Covering ? float.Max(coating.W, 1f / 256f) : 1f;
        Vector3 given = light.AsVector3() * light.W * Radiance.Map(float.Exp2).IfNone(0f);
        return new Vector4(Covering ? coating.AsVector3() + given / cover : given, cover);
    }
}
