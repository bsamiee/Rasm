using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Color;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Air at one height, as a weather balloon or a forecast gives it")]
public sealed record AirLevel(
    [property: Description("Height above sea level")] UnitsNet.Length Height, UnitsNet.Temperature Temperature,
    [property: Description("Temperature at which that air would be saturated")] UnitsNet.Temperature DewPoint, [property: Description("Meters a second in the world")] Vector3 Wind) {
    [Description("The level as a plan reads it, in a world with y up")]
    public shading_weather_level Parameters()
        => new() { height = (float)Height.Meters, temperature = (float)Temperature.Kelvins, dew_point = (float)DewPoint.Kelvins, wind = Atmospheres.Upright(Wind) };
}

[Flags]
public enum CloudDerived {
    None = 0,
    [Description("Where rising air turns to cloud, or where a layer is nearest to saturation")] Base = (int)effect_cloud_derived_flags.@base,
    [Description("Up to where a rising parcel is no warmer than the air around it, or where the moist layer ends")] Depth = (int)effect_cloud_derived_flags.depth,
    [Description("Lean of updrafts, bend of streaks and slant of rain, from the change of wind with height")] Lean = (int)effect_cloud_derived_flags.lean,
    [Description("Wind that carries the deck")] Wind = (int)effect_cloud_derived_flags.wind,
    [Description("Water gained by the rise, and what the dry air beside takes up")] Water = (int)effect_cloud_derived_flags.water,
    [Description("Heights at which drops start to freeze and the last has frozen")] Ice = (int)effect_cloud_derived_flags.ice,
    All = (int)effect_cloud_derived_flags.all,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Soundings {
    extension(CloudDeck deck) {
        [Description("The deck as the air of these levels forms it. They rise, and the first stands on the ground. What is not derived stays as it is")]
        public unsafe CloudDeck Formed(Seq<AirLevel> levels, CloudDerived derived = CloudDerived.All) {
            using PinnedMemory pins = new();
            effect_cloud_deck stated = deck.Parameters(pins: pins, volume_lane: 0u, volume_scale: 0f, volume_z_up: 0u, working: Gamut.StandardRgb, paint_look_colors: default, paint_look_glow: default, world: 0u);
            shading_weather_level[] rows = [.. levels.Map(static level => level.Parameters())];
            effect_cloud_deck formed = ((delegate* unmanaged<effect_cloud_deck*, shading_weather_level*, nuint, effect_cloud_derived_flags, effect_cloud_deck>)
                BundledNativeLibrary.Export(nameof(Planners.effect_cloud_formed)))(&stated, pins.Of<shading_weather_level>(rows), (nuint)rows.Length, (effect_cloud_derived_flags)derived);
            Vector2 bend = formed.streaks.bend;
            return deck with {
                BaseHeight = UnitsNet.Length.FromMeters(formed.base_height),
                Depth = UnitsNet.Length.FromMeters(formed.depth),
                LeanX = formed.lean.X,
                LeanZ = formed.lean.Y,
                WindX = UnitsNet.Speed.FromMetersPerSecond(formed.wind.X),
                WindZ = UnitsNet.Speed.FromMetersPerSecond(formed.wind.Y),
                Matter = deck.Matter with {
                    Condensate = formed.matter.condensate,
                    Deficit = UnitsNet.Density.FromKilogramsPerCubicMeter(formed.matter.deficit),
                    Freezing = UnitsNet.Length.FromMeters(formed.matter.freezing),
                    Glaciation = UnitsNet.Length.FromMeters(formed.matter.glaciation),
                    RainSlantX = formed.matter.rain_slant.X,
                    RainSlantZ = formed.matter.rain_slant.Y,
                },
                Body = deck.Body is CloudStreaks streaks ? streaks with { BendX = bend.X, BendZ = bend.Y } : deck.Body,
            };
        }
    }
}
