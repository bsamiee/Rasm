using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SeaRelief(
    KernelVolume Waves, effect_water_bands Bands) {
    public Option<(KernelVolume Ages, effect_water_window Region)> Foam { get; init; }
    public Option<(VolumeGrid Heights, UnitsNet.Length Highest)> Ripples { get; init; }
    public Option<KernelVolume> Motion { get; init; }
}

public sealed record Sea : IEffect<Sea> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public static Sea Default { get; } = new();
    public static Sea Harbor { get; } = new() { Look = WaterLook.Harbor, Wind = Blown(4d, 1.5d), Fetch = UnitsNet.Length.FromKilometers(1.5) };
    public static Sea Peat { get; } = Harbor with { Look = WaterLook.Peat };

    public WaterLook Look { get; init; } = WaterLook.Sea;

    public WaterGathering Gathering { get; init; } = WaterGathering.Net;

    public Option<int> Waves { get; init; }

    public WeatherWind Wind { get; init; } = Blown(7d, 2.5d);

    [Range(1d, double.PositiveInfinity)]
    [Usual(1e3d, 1e6d)]
    public UnitsNet.Length Fetch { get; init; } = UnitsNet.Length.FromKilometers(200);

    public UnitsNet.Length Level { get; init; }

    [MaxLength(WaterTypes.effect_water_most_lamps)]
    public Seq<EffectLamp> Lamps { get; init; }

    [Range(1, 128)]
    [Usual(12d, 48d)]
    public int Steps { get; init; } = 24;

    [Range(1, 32)]
    [Usual(4d, 12d)]
    public int Samples { get; init; } = 8;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => (Waves.IsSome ? Clock.Needs : EffectNeeds.None) with { OptionalGuides = [PlaneRole.Depth] };

    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Bind(reads => Drawn(new Picture.Frame(), context, (Some<Picture>(new Picture.Frame()), context.Guide(PlaneRole.Depth))).Bind(water => reads(water)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Mirrored(s_light).Bind(whole => Drawn(input, context, whole)).Map(water => Some<EffectResult>(context.Generated(water).Converted(s_light, context.Encoding)));

    private Fin<SeaView> Drawn(Picture input, EffectContext context, (Option<Picture> Light, Option<Picture> Depth) whole)
        => (context.View, Waves.Traverse(number => context.Supply.Seas.At(number - 1).ToFin(Fault.Of(ImagingReason.Missing, (nameof(Waves), number)))).As()).Apply((camera, relief) => new SeaView(this, input.Converted(context.Encoding, s_light), camera) {
            Depth = context.Guide(PlaneRole.Depth), SunlightShare = context.Above.Map(sky => context.Sunlight(sky, Level)), Relief = relief, Surroundings = context.Surroundings, Window = context.Window,
            Whole = whole.Light, WholeDepth = whole.Depth,
        }).As();

    private static WeatherWind Blown(double across, double along)
        => WeatherWind.Breeze with {
            VelocityX = UnitsNet.Speed.FromMetersPerSecond(across),
            VelocityZ = UnitsNet.Speed.FromMetersPerSecond(along),
            Roughness = UnitsNet.Length.FromMillimeters(0.2),
        };
}

public sealed record SeaView(Sea Settings, Picture Scene, Camera Camera) : PictureGenerator {
    public Option<Picture> Depth { get; init; }
    public Option<Picture> SunlightShare { get; init; }
    public Option<SeaRelief> Relief { get; init; }
    public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public Option<Picture> Whole { get; init; }
    public Option<Picture> WholeDepth { get; init; }
}
