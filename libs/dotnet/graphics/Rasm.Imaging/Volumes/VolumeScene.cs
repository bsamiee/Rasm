using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Volumes;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MATTER]

public sealed record VolumeGrid(KernelVolume Cells, field_picture Reading) {
    public static VolumeGrid Of(KernelVolume cells, Vector3 corner = default, Vector3 size = default)
        => new(cells, new field_picture {
            picture = new field_picture_slot { form = field_picture_form.volume }, sampling = field_sampling.linear, place = new field_placement { basis = field_basis.site, origin = corner }, extent = size,
        });

    public Quaternion Attitude
        => Quaternion.CreateFromAxisAngle(Vector3.UnitZ, Reading.place.turn.X) * Quaternion.CreateFromAxisAngle(Vector3.UnitX, Reading.place.turn.Y) * Quaternion.CreateFromAxisAngle(Vector3.UnitZ, Reading.place.turn.Z);

    public Vector3 Up => Reading.extent == Vector3.Zero ? Vector3.UnitY : Vector3.Transform(Vector3.UnitZ, Quaternion.Conjugate(Attitude));

    public VolumeGrid Spread(float gain = 1f)
        => this with { Reading = Reading with { extent = default, scale = gain * (Reading is { scale: 0f, offset: 0f } ? 1f : Reading.scale), offset = gain * Reading.offset } };
}

public sealed partial record Volume {
    public Vector3 Floor { get; init; }

    public Quaternion Turn { get; init; } = Quaternion.Identity;

    public Vector3 Wind { get; init; }

    [Range(0d, double.PositiveInfinity)]
    [Usual(0d, 5d)]
    public float Rise { get; init; }

    [Range(0d, double.PositiveInfinity)]
    [Usual(0d, 4d)]
    public float Turnover { get; init; }

    public Option<int> Density { get; init; }

    public Option<int> Temperature { get; init; }

    public Option<int> Burning { get; init; }

    public Option<int> Color { get; init; }

    public Option<int> Origin { get; init; }

    public Option<int> Alternate { get; init; }

    public NodaTime.Duration Renewal { get; init; }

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

    public Matrix4x4 Inside
        => Matrix4x4.CreateTranslation(-Floor) * Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(Turn)) * new Matrix4x4(1f, 0f, 0f, 0f, 0f, 0f, -1f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 1f);

    public Vector3 Inward(Vector3 way) => Vector3.TransformNormal(way, Inside);

    internal Seq<int> Grids => Seq(Density, Temperature, Burning, Color, Origin, Alternate).Somes();

    internal bool Moves => !Grids.IsEmpty || Form is VolumeForm.Sprites || ((Wind != Vector3.Zero || Noise.Evolution is not 0f) && Variation > 0f) || (Form is VolumeForm.Flame && this is not { Rise: 0f, Turnover: 0f });
}

// --- [MASKS]

public sealed record VolumeMask(LampMask Mask) : IDomains<VolumeMask> {
    public static Seq<DomainRule<VolumeMask>> Domains { get; } = [DomainRule.Of(static (VolumeMask state) => state.Picture, static _ => EffectFiles.Picture)];

    public Option<string> Picture { get; init; }
}

// --- [SCENE]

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

    [MaxLength(64)]
    public Seq<Volume> Volumes { get; init; }

    [MaxLength(64)]
    public Seq<EffectLamp> Lamps { get; init; }

    [MaxLength(8)]
    public Seq<VolumeMask> Masks { get; init; }

    public bool Shadows { get; init; } = true;

    public VolumeView View { get; init; } = s_daylit;

    [Range(1e-9d, double.PositiveInfinity)]
    [Usual(10d, 1e5d)]
    public UnitsNet.Luminance White { get; init; } = UnitsNet.Luminance.FromCandelasPerSquareMeter(2_000d);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => (Volumes.Exists(static volume => volume.Moves) ? Clock.Needs : EffectNeeds.None) with { OptionalGuides = [PlaneRole.Depth], Images = Masks.Choose(static mask => mask.Picture) };

    public Seq<SceneSight> Sights(EffectContext context) => Shadows ? Lamps.Take(MostShades).Map(Sight).Distinct().Strict() : [];

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           from camera in context.View.ToOption()
           from lit in Lit(new Picture.Frame(), camera, context.Guide(PlaneRole.Depth), context).ToOption()
           from reach in reads(lit).ToOption()
           select reach;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.View.Bind(camera => Seen(input, camera, context.Guide(PlaneRole.Depth), context)).Map(static drawn => Some<EffectResult>(drawn));

    internal Fin<Picture> Seen(Picture input, Camera camera, Option<Picture> depth, EffectContext context)
        => from given in Given(context.Supply.Volumes.Count)
           from embers in Volumes.Exists(static volume => volume.Form is VolumeForm.Sprites) ? context.Supply.Embers.ToFin(Fault.Of(ImagingReason.Missing, nameof(Volume.Embers))).Map(Some) : Option<Func<VolumeScene, Picture, EffectContext, Fin<Picture>>>.None
           from drawn in embers.Match(
               Some: draw => draw(this, input.Converted(context.Encoding, s_light), context with { Camera = camera }),
               None: () => Lit(input, camera, depth, context).Map(lit => context.Generated(lit)))
           select drawn.Converted(s_light, context.Encoding);

    public Fin<Seq<Option<Picture>>> Pictured(Func<string, Fin<Picture>> file) => Masks.Traverse(mask => mask.Picture.Traverse(file).As()).As();

    public Seq<(int Lamp, Camera Camera, Picture Depth)> Shaded(HashMap<SceneSight, (Camera Camera, Picture Depth)> sights)
        => Shadows ? Lamps.Take(MostShades).Map((lamp, index) => sights.Find(Sight(lamp)).Map(seen => (Lamp: index, seen.Camera, seen.Depth))).Somes().Strict() : [];

    private static SceneSight Sight(EffectLamp lamp) => new(lamp.Middle) { Clear = true };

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

public sealed record VolumePicture(VolumeScene Settings, Camera Camera, double Time, uint Stream) : PictureGenerator {
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Depth { get; init; }
    public Seq<VolumeGrid> Grids { get; init; }
    public Seq<Option<Picture>> Masks { get; init; }
    public Option<(KernelRows Rows, Option<KernelRows> Count)> Embers { get; init; }
    public Seq<(int Lamp, Camera Camera, Picture Depth)> Shades { get; init; }
}
