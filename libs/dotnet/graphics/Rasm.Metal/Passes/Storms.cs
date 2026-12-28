using System.ComponentModel;
using System.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LampRecords {
    [Description("The lamp in a world with y up")]
    internal static metal_light Parameters(EffectLamp lamp) => Placed(lamp, Atmospheres.Upright);

    [Description("The lamp in a world a turn leads to")]
    internal static metal_light Placed(EffectLamp lamp, Func<Vector3, Vector3> turned)
        => lamp switch {
            EffectLamp.Distant sun => new() {
                shape = metal_light_shape.distant, center = Vector3.Normalize(turned(sun.Direction)), angular_radius = (float)sun.Radius.Radians, radiance = sun.Radiance,
            },
            EffectLamp.Sphere globe => new() { shape = metal_light_shape.sphere, center = turned(globe.Center), across = new Vector3((float)globe.Radius.Meters, 0f, 0f), radiance = globe.Radiance },
            EffectLamp.Face face => new() {
                shape = face.Round ? metal_light_shape.ellipse : metal_light_shape.rectangle, center = turned(face.Center), across = turned(face.Across),
                up = turned(face.Up), focus = face.Focus, radiance = face.Radiance,
            },
            EffectLamp.Tube tube => new() {
                shape = metal_light_shape.tube, center = turned((tube.Start + tube.End) / 2f), across = turned(tube.End - tube.Start) / 2f,
                up = (float)tube.Radius.Meters * Beside(turned(tube.End - tube.Start)), radiance = tube.Radiance,
            },
        };

    private static Vector3 Beside(Vector3 way) => Vector3.Normalize(Vector3.Cross(way, float.Abs(way.Y) < 0.9f * way.Length() ? Vector3.UnitY : Vector3.UnitX));
}

internal static class Storms {
    internal static Work Encode(ProceduralField.Weather weather, PixelExtent extent)
        => Work.Draw((weather, extent), extent, static (scope, held, destination) =>
            from scene in held.weather.Scene.Traverse(scope.Image).As()
            from depth in held.weather.Depth.Traverse(scope.Image).As()
            from drawn in scope.Record(nameof(NativeMethods.effect_precipitation_plan), pins => Falling(held.weather, pins), held.extent, ((uint)effect_precipitation_role.picture, destination), [
                ((uint)effect_precipitation_role.scene, scene), ((uint)effect_precipitation_role.depth, depth),
            ])
            select drawn);

    internal static Work Encode(ProceduralField.WetPane pane, PixelExtent extent)
        => Work.Draw((pane, extent), extent, static (scope, held, destination) =>
            from scene in scope.Image(held.pane.Scene)
            from stream in held.pane.Step > NodaTime.Duration.Zero ? scope.Kept(typeof(ProceduralField.WetPane)).Map(static kept => Some(kept)) : IO.pure(Option<GraphicsStream>.None)
            from drawn in scope.Record(nameof(NativeMethods.effect_drops_plan), pins => Struck(held.pane, pins), held.extent, ((uint)effect_drops_role.picture, destination), [
                ((uint)effect_drops_role.scene, Some(scene)),
            ], stream)
            select drawn, stable: pane.Step == NodaTime.Duration.Zero);

    private static unsafe effect_precipitation_scene Falling(ProceduralField.Weather weather, PinnedMemory pins)
        => new() {
            time = weather.Time, storm = weather.Settings.Storm.Parameters(), look = weather.Settings.Look.Parameters(working: Gamut.StandardRgb),
            lamps = pins.Of<metal_light>(weather.Settings.Lamps.Map(LampRecords.Parameters).ToArray()), lamp_count = (uint)weather.Settings.Lamps.Count,
            surroundings = new metal_environment { turn = Quaternion.Identity }, travel = Atmospheres.Upright(weather.Settings.Travel), view = Atmospheres.Upright(weather.Camera),
        };

    private static unsafe effect_drops_scene Struck(ProceduralField.WetPane pane, PinnedMemory pins)
        => new() {
            time = pane.Time, storm = pane.Settings.Storm.Parameters(), drops = pane.Settings.Pane.Parameters(), elapsed = (float)pane.Step.TotalSeconds,
            strokes = pins.Of<effect_drops_stroke>(pane.Settings.Strokes.Map(static stroke => stroke.Parameters()).ToArray()), stroke_count = (uint)pane.Settings.Strokes.Count,
        };
}
