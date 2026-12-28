using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Waves of a sea on the graphics card, square tiles that repeat, one for each band of lengths, with what lies on them, as a solver gives them")]
public sealed record SeaRelief(
    [property: Description("Two layers for each band: displacement in meters and shear, then slope and stretch along both axes of the water")] KernelVolume Waves, effect_water_bands Bands) {
    [Description("Age of the foam, a layer for each ring of its region")] public Option<(KernelVolume Ages, effect_water_window Region)> Foam { get; init; }
    [Description("Heights in meters that ride on the waves, one cell deep in a level box of the world, as rings from a hull, a wall or a finger, and the greatest of them, up or down")] public Option<(VolumeGrid Heights, UnitsNet.Length Highest)> Ripples { get; init; }
    [Description("A layer for each band, for what floats on the sea: velocity of the surface in meters a second, then its upward acceleration")] public Option<KernelVolume> Motion { get; init; }
}

[Description("Sea, lake or harbor in a scene in meters, level or raised by a solved sea. It mirrors the scene and its sky, shows the ground through clear water and carries foam. The water lies along x and z of the ground, where x is that of the world and z runs against its second axis")]
public sealed record Sea : IEffect<Sea> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public static Sea Default { get; } = new();
    public static Sea Harbor { get; } = new() { Look = WaterLook.Harbor };
    public static Sea Peat { get; } = new() { Look = WaterLook.Peat };

    [Description("Color, clearness and foam of the water")]
    public WaterLook Look { get; init; } = WaterLook.Sea;

    [Description("Number of the sea that raises it, among those given with the picture, counted from 1. The water is level without one")]
    public Option<int> Waves { get; init; } = 1;

    [Description("Height of the still water in the world")]
    public UnitsNet.Length Level { get; init; }

    [Description("Sun, moon and lamps that glitter on it"), MaxLength(16)]
    public Seq<EffectLamp> Lamps { get; init; }

    [Description("Steps a ray takes to the waves, and a reflection through the scene. More keep far crests whole"), Range(1, 128), Usual(12d, 48d)]
    public int Steps { get; init; } = 24;

    [Description("Steps a ray takes through the water"), Range(1, 32), Usual(4d, 12d)]
    public int Samples { get; init; } = 8;

    public EffectNeeds Needs => EffectNeeds.None with { OptionalGuides = [PlaneRole.Depth] };

    [Description("Water mirrors the scene of the whole picture, so a window reads its own pixels alone")]
    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Bind(reads => Drawn(new Picture.Frame(), context, Some((Input: (Picture)new Picture.Frame(), Context: context))).Bind(water => reads(water)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Surveyed().Bind(whole => Drawn(input, context, whole)).Map(water => Some<EffectResult>(context.Field(water).Converted(s_light, context.Encoding)));

    private Fin<ProceduralField.Sea> Drawn(Picture input, EffectContext context, Option<(Picture Input, EffectContext Context)> whole)
        => context.View.Map(camera => new ProceduralField.Sea(this, input.Converted(context.Encoding, s_light), camera) {
            Depth = context.Guide(PlaneRole.Depth), Relief = Waves.Bind(number => context.Seas.At(number - 1)), Surroundings = context.Surroundings, Window = context.Window,
            Whole = whole.Map(static held => held.Input.Converted(held.Context.Encoding, s_light)), WholeDepth = whole.Bind(static held => held.Context.Guide(PlaneRole.Depth)),
        });
}
