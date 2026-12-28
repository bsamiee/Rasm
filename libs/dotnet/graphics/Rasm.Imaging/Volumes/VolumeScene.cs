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

namespace Rasm.Imaging.Volumes;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MATTER]

[Description("Cells of a volume on the graphics card, with the unit, box and edges they are read by, as a solver gives them. Its box lies in the world")]
public sealed record VolumeGrid(KernelVolume Cells, field_picture Reading) {
    [Description("A volume of the caller's own by the first corner of its box and its size in meters, its numbers taken as they stand. Without a size it lies over the whole of what reads it. "
        + "Lent with a digest, its texture stays as it is, and a solver that follows it can go back in time")]
    public static VolumeGrid Of(KernelVolume cells, Vector3 corner = default, Vector3 size = default)
        => new(cells, new field_picture {
            picture = new field_picture_slot { form = field_picture_form.volume }, sampling = field_sampling.linear, place = new field_placement { basis = field_basis.site, origin = corner }, extent = size,
        });

    [Description("Turn from the axes of its cells to those of the world")]
    public Quaternion Attitude
        => Quaternion.CreateFromAxisAngle(Vector3.UnitZ, Reading.place.turn.X) * Quaternion.CreateFromAxisAngle(Vector3.UnitX, Reading.place.turn.Y) * Quaternion.CreateFromAxisAngle(Vector3.UnitZ, Reading.place.turn.Z);

    [Description("Way that is up, along the axes of its cells. One without a size stands in the box of whatever reads it, whose second axis is up")]
    public Vector3 Up => Reading.extent == Vector3.Zero ? Vector3.UnitY : Vector3.Transform(Vector3.UnitZ, Quaternion.Conjugate(Attitude));

    [Description("The same cells over the whole of what reads them, each number so many times as great. A box that is moved or turned takes them along, where it was solved in its own axes")]
    public VolumeGrid Spread(float gain = 1f)
        => this with { Reading = Reading with { extent = default, scale = gain * (Reading is { scale: 0f, offset: 0f } ? 1f : Reading.scale), offset = gain * Reading.offset } };
}

public sealed partial record Volume {
    [Description("Middle of the floor of its box in the world, where a flame stands. A volume without a size stands where its density does")]
    public Vector3 Floor { get; init; }

    [Description("Turn of its box in the world")]
    public Quaternion Turn { get; init; } = Quaternion.Identity;

    [Description("Way in meters its billows and wisps travel each second in the world, as wind carries them")]
    public Vector3 Wind { get; init; }

    [Description("Way in meters a flame's folds rise each second"), Range(0d, double.PositiveInfinity), Usual(0d, 5d)]
    public float Rise { get; init; }

    [Description("Turns a flame's folds make each second"), Range(0d, double.PositiveInfinity), Usual(0d, 4d)]
    public float Turnover { get; init; }

    [Description("Number of the volume its density comes from, among those given with the picture, counted from 1. None for matter that fills the box evenly")]
    public Option<int> Density { get; init; }

    [Description("Number of the volume its heat comes from, which makes it glow and the air bend light")]
    public Option<int> Temperature { get; init; }

    [Description("Number of the volume that holds the fuel burned, which the bands of the fire turn to light")]
    public Option<int> Burning { get; init; }

    [Description("Number of the volume its color comes from, in place of the tint")]
    public Option<int> Color { get; init; }

    [Description("Grid of parcel displacements in meters, carried with the smoke to move its billows and wisps")]
    public Option<int> Origin { get; init; }

    [Description("Second displacement grid renewed half a period later, for a smooth change between the two patterns")]
    public Option<int> Alternate { get; init; }

    [Description("Time between fresh parcel origins in the flow. Zero takes one second")]
    public NodaTime.Duration Renewal { get; init; }

    [Description("This matter as solved volumes give it, each by its number, in the box they were solved in and as dense as they say. A flame gives up its own form for theirs")]
    public Volume Solved(int density, Option<int> temperature = default, Option<int> burning = default, Option<int> color = default, Option<int> origin = default, Option<int> alternate = default)
        => this with {
            Form = VolumeForm.Filled,
            Density = density,
            Temperature = temperature,
            Burning = burning,
            Color = color,
            Origin = origin,
            Alternate = alternate,
            Amount = 1f,
            SizeX = UnitsNet.Length.Zero,
            SizeY = UnitsNet.Length.Zero,
            SizeZ = UnitsNet.Length.Zero,
        };

    [Description("From the world into the axes of its box, y up from the middle of its floor, where a scene is solved for that box alone. A camera seen from there is its own frame times this one")]
    public Matrix4x4 Inside
        => Matrix4x4.CreateTranslation(-Floor) * Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(Turn)) * new Matrix4x4(1f, 0f, 0f, 0f, 0f, 0f, -1f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 1f);

    [Description("A way of the world in those axes, as its wind and its weight")]
    public Vector3 Inward(Vector3 way) => Vector3.TransformNormal(way, Inside);

    [Description("Numbers of the volumes it is read from")]
    internal Seq<int> Grids => Seq(Density, Temperature, Burning, Color, Origin, Alternate).Somes();

    internal bool Moves => !Grids.IsEmpty || Form is VolumeForm.Sprites || ((Wind != Vector3.Zero || Noise.Evolution is not 0f) && Variation > 0f) || (Form is VolumeForm.Flame && this is not { Rise: 0f, Turnover: 0f });
}

// --- [MASKS]

[Description("What stands before the lamps of a volume and cuts shafts into their light")]
public sealed record VolumeMask(LampMask Mask) : IDomains<VolumeMask> {
    public static Seq<DomainRule<VolumeMask>> Domains { get; } = [DomainRule.Of(static (VolumeMask state) => state.Picture, static _ => EffectFiles.Picture)];

    [Description("Picture of the light each part lets pass, in color, as of a window, a blind or leaves. Its rim goes on outside. None for a dark card, which passes nothing inside its rim")]
    public Option<string> Picture { get; init; }
}

// --- [SCENE]

[Description("Fog, smoke, steam, ink and fire in boxes around a scene in meters, with the shafts of the lamps that shine through them. Sizes run along x, y and z of a box, y up and z against the second axis of the world")]
public sealed record VolumeScene : IEffect<VolumeScene> {
    private const int MostShades = 8;

    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);
    private static readonly VolumeView s_daylit = VolumeView.Standard with { Sky = new DomeLight { Above = new Vector3(0.25f, 0.3f, 0.38f), Below = new Vector3(0.08f) } };

    public static VolumeScene Default { get; } = Bank(Volume.Fog);
    public static VolumeScene Wisps { get; } = Bank(Volume.Wisps);
    public static VolumeScene Dust { get; } = Bank(Volume.Dust);
    public static VolumeScene Smoke { get; } = new() { Volumes = [Volume.Smoke with { SizeX = UnitsNet.Length.FromMeters(3), SizeY = UnitsNet.Length.FromMeters(5), SizeZ = UnitsNet.Length.FromMeters(3), Feather = UnitsNet.Length.FromMeters(0.5) }] };
    public static VolumeScene Campfire { get; } = new() { Volumes = [Volume.Campfire with { Rise = 1.5f, Turnover = 1f }] };
    public static VolumeScene Bonfire { get; } = new() { Volumes = [Volume.Bonfire with { Rise = 3.5f, Turnover = 1f }] };
    public static VolumeScene Torch { get; } = Burning(Volume.Torch with { Rise = 2f, Turnover = 1.5f }, 5_000d);
    public static VolumeScene Candle { get; } = Burning(Volume.Candle with { Rise = 0.4f, Turnover = 0.5f }, 5_000d);
    public static VolumeScene Lighter { get; } = Burning(Volume.Candle with { Flame = Flame.Lighter, Fire = Fire.Gas, Rise = 0.35f, Turnover = 0.5f }, 5_000d);
    public static VolumeScene GasJet { get; } = Burning(Volume.GasJet with { Rise = 0.5f, Turnover = 0.5f }, 150d);

    [Description("Boxes of matter and flames, which may overlap. Up to 8 hold matter and the rest are flames"), MaxLength(64)]
    public Seq<Volume> Volumes { get; init; }

    [Description("Lamps, screens and the sun"), MaxLength(64)]
    public Seq<EffectLamp> Lamps { get; init; }

    [Description("Windows, blinds, leaves and cards that cut shafts into the light of every lamp behind them"), MaxLength(8)]
    public Seq<VolumeMask> Masks { get; init; }

    [Description("Lets the things of the scene, also those the picture does not show, cut shafts into the light of the first eight lamps. A host draws the scene from each of them")]
    public bool Shadows { get; init; } = true;

    [Description("Light from above and below, and the care the volumes are drawn with")]
    public VolumeView View { get; init; } = s_daylit;

    [Description("Light of flames and hot gas the picture shows as 1. Lamps and the sky state theirs in the values of the picture"), Range(1e-9d, double.PositiveInfinity), Usual(10d, 1e5d)]
    public UnitsNet.Luminance White { get; init; } = UnitsNet.Luminance.FromCandelasPerSquareMeter(2_000d);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => (Volumes.Exists(static volume => volume.Moves) ? Clock.Needs : EffectNeeds.None) with { OptionalGuides = [PlaneRole.Depth], Images = Masks.Choose(static mask => mask.Picture) };

    public Seq<SceneSight> Sights(EffectContext context) => Shadows ? Lamps.Take(MostShades).Map(Sight).Distinct().Strict() : [];

    [Description("Light is gathered along the ray of each pixel, so a window reads its own pixels and those a coarser grid is laid back from. Hot air that bends what stands behind it reads all of the picture")]
    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           from camera in context.View.ToOption()
           from lit in Lit(new Picture.Frame(), camera, context.Guide(PlaneRole.Depth), context).ToOption()
           from reach in reads(lit).ToOption()
           select reach;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.View.Bind(camera => Seen(input, camera, context.Guide(PlaneRole.Depth), context)).Map(static drawn => Some<EffectResult>(drawn));

    [Description("A picture seen through the scene by a camera")]
    internal Fin<Picture> Seen(Picture input, Camera camera, Option<Picture> depth, EffectContext context)
        => from given in Given(context.Supply.Volumes.Count)
           from embers in Volumes.Exists(static volume => volume.Form is VolumeForm.Sprites) ? context.Supply.Embers.ToFin(Fault.Of(ImagingReason.Missing, nameof(Volume.Embers))).Map(Some) : Fin.Succ(Option<Func<VolumeScene, Picture, EffectContext, Fin<Picture>>>.None)
           from drawn in embers.Match(
               Some: draw => draw(this, input.Converted(context.Encoding, s_light), context with { Camera = camera }),
               None: () => Lit(input, camera, depth, context).Map(lit => context.Generated(lit)))
           select drawn.Converted(s_light, context.Encoding);

    [Description("Picture of each mask, none for a dark card, by its file")]
    public Fin<Seq<Option<Picture>>> Pictured(Func<string, Fin<Picture>> file) => Masks.Traverse(mask => mask.Picture.Traverse(file).As()).As();

    [Description("Depths of the scene from its lamps, each by the place of the lamp among them")]
    public Seq<(int Lamp, Camera Camera, Picture Depth)> Shaded(HashMap<SceneSight, (Camera Camera, Picture Depth)> sights)
        => Shadows ? Lamps.Take(MostShades).Map((lamp, index) => sights.Find(Sight(lamp)).Map(seen => (Lamp: index, seen.Camera, seen.Depth))).Somes().Strict() : [];

    private static SceneSight Sight(EffectLamp lamp) => new(lamp.Middle) { Clear = true };

    [Description("Refuses a volume that names one nobody gave with the picture, by its number")]
    public Fin<Unit> Given(int volumes)
        => Volumes.Bind(static volume => volume.Grids).Find(number => number < 1 || number > volumes).Match<Fin<Unit>>(Some: static number => Fault.Of(ImagingReason.Missing, (nameof(Volume), number)), None: static () => unit);

    private Fin<VolumePicture> Lit(Picture input, Camera camera, Option<Picture> depth, EffectContext context)
        => Pictured(file => context.Image(file).Map(static frame => Picture.Of(frame, s_light))).Map(masks => new VolumePicture(this, camera, Clock.At(context).Time.TotalSeconds, context.Stream) {
            Scene = Some(input.Converted(context.Encoding, s_light)), Depth = depth, Grids = context.Supply.Volumes, Masks = masks, Shades = Shaded(context.Sights),
        });

    private static VolumeScene Burning(Volume flame, double white) => new() { Volumes = [flame], White = UnitsNet.Luminance.FromCandelasPerSquareMeter(white) };

    private static VolumeScene Bank(Volume matter)
        => new() { Volumes = [matter with { SizeX = UnitsNet.Length.FromMeters(80), SizeY = UnitsNet.Length.FromMeters(6), SizeZ = UnitsNet.Length.FromMeters(80), Feather = UnitsNet.Length.FromMeters(2) }] };
}

[Description("A scene seen through the volumes around it. Linear Rec.709")]
public sealed record VolumePicture(VolumeScene Settings, Camera Camera, double Time, uint Stream) : PictureGenerator {
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Depth { get; init; }
    public Seq<VolumeGrid> Grids { get; init; }
    [Description("Light each mask lets pass, in the order of the masks. None for a dark card")] public Seq<Option<Picture>> Masks { get; init; }
    [Description("Rows of effect_sprite whose light falls on the matter around them, from the boxes of VolumeForm.Sprites, and how many of them hold one. Placed by the same camera")] public Option<(KernelRows Rows, Option<KernelRows> Count)> Embers { get; init; }
    [Description("Meters to the first thing a lamp sees every way, with the camera that stands there and the place of the lamp among the others")] public Seq<(int Lamp, Camera Camera, Picture Depth)> Shades { get; init; }
}
