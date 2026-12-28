using System.Numerics;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using UnitsNet;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct ClimateRain(
    UnitsNet.Length Depth,
    Vector3 Way);

public sealed record ClimateYear(Climate Climate, Angle North = default) {
    private readonly (shading_climate Climate, shading_climate_year Year) _weather = Summed(Climate.Parameters());
    private readonly (float Sin, float Cos) _north = float.SinCos((float)North.Radians);

    public Climate Climate { get; } = Climate;

    public Angle North { get; } = North;

    public float Frosts => _weather.Year.frosts;

    public float WetFrosts => _weather.Year.frosts_wet;

    public float Wet => _weather.Year.wet;

    public float DryingSeason => _weather.Year.drying_season;

    public float Light(Vector3 normal, float season = 0f) => ShadingTypes.shading_climate_light_on(ShadingTypes.shading_climate_light_in(_weather.Year, season), Facing(normal));

    public UnitsNet.Length Drying(Vector3 normal) => UnitsNet.Length.FromMeters(ShadingTypes.shading_climate_drying_on(_weather.Year, Facing(normal)));

    public ClimateRain Rain(Vector3 normal, UnitsNet.Length height) {
        shading_climate_rain fallen = ShadingTypes.shading_climate_rain_on(_weather.Climate, Facing(normal), (float)height.Meters);
        (float sine, float cosine) = _north;
        return new(UnitsNet.Length.FromMeters(fallen.depth), new Vector3(fallen.way.X * sine + fallen.way.Z * cosine, fallen.way.X * cosine - fallen.way.Z * sine, fallen.way.Y));
    }

    private Vector3 Facing(Vector3 normal) {
        (float sine, float cosine) = _north;
        Vector3 unit = normal == Vector3.Zero ? normal : Vector3.Normalize(normal);
        return new Vector3(unit.X * sine + unit.Y * cosine, unit.Z, unit.X * cosine - unit.Y * sine);
    }

    private static unsafe (shading_climate, shading_climate_year) Summed(shading_climate climate) => (climate, NativeMethods.shading_climate_year_of(&climate));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Climates {
    extension(WeatherStorm) {
        public static unsafe WeatherStorm Of(Climate climate, float season = 0f, Angle north = default, uint seed = 0u) {
            shading_climate stated = climate.Parameters();
            return new WeatherStorm { Spells = [WeatherSpell.Of(NativeMethods.shading_climate_storm_of(&stated, season, (float)north.Radians, seed))] };
        }
    }
}
