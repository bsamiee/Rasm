using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Volumes;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MATTER]

[Description("Cells of a volume on the graphics card, with the unit, box and edges they are read by, as a solver gives them")]
public sealed record VolumeGrid(KernelVolume Cells, field_picture Reading);

public sealed partial record Volume {
    [Description("Middle of the floor of its box in the world, where a flame stands")]
    public Vector3 Floor { get; init; }

    [Description("Turn of its box in the world")]
    public Quaternion Turn { get; init; } = Quaternion.Identity;

    [Description("Way in meters its billows and wisps travel each second in the world, as wind carries them")]
    public Vector3 Wind { get; init; }

    [Description("Times a second its billows turn into others"), Range(0d, double.PositiveInfinity), Usual(0d, 1d)]
    public float Change { get; init; }

    [Description("Way in meters a flame's folds rise each second"), Range(0d, double.PositiveInfinity), Usual(0d, 5d)]
    public float Rise { get; init; }

    [Description("Number of the volume its density comes from, among those given with the picture, counted from 1. None for matter that fills the box evenly")]
    public Option<int> Density { get; init; }

    [Description("Number of the volume its heat comes from, which makes it glow and the air bend light")]
    public Option<int> Temperature { get; init; }

    [Description("Number of the volume that holds the fuel burned, which the bands of the fire turn to light")]
    public Option<int> Burning { get; init; }

    [Description("Number of the volume its color comes from, in place of the tint")]
    public Option<int> Color { get; init; }

    internal bool Moves => (Wind != Vector3.Zero || Change is not 0f) && Variation > 0f || (Form is VolumeForm.Flame && Rise is not 0f);
}

// --- [LIGHTS]

[Description("A lamp that shines into volumes. Its radiance is the light of its face in the values of the picture, linear Rec.709")]
public closed record VolumeLamp {
    [Description("So far away that its light comes from one direction, as the sun")]
    public sealed record Distant([property: Description("Direction toward it in the world")] Vector3 Direction, Vector3 Radiance) : VolumeLamp {
        public Angle Radius { get; init; } = Angle.FromDegrees(0.2665d);
    }

    public sealed record Sphere(Vector3 Center, UnitsNet.Length Radius, Vector3 Radiance) : VolumeLamp;

    [Description("A flat face that shines along across × up")]
    public sealed record Face(
        Vector3 Center, [property: Description("Half its width in meters, along the world")] Vector3 Across, [property: Description("Half its height")] Vector3 Up, Vector3 Radiance) : VolumeLamp {
        [Description("Cuts its corners into an ellipse")] public bool Round { get; init; }
        [Description("Power of the cosine off its axis. 0 shines evenly, as a softbox does, more gathers the light into a beam"), Range(0d, 1024d), Usual(0d, 16d)] public float Focus { get; init; }
    }

    public sealed record Tube(Vector3 Start, Vector3 End, UnitsNet.Length Radius, Vector3 Radiance) : VolumeLamp;
}

// --- [SCENE]

[Description("Fog, smoke, steam, ink and fire in boxes around a scene in meters, with the shafts of the lamps that shine through them. Sizes run along x, y and z of a box, y up and z against the second axis of the world")]
public sealed record VolumeScene : IEffect<VolumeScene> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);
    private static readonly VolumeView s_daylit = VolumeView.Standard with { Sky = new DomeLight { Above = new Vector3(0.25f, 0.3f, 0.38f), Below = new Vector3(0.08f) } };

    public static VolumeScene Default { get; } = Bank(Volume.Fog);
    public static VolumeScene Wisps { get; } = Bank(Volume.Wisps);
    public static VolumeScene Dust { get; } = Bank(Volume.Dust);
    public static VolumeScene Campfire { get; } = new() { Volumes = [Volume.Campfire with { Rise = 1.5f }] };
    public static VolumeScene Candle { get; } = new() { Volumes = [Volume.Candle] };
    public static VolumeScene Torch { get; } = new() { Volumes = [Volume.Torch with { Rise = 2f }] };

    [Description("Boxes of matter and flames, which may overlap. Up to 8 hold matter and the rest are flames"), MaxLength(64)]
    public Seq<Volume> Volumes { get; init; }

    [Description("Lamps, screens and the sun"), MaxLength(64)]
    public Seq<VolumeLamp> Lamps { get; init; }

    [Description("Light from above and below, and the care the volumes are drawn with")]
    public VolumeView View { get; init; } = s_daylit;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => (Volumes.Exists(static volume => volume.Moves) ? Clock.Needs : EffectNeeds.None) with { OptionalGuides = [PlaneRole.Depth] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.View.Map(camera => Some<EffectResult>(context.Field(
            new ProceduralField.Volumes(this, camera, Clock.At(context).Time.TotalSeconds, context.Stream) {
                Scene = Some(input.Converted(context.Encoding, s_light)), Depth = context.Guide(PlaneRole.Depth), Grids = context.Volumes,
            }).Converted(s_light, context.Encoding)));

    private static VolumeScene Bank(Volume matter)
        => new() { Volumes = [matter with { SizeX = UnitsNet.Length.FromMeters(80), SizeY = UnitsNet.Length.FromMeters(6), SizeZ = UnitsNet.Length.FromMeters(80), Feather = UnitsNet.Length.FromMeters(2) }] };
}
