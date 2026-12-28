using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Grass, reeds or wheat on the ground of a scene in meters, which bend in the wind of a storm and carry its water and its snow. The field lies along x and z of the ground, where x is that of the world and z runs against its second axis")]
public sealed record GroundPlanting([property: Description("Field the plants stand in, how close they stand and how it thins with distance")] GroundCover Cover,
    [property: Description("Kinds that grow together, each by its share")] [property: MaxLength(64)] params Seq<GroundPlant> Plants) {
    public static GroundPlanting Lawn { get; } = new(GroundCover.Lawn, GroundPlant.Lawn);
    public static GroundPlanting Meadow { get; } = new(GroundCover.Meadow, GroundPlant.Meadow, GroundPlant.DryGrass);
    public static GroundPlanting Wheat { get; } = new(GroundCover.Field, GroundPlant.Wheat);

    [Description("Spells of weather one after another. The storm that wets the ground and drives the rain of the same scene")]
    public WeatherStorm Storm { get; init; } = WeatherStorm.Shower;

    [Description("Snow that lies on the plants as on the ground beneath them")]
    public GroundSnow Snow { get; init; } = GroundSnow.Fresh;

    [Description("Sun the scene stands in. None for an overcast sky")]
    public Option<EffectLamp.Distant> Sun { get; init; }

    [Description("Light a white face takes from the whole sky, in the values of the picture")]
    public Vector3 Sky { get; init; } = new(0.8f);

    [Description("Time since the storm began")]
    public NodaTime.Duration Time { get; init; }

    [Description("Height of the ground over the field in meters, in red, as a map with the far side of the field at its top. Without it the ground lies at 0")]
    public Option<KernelResource> Terrain { get; init; }

    [Description("Share of the plants that stand at each place of that map, in red. A path trodden through a meadow is drawn here")]
    public Option<KernelResource> Density { get; init; }

    [Description("Share of the sun's light that reaches each pixel of the frame, in red")]
    public Option<KernelResource> Sunlight { get; init; }
}
