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

public sealed record ParticleField(
    float Evolution = 0.16f, float Depth = 6f, float DepthVariation = 1f, float Focus = 0.5f, float Fringe = 0f, float Fade = 0f, bool Covering = true,
    float Incandescence = 0f, float Twinkle = 0.4f, float TwinkleRate = 1.5f) : IEffect<ParticleField>, IDomains<ParticleField> {
    public static Seq<DomainRule<ParticleField>> Domains { get; } = [
        DomainRule.Of(static (ParticleField state) => state.Elements.Density.Value, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    private static readonly ColorRamp s_dustColors = Ramps.Between(
            new Unicolour(ColourSpace.RgbLinear, 1d, 0.72d, 0.28d), new Unicolour(ColourSpace.RgbLinear, 1d, 0.90d, 0.62d));
    private static readonly ColorRamp s_dustCoating = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.035d, 0.028d, 0.022d, 0.82d));

    public static ParticleField Default { get; } = new();

    public static ParticleField Sparks { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.048f), ShortSideLength.Create(0.0022f)) {
            Density = 0.74f,
            Brightness = 0.85f,
            Levels = 3,
            Sizes = Patterns.Distribution.PerLevel(0.85f, 3),
            Lights = Patterns.Distribution.PerLevel(1.2f, 3),
            Life = NodaTime.Duration.FromSeconds(1.8d),
            Onset = 0.05f,
        },
        Depth = 4.5f,
        Fade = 1f,
        Covering = true,
        Incandescence = 1f,
        Aperture = new Iris { Blades = 6, Roundness = 0.5f },
        Twinkle = 0.3f,
        TwinkleRate = 6f,
        Softness = 0.55f,
        Heading = Angle.FromDegrees(84),
        ScreenSpeed = 1.05f,
        Gravity = Acceleration.FromMetersPerSecondSquared(1.05d),
        Emitter = new UnitPoint(Fraction.Clamped(0.67f), Fraction.Clamped(0.8f)),
        EmitterRadius = ShortSideLength.Create(0.145f),
        Launch = Angle.FromDegrees(95),
        Turbulence = ShortSideLength.Create(0.03f),
        Eddy = ShortSideLength.Create(0.12f),
        Defocus = ShortSideLength.Create(0.0022f),
        Shutter = NodaTime.Duration.FromSeconds(1d / 18d),
        Coating = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.018d, 0.013d, 0.01d, 0.98d)),
        Emission = new(UnitsNet.Temperature.FromKelvins(1100d), UnitsNet.Temperature.FromKelvins(3500d)),
        Cooling = 1f,
        Radiance = 4.4f,
    };

    public static ParticleField Embers { get; } = Sparks with {
        Elements = new Scatter(ShortSideLength.Create(0.072f), ShortSideLength.Create(0.0025f)) {
            Evenness = 0.2f,
            Density = 0.2f,
            Brightness = 0.5f,
            Levels = 4,
            Sizes = Patterns.Distribution.PerLevel(0.72f, 4),
            Lights = Patterns.Distribution.PerLevel(0.9f, 4),
            Life = NodaTime.Duration.FromSeconds(2.4d),
            Onset = 0.12f,
        },
        Emitter = None,
        Gravity = Acceleration.Zero,
        ScreenSpeed = 0.16f,
        Heading = Angle.FromDegrees(78),
        Launch = Angle.Zero,
        Turbulence = ShortSideLength.Create(0.042f),
        Shutter = NodaTime.Duration.FromSeconds(1d / 24d),
        Emission = new(UnitsNet.Temperature.FromKelvins(1000d), UnitsNet.Temperature.FromKelvins(2650d)),
        Radiance = 3.8f,
    };

    public static EffectLook<ParticleField> CellRain { get; } = new(nameof(CellRain), Default with {
        Elements = new Scatter(ShortSideLength.Create(PixelExtent.Reference.Across(0.05f)), ShortSideLength.Create(PixelExtent.Reference.Across(0.005f))) {
            Density = 1f, Levels = 4,
        },
        Depth = 4f,
        Focus = 1f,
        Twinkle = 0f,
        Covering = true,
        Colors = Ramps.White,
        Coating = Ramps.White,
        Radiance = None,
        Softness = 0f,
        Heading = Angle.FromDegrees(-90),
        ScreenSpeed = 24f * 0.05f * 0.5f * float.Hypot(0.4f, 0.5f) * PixelExtent.Reference.Across(1f / 2f),
        Turbulence = ShortSideLength.Create(PixelExtent.Reference.Across(0.12f / 2f / 2f)),
        Eddy = ShortSideLength.Create(PixelExtent.Reference.Across(1f / 2f / 1.6f)),
        Defocus = None,
        Aperture = new Iris { Blades = 4, Rotation = Angle.FromDegrees(45), Roundness = 0f },
    }) { Exposure = 2f, Blend = BlendingMode.Add };

    public static ParticleField Starfield { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.028f), ShortSideLength.Create(0.0007f)) { Density = 0.22f, Brightness = -3.4f, Levels = 5, Sizes = Patterns.Distribution.PerLevel(0.38f, 5), Lights = Patterns.Distribution.PerLevel(2.4f, 5) },
        Depth = 1f,
        Covering = false,
        Colors = Ramps.White,
        Coating = Ramps.White,
        Incandescence = 1f,
        TwinkleRate = 2f,
        Softness = 1f,
        ScreenSpeed = 0f,
        Turbulence = None,
        Defocus = None,
        Aperture = Iris.Round,
        Radiance = 2.6f,
        Emission = new(UnitsNet.Temperature.FromKelvins(3000d), UnitsNet.Temperature.FromKelvins(12_000d)),
    };

    public static ParticleField BokehLights { get; } = Default with {
        Elements = new Scatter(ShortSideLength.Create(0.21f), ShortSideLength.Create(0.033f)) {
            Evenness = 0.4f, Density = 0.32f, Brightness = -0.8f, Levels = 3, Sizes = Patterns.Distribution.PerLevel(1.15f, 3), Lights = Patterns.Distribution.PerLevel(0.25f, 3),
        },
        Depth = 2.6f,
        DepthVariation = 0.85f,
        Focus = 1f,
        Fringe = 0.05f,
        Covering = true,
        ScreenSpeed = 0.007f,
        Defocus = ShortSideLength.Create(0.018f),
        Turbulence = None,
        Shutter = NodaTime.Duration.Zero,
        Softness = 0.25f,
        Rim = 0.55f,
        CatEye = 0.45f,
        Twinkle = 0f,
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

    [Description("Places, sizes, and light of the particles, each level farther away than the one before it")]
    public Scatter Elements { get; init; } =
        new(ShortSideLength.Create(0.093f), ShortSideLength.Create(0.0024f)) { Density = 0.38f, Brightness = -0.5f, Levels = 3, Sizes = Patterns.Distribution.PerLevel(1.15f, 3), Lights = Patterns.Distribution.PerLevel(-0.25f, 3), LightByRank = -1f };

    [Description("Width of a particle's soft edge as a share of its radius")] public float Softness { get; init; } = 0.9f;
    public Angle Heading { get; init; } = Angle.FromDegrees(40);
    [Description("Short sides the nearest particles travel each second")] public float ScreenSpeed { get; init; } = 0.02f;
    [Description("Downward gravitational acceleration")]
    public Acceleration Gravity { get; init; }
    [Description("Physical span of the shorter frame edge at the nearest particle distance")]
    public UnitsNet.Length FrameHeight { get; init; } = UnitsNet.Length.FromMeters(0.75d);
    [Description("Where new particles start. Leave unset to scatter them across the frame")]
    public Option<UnitPoint> Emitter { get; init; }
    [Description("Radius of the source as a share of the shorter frame edge")]
    public ShortSideLength EmitterRadius { get; init; } = ShortSideLength.Create(0.1f);
    [Description("Full angle of the launch cone about the heading")]
    public Angle Launch { get; init; }
    [Description("Frame height at which emitted particles bounce. Leave unset for free flight")]
    public Option<Fraction> Floor { get; init; }
    [Description("Extra light at the rim of each defocused disc")]
    [Range(0d, double.PositiveInfinity)] public float Rim { get; init; }
    [Description("How strongly the pupil clips discs toward the corners")]
    [Range(0d, 1d)] public float CatEye { get; init; }
    public NoiseBasis Basis { get; init; } = NoiseBasis.Perlin.Default;
    public ShortSideLength Eddy { get; init; } = ShortSideLength.Create(0.2f);
    public Iris Aperture { get; init; } = Iris.Round;
    public NodaTime.Duration Shutter { get; init; } = NodaTime.Duration.FromSeconds(0.5d / 24d);
    public ColorRamp Colors { get; init; } = s_dustColors;
    public ColorRamp Coating { get; init; } = s_dustCoating;
    public Blackbody Emission { get; init; } = Blackbody.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Option<ShortSideLength> Turbulence { get; init; } = ShortSideLength.Create(0.02f);
    public Option<ShortSideLength> Defocus { get; init; } = ShortSideLength.Create(0.0042f);
    [Description("Stops of light particles give off, and none lets them only cover")] public Option<float> Radiance { get; init; } = -0.35f;

    [Description("Share of its temperatures a particle cools through over its life, its light falling as it cools")]
    [Range(0d, 1d)]
    public float Cooling { get; init; }

    [Description("Share of the picture covered by particles too far to see singly")]
    [Range(0d, 1d)]
    public float Haze { get; init; }

    [Description("Radius over which particles gather the light of the picture around them, and none shows them in their own colors")]
    public Option<ShortSideLength> Diffusion { get; init; }

    [Description("Distance of the nearest particles, which hides those behind the scene where its depth is known")]
    public Option<UnitsNet.Length> Nearest { get; init; }

    [Description("Distance of the farthest particles. An unset distance uses the depth ratio")]
    public Option<UnitsNet.Length> Farthest { get; init; }

    private bool Visible => !Elements.IsEmpty && Aperture.Obstruction is not 1f && (Covering || Radiance.IsSome);

    public EffectNeeds Needs => Visible ? Elements.Needs + (Clock.Needs with { Guides = Nearest.IsSome ? [PlaneRole.Depth] : [] }) : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => !Visible ? Option<EffectResult>.None :
                from framing in Fault.Unless(FrameHeight > UnitsNet.Length.Zero && double.IsFinite(Gravity.MetersPerSecondSquared.ToDouble()), ImagingReason.Range, (FrameHeight, Gravity))
                from depths in Fault.Unless(Depth is >= 1f and < float.PositiveInfinity && DepthVariation is >= 0f and < float.PositiveInfinity
                    && Nearest.ForAll(static near => near > UnitsNet.Length.Zero) && Farthest.ForAll(far => Nearest.Exists(near => far >= near)),
                    ImagingReason.Range, (Depth, DepthVariation, Nearest, Farthest))
                from source in Fault.Unless(
                    Emitter.ForAll(_ => EmitterRadius > 0f && Elements.Life.Exists(static life => life > NodaTime.Duration.Zero))
                    && Launch.Radians.ToDouble() is >= 0d and <= double.Tau, ImagingReason.Range, (EmitterRadius, Elements.Life, Launch))
                from optics in Fault.Unless(Softness is >= 0f and < float.PositiveInfinity && Shutter >= NodaTime.Duration.Zero && Fade is >= 0f and <= 1f
                    && Rim is >= 0f and < float.PositiveInfinity && CatEye is >= 0f and <= 1f,
                    ImagingReason.Range, (Softness, Shutter, Fade, Rim, CatEye))
                let heading = float.SinCos((float)Heading.Radians)
                let velocity = ScreenSpeed * new Vector2(heading.Cos, -heading.Sin)
                let sway = Turbulence.Share
                from eddies in Fault.Unless(sway is >= 0f and < float.PositiveInfinity && (sway is 0f || Eddy > 0f), ImagingReason.Range, (sway, Eddy))
                from occlusion in Nearest.Traverse(near => context.Required(PlaneRole.Depth).Map(depth => (Depth: depth, Nearest: (float)near.Meters))).As()
                from inks in (context.Ramp(Colors), context.Ramp(Coating)).Apply(static (colors, coating) => (Colors: colors, Coating: coating)).As()
                from elements in context.Scattered(input, Elements, Clock.At(context).Held, reach: 0f)
                from emission in Emission.Glow(context.Working, radiance: 4f * Cooling)
                let extent = new Vector2(context.Extent.Width, context.Extent.Height) / context.Extent.ShortSide
                let emitter = Emitter.Map(at => new Vector4((at.Vector - Vector2.One / 2f) * extent, EmitterRadius,
                    Floor.Map(floor => ((float)floor - 0.5f) * extent.Y).IfNone(float.PositiveInfinity))).IfNone(Vector4.Zero)
                let ratio = Farthest.Bind(far => Nearest.Map(near => (float)(far / near))).IfNone(Depth)
                let field = new ProceduralField.Particles(
                    elements, Softness, velocity, Basis, Eddy, Evolution, ratio, DepthVariation, Focus, Aperture, Fringe, Shutter.TotalSeconds, Fade, Covering,
                    inks.Colors, inks.Coating, emission, Incandescence, Twinkle, TwinkleRate, sway, Defocus.Share, Radiance, Cooling, Covering ? Haze : 0f,
                    occlusion, context.Integration, context.Encoding, emitter, (float)Launch.Radians, Rim, CatEye,
                    (float)(Gravity.MetersPerSecondSquared.ToDouble() / FrameHeight.Meters.ToDouble()))
                let layer = context.Diffused(context.Field(field), input, Diffusion)
                select Some<EffectResult>(new EffectResult.Layer(layer) { AddsLight = !Covering });
}
