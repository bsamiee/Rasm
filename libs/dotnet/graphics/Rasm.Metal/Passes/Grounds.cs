using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Grounds {
    internal static Work Encode(ProceduralField.GroundWeather weather, PixelExtent extent)
        => Work.Draw((weather, extent), extent, static (scope, held, destination) =>
            from scene in scope.Image(held.weather.Scene)
            from depth in held.weather.Depth.Traverse(scope.Image).As()
            from cover in held.weather.Cover.Traverse(scope.Image).As()
            from settled in scope.Record(nameof(NativeMethods.effect_ground_weather_plan), _ => Settled(held.weather), held.extent, ((uint)effect_ground_weather_role.picture, destination), [
                ((uint)effect_ground_weather_role.scene, Some(scene)), ((uint)effect_ground_weather_role.depth, depth), ((uint)effect_ground_weather_role.cover, cover),
            ])
            select settled);

    private static effect_ground_weather_scene Settled(ProceduralField.GroundWeather weather) {
        GroundWeather stated = weather.Settings;
        return new() {
            time = weather.Time, surroundings = new metal_environment { turn = Quaternion.Identity }, storm = stated.Storm.Parameters(), ground = stated.Ground.Parameters(working: Gamut.StandardRgb),
            view = Atmospheres.Upright(weather.Camera), level = (float)stated.Level.Meters, steps = (uint)stated.Steps,
            light = new effect_ground_light {
                direction = stated.Sun.Map(static sun => Vector3.Normalize(Atmospheres.Upright(sun.Direction))).IfNone(Vector3.UnitY),
                sun = stated.Sun.Map(static sun => sun.Radiance * (float)double.Pow(double.Sin((double)sun.Radius.Radians), 2d)).IfNone(Vector3.Zero), sky = stated.Sky,
            },
        };
    }
}
