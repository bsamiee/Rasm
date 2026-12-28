using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GroundPlanting(GroundCover Cover,
    [property: MaxLength(64)] params Seq<GroundPlant> Plants) {
    public static GroundPlanting Lawn { get; } = new(GroundCover.Lawn, GroundPlant.Lawn);
    public static GroundPlanting Meadow { get; } = new(GroundCover.Meadow, GroundPlant.Meadow, GroundPlant.DryGrass);
    public static GroundPlanting Wheat { get; } = new(GroundCover.Field, GroundPlant.Wheat);

    public WeatherStorm Storm { get; init; } = WeatherStorm.Shower;

    public GroundSnow Snow { get; init; } = GroundSnow.Fresh;

    public Option<EffectLamp.Distant> Sun { get; init; }

    public Vector3 Sky { get; init; } = new(0.8f);

    public NodaTime.Duration Time { get; init; }

    public Option<KernelResource> Terrain { get; init; }

    public Option<KernelResource> Density { get; init; }

    public Option<KernelResource> Sunlight { get; init; }
}
