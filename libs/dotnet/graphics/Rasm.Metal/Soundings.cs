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

public sealed record AirLevel(
    UnitsNet.Length Height, UnitsNet.Temperature Temperature,
    UnitsNet.Temperature DewPoint, Vector3 Wind) {
    public shading_weather_level Parameters()
        => new() { height = (float)Height.Meters, temperature = (float)Temperature.Kelvins, dew_point = (float)DewPoint.Kelvins, wind = Atmospheres.Upright(Wind) };
}

[Flags]
public enum CloudDerived {
    None = 0,
    Base = (int)effect_cloud_derived_flags.@base,
    Depth = (int)effect_cloud_derived_flags.depth,
    Lean = (int)effect_cloud_derived_flags.lean,
    Wind = (int)effect_cloud_derived_flags.wind,
    Water = (int)effect_cloud_derived_flags.water,
    Ice = (int)effect_cloud_derived_flags.ice,
    All = (int)effect_cloud_derived_flags.all,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Soundings {
    extension(CloudDeck deck) {
        public unsafe CloudDeck Formed(Seq<AirLevel> levels, CloudDerived derived = CloudDerived.All) {
            using PinnedMemory pins = new();
            effect_cloud_deck stated = deck.Parameters(pins: pins, volume_lane: 0u, volume_scale: 0f, volume_z_up: 0u, working: Gamut.StandardRgb, paint_look_colors: default, paint_look_glow: default, world: 0u);
            shading_weather_level[] rows = [.. levels.Map(static level => level.Parameters())];
            effect_cloud_deck formed = ((delegate* unmanaged[Cdecl]<effect_cloud_deck*, shading_weather_level*, nuint, effect_cloud_derived_flags, effect_cloud_deck>)
                GraphicsSession.Export(nameof(Planners.effect_cloud_formed)).ThrowIfFail())(&stated, pins.Of<shading_weather_level>(rows), (nuint)rows.Length, (effect_cloud_derived_flags)derived);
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
