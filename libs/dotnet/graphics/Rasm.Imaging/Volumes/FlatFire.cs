using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Volumes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A fire in front of a picture whose camera nobody knows, as a photograph, with the sparks it throws and the air that shimmers above it")]
public sealed record FlatFire : IEffect<FlatFire> {
    public static FlatFire Default { get; } = new();
    public static FlatFire Bonfire { get; } = new() { Scene = VolumeScene.Bonfire, Side = UnitsNet.Length.FromMeters(9) };
    public static FlatFire Torch { get; } = new() { Scene = VolumeScene.Torch, Side = UnitsNet.Length.FromCentimeters(90), Sparks = None };
    public static FlatFire Candle { get; } = new() { Scene = VolumeScene.Candle, Side = UnitsNet.Length.FromCentimeters(8), Sparks = None };
    public static FlatFire Lighter { get; } = new() { Scene = VolumeScene.Lighter, Side = UnitsNet.Length.FromCentimeters(6), Sparks = None };
    public static FlatFire GasJet { get; } = new() { Scene = VolumeScene.GasJet, Side = UnitsNet.Length.FromCentimeters(7), Sparks = None };

    // --- [FLAMES]

    [Description("Flames and smoke in meters. In their world x runs to the right of the picture, z up it and y into it")]
    public VolumeScene Scene { get; init; } = VolumeScene.Campfire;

    [Description("Where the middle of that world stands in the picture, and its turn there")]
    public FieldPlacement Placement { get; init; } = FieldPlacement.Default with { Center = UnitPoint.Bottom };

    [Description("Distance the short side of the picture stands for"), Range(1e-3d, double.PositiveInfinity), Usual(0.05d, 20d)]
    public UnitsNet.Length Side { get; init; } = UnitsNet.Length.FromMeters(2);

    [Description("Colors of its flames from the coolest to the hottest, in place of the light of their fuel. Smoke and lamps then have no part")]
    public Option<ColorRamp> Colors { get; init; }

    // --- [AIR]

    [Description("Sparks that rise with the folds of the flames and go out where the hot air ends")]
    public Option<Scatter> Sparks { get; init; } = new Scatter(ShortSideLength.Create(0.032f), ShortSideLength.Create(0.0018f)) {
        Density = 0.16f, Brightness = 3f, Sizes = Distribution.PerLevel(0.75f, 1), Life = NodaTime.Duration.FromSeconds(1.1d), Onset = 0.08f,
    };

    [Description("Heat sparks glow at, from those that have cooled to fresh ones, where the flames have no colors of their own")]
    public Blackbody Embers { get; init; } = new(UnitsNet.Temperature.FromKelvins(1150), UnitsNet.Temperature.FromKelvins(2050));

    [Description("How hot air above the flames bends what is seen through it")]
    public Option<Turbulence> Shimmer { get; init; } = new Turbulence {
        Noise = new NoiseSource(Perlin.Default, ShortSideLength.Create(0.05f), ShortSideLength.Create(0.17f)) {
            Octaves = new Octaves { Detail = 3f, Roughness = 0.5f, Lacunarity = 2.1f }, DriftY = 1.35f, Evolution = 1.05f,
        },
        Amount = new Vector2(0.006f, 0.0026f),
    };

    // --- [LOWERING]

    private Seq<Volume> Flames => Scene.Volumes.Filter(static volume => volume.Form is VolumeForm.Flame);

    public EffectNeeds Needs
        => (Sparks.IsSome || Scene.Volumes.Exists(static volume => volume.Moves) ? Scene.Clock.Needs : EffectNeeds.None)
            + Sparks.Map(static scatter => scatter.Needs).IfNone(EffectNeeds.None) + Shimmer.Map(static air => air.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from camera in context.Flat(Placement, Side)
           let frame = context.Frame(Placement)
           from within in new DistanceField.Inverted(Flames.Fold((DistanceField)new DistanceField.Empty(), (held, flame) => new DistanceField.Joined(held, Plume(flame), ShapeOperation.Union, 0f)))
               .Drawn(Placement, context.Canvas)
           let heat = context.Drawn(within.Through(
               static share => share * share, float.Max(0.32f * Flames.Map(flame => Share(flame.Flame.Width)).Fold(0f, float.Max), 1f / context.Canvas.ShortSide)))
           let behind = Shimmer.Filter(static air => !air.Idle).Fold(input, (held, air) => held.Through(new Warp(new WarpMap.Drawn(
               air, context.Seeded(air.Seed), air.Noise.Animated ? air.Clock.At(context).Held.TotalSeconds : 0d) { Share = new VaryingNumber(1f, Coverage: Some(heat)) }) { Sampler = air.Sampler }))
           from colors in Colors.Traverse(context.Ramp).As()
           from burning in colors.Match(
               Some: ramp => Fin.Succ(toSeq(Flames.OrderByDescending(static flame => flame.Floor.Y)).Fold(behind, (under, flame) => BlendingMode.Normal.Composite(under, Painted(flame, ramp, frame, context), 1f, []))),
               None: () => Scene.Seen(behind, camera, None, context))
           from sparks in Sparks.Traverse(scatter => Thrown(scatter, input, heat, colors, context)).As()
           select Some<EffectResult>(sparks.Fold(burning, (under, thrown) => BlendingMode.Normal.Layered(under, thrown, 1f, [], context.Blending, addsLight: true)));

    private float Share(UnitsNet.Length length) => (float)(length / Side).ToDouble();

    [Description("Hot air above a flame in short sides from the middle of the world")]
    private DistanceField.Capsule Plume(Volume burning) {
        Flame flame = burning.Flame;
        (float width, float height) = (Share(flame.Width), Share(flame.Height));
        Vector2 root = new Vector2(burning.Floor.X, burning.Floor.Z) / (float)Side.Meters;
        return new(root + new Vector2(0f, 0.24f * height), root + 1.45f * height * new Vector2(flame.Lean.X, 1f), 0.36f * width, 0.72f * width);
    }

    private Picture Painted(Volume flame, RampTable colors, Matrix3x2 frame, EffectContext context)
        => context.Generated(new PaintedFlame(
            flame, colors, context.Encoding, frame * Matrix3x2.CreateScale((float)Side.Meters) * Matrix3x2.CreateTranslation(-flame.Floor.X, -flame.Floor.Z),
            Scene.Clock.At(context).Time.TotalSeconds, context.Stream) { Slices = Scene.View.March.Samples });

    private Fin<Picture> Thrown(Scatter scatter, Picture input, Picture heat, Option<RampTable> colors, EffectContext context)
        => from placed in context.Scattered(input, scatter, Scene.Clock.At(context).Held)
           from glow in colors.Match(Some: static ramp => Fin.Succ(ramp), None: () => Embers.Glow(context.Working, radiance: 4f))
           let risen = Share(UnitsNet.Length.FromMeters(Flames.Map(static flame => flame.Rise).Fold(0f, float.Max))) * placed.Time
           select context.Drawn(new PopulationLayer(new PointPopulation(placed with {
               Travel = placed.Travel + new Vector2(0f, (float)risen),
               Density = placed.Density.Coverage.IsSome ? placed.Density : placed.Density with { Coverage = Some(heat) },
           }), glow) { Center = DistanceField.Point(context.Canvas, Placement.Center), Turn = Placement.Rotation, Softness = 0.8f, Additivity = 1f });
}

[Description("A flame in colors from its coolest to its hottest, before nothing")]
public sealed record PaintedFlame(
    Volume Burning, RampTable Colors, ColorEncoding Encoding, [property: Description("Takes a pixel to meters from the root, up along the second axis")] Matrix3x2 Frame, double Time, uint Stream)
    : PictureGenerator {
    [Description("Slices through its depth")] public int Slices { get; init; } = 8;
}
