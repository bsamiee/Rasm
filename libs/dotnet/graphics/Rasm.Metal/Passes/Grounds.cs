using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Grounds {
    internal static PlannedOperation Stated(ProceduralField.GroundWeather weather)
        => PlannedOperation.Of(nameof(NativeMethods.effect_ground_weather_plan), Settled(weather), effect_ground_weather_role.picture, [
            (effect_ground_weather_role.scene, weather.Scene), (effect_ground_weather_role.depth, weather.Depth), (effect_ground_weather_role.cover, weather.Cover), (effect_ground_weather_role.sunlight, weather.SunlightShare), (effect_ground_weather_role.shelter, weather.Shelter.Map(static above => above.Depth)),
            (effect_ground_weather_role.whole, PictureCopies.WithMipmaps(weather.Whole)), (effect_ground_weather_role.whole_depth, weather.WholeDepth),
            .. weather.Surroundings.Map(static around => (effect_ground_weather_role.surroundings, new PlannedSource(around.Radiance))).ToSeq(),
        ]);

    private static effect_ground_weather_scene Settled(ProceduralField.GroundWeather weather) {
        GroundWeather stated = weather.Settings;
        return new() {
            time = weather.Time, surroundings = Atmospheres.Around(weather.Surroundings.Map(static around => around.Environment)), storm = stated.Storm.Parameters(), ground = stated.Ground.Parameters(working: Gamut.StandardRgb),
            view = Atmospheres.Upright(weather.Camera), whole = Atmospheres.Whole(weather.Camera, weather.Window), level = (float)stated.Level.Meters, steps = (uint)stated.Steps,
            light = Lit(stated.Sun, stated.Sky), shelter = weather.Shelter.Map(static above => Atmospheres.Upright(above.Camera)).IfNone(default(shading_camera_view)),
        };
    }

    [Description("Light on what stands or lies on the ground, in a world with y up")]
    internal static effect_ground_light Lit(Option<EffectLamp.Distant> sun, Vector3 sky)
        => new() {
            direction = sun.Map(static held => Vector3.Normalize(Atmospheres.Upright(held.Direction))).IfNone(Vector3.UnitY),
            sun = sun.Map(static held => held.Radiance * (float)double.Pow(double.Sin((double)held.Radius.Radians), 2d)).IfNone(Vector3.Zero), sky = sky,
        };
}
