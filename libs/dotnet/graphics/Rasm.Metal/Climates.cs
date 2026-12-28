using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using UnitsNet;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Driving rain a year brings to a face")]
public readonly record struct ClimateRain(
    [property: Description("Depth of water that strikes it")] UnitsNet.Length Depth,
    [property: Description("Meters its drops move in the world for each meter they come toward the face, their mean")] Vector3 Way);

[Description("What a year brings to a place, summed over its months, and to a face there by the way it looks in the world")]
public sealed record ClimateYear(Climate Climate, Angle North = default) {
    private readonly shading_climate _climate = Climate.Parameters();
    private readonly shading_climate_year _year = Summed(Climate.Parameters());

    public Climate Climate { get; } = Climate;

    [Description("Way north lies in the world, turned from its second axis toward the first, as the sky over the place states it")]
    public Angle North { get; } = North;

    [Description("Days that freeze and thaw")]
    public float Frosts => _year.frosts;

    [Description("Those of them that find a face wet by the air or by rain")]
    public float WetFrosts => _year.frosts_wet;

    [Description("Share of the year the air alone keeps a face wet and free of frost")]
    public float Wet => _year.wet;

    [Description("Midsummer over the mean of the water the air takes from an upright face, as a share of it")]
    public float DryingSeason => _year.drying_season;

    [Description("Light of the sun, sky and ground on a face in J/m² over a year at the rate of midsummer (1), midwinter (-1) or their mean (0)")]
    public float Light(Vector3 normal, float season = 0f) => ShadingTypes.shading_climate_light_on(ShadingTypes.shading_climate_light_in(_year, season), Facing(normal));

    [Description("Water the air takes from a face that stays wet")]
    public UnitsNet.Length Drying(Vector3 normal) => UnitsNet.Length.FromMeters(ShadingTypes.shading_climate_drying_on(_year, Facing(normal)));

    [Description("Rain the wind drives against a face at a height above the ground")]
    public ClimateRain Rain(Vector3 normal, UnitsNet.Length height) {
        shading_climate_rain fallen = ShadingTypes.shading_climate_rain_on(_climate, Facing(normal), (float)height.Meters);
        (float sine, float cosine) = float.SinCos((float)North.Radians);
        return new(UnitsNet.Length.FromMeters(fallen.depth), new Vector3(fallen.way.X * sine + fallen.way.Z * cosine, fallen.way.X * cosine - fallen.way.Z * sine, fallen.way.Y));
    }

    private Vector3 Facing(Vector3 normal) {
        (float sine, float cosine) = float.SinCos((float)North.Radians);
        return new Vector3(normal.X * sine + normal.Y * cosine, normal.Z, normal.X * cosine - normal.Y * sine);
    }

    private static unsafe shading_climate_year Summed(shading_climate climate) => NativeMethods.shading_climate_year_of(&climate);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Climates {
    extension(WeatherStorm) {
        [Description("The storm of one day of rain in the mean year of a place, at midsummer for a season of 1 and midwinter for -1. North is the way it lies in the world, turned from its second axis toward the first, "
            + "as the sky over the place states it")]
        public static unsafe WeatherStorm Of(Climate climate, float season = 0f, Angle north = default, uint seed = 0u) {
            shading_climate stated = climate.Parameters();
            return new WeatherStorm { Spells = [WeatherSpell.Of(NativeMethods.shading_climate_storm_of(&stated, season, (float)north.Radians, seed))] };
        }
    }
}
