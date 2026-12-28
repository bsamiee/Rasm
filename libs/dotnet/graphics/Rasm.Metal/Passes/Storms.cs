using System.ComponentModel;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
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
        => Work.Draw(weather, extent, static (scope, held, destination) =>
            from whole in held.Whole.Traverse(scope.Leveled).As()
            from drawn in scope.Record(nameof(NativeMethods.effect_precipitation_plan), pins => Falling(held, pins), (effect_precipitation_role.picture, destination), [
                (effect_precipitation_role.scene, held.Scene), (effect_precipitation_role.depth, held.Depth), (effect_precipitation_role.whole, whole),
                .. held.Surroundings.Map(static around => (effect_precipitation_role.surroundings, new PlannedSource(around.Radiance))).ToSeq(),
            ])
            select drawn);

    [Description("Moves the drops on and shows the scene through them. One on the way to another moves them alone, and one that goes on from what its viewer saw last measures the time since then")]
    internal static IO<Unit> Shown(CommandScope scope, PaneFrame pane, PixelExtent extent, MPSImage destination, bool keeps)
        => from whole in pane.Whole.Traverse(scope.Leveled).As()
           from passed in keeps && scope.Coding.IsNone ? scope.Elapsed(nameof(effect_drops), pane.Time.TotalSeconds) : IO.pure(pane.Interval.Map(static held => held.TotalSeconds).IfNone(0d))
           let elapsed = (float)double.Min(passed, pane.Settings.Step.TotalSeconds)
           from drawn in scope.Record(nameof(NativeMethods.effect_drops_plan), pins => Struck(pane, elapsed, extent, pins), extent,
               pane.Passing.IsSome
                   ? [(effect_drops_role.drops, new PlannedSource(Option<IMTLTexture>.None)), (effect_drops_role.film, new PlannedSource(Option<IMTLTexture>.None))]
                   : [(effect_drops_role.picture, new PlannedSource(destination))],
               [(effect_drops_role.scene, pane.Picture), (effect_drops_role.whole, whole), (effect_drops_role.form, pane.Form)],
               keeps ? Some<object>(nameof(NativeMethods.effect_drops_plan)) : None)
           select unit;

    internal static PlannedOperation Planned(ProceduralField.Weather weather, PixelExtent size)
        => PlannedOperation.Asked(nameof(NativeMethods.effect_precipitation_plan), pins => Falling(weather, pins), size, effect_precipitation_role.picture, [
            .. Seq((effect_precipitation_role.scene, weather.Scene.IsSome), (effect_precipitation_role.depth, weather.Depth.IsSome), (effect_precipitation_role.whole, weather.Whole.IsSome),
                (effect_precipitation_role.surroundings, weather.Surroundings.IsSome)).Filter(static row => row.Item2).Map(static row => row.Item1),
        ]);

    internal static PlannedOperation Planned(PaneFrame pane, PixelExtent size)
        => PlannedOperation.Asked(nameof(NativeMethods.effect_drops_plan), pins => Struck(pane, (float)pane.Interval.Map(static held => held.TotalSeconds).IfNone(0d), size, pins), size, effect_drops_role.picture, [
            effect_drops_role.scene, .. pane.Whole.Map(static _ => effect_drops_role.whole).ToSeq(), .. pane.Form.Map(static _ => effect_drops_role.form).ToSeq(),
        ]);

    private static unsafe effect_precipitation_scene Falling(ProceduralField.Weather weather, PinnedMemory pins) {
        return new() {
            time = weather.Time, storm = weather.Settings.Storm.Parameters(), look = weather.Settings.Look.Parameters(working: Gamut.StandardRgb),
            lamps = pins.Of<metal_light>(weather.Settings.Lamps.Map(LampRecords.Parameters).ToArray()), lamp_count = (uint)weather.Settings.Lamps.Count,
            surroundings = Atmospheres.Around(weather.Surroundings.Map(static around => around.Environment)), travel = Atmospheres.Upright(weather.Settings.Travel), view = Atmospheres.Upright(weather.Camera), whole = Atmospheres.Whole(weather.Camera, weather.Window),
        };
    }

    private static unsafe effect_drops_scene Struck(PaneFrame pane, float elapsed, PixelExtent extent, PinnedMemory pins) {
        effect_drops drops = pane.Settings.Pane.Parameters();
        return new() {
            time = (pane.Settings.Start + pane.Time).TotalSeconds, storm = pane.Settings.Storm.Parameters(), drops = drops, elapsed = elapsed,
            part = pane.Window.Map(whole => {
                Vector2 canvas = new(whole.Extent.Width, whole.Extent.Height);
                Vector2 sides = new Vector2(extent.Width, extent.Height) / canvas * drops.size;
                return new Vector4(new Vector2(whole.Origin.X, whole.Origin.Y) / canvas * drops.size, sides.X, sides.Y);
            }).IfNone(Vector4.Zero),
            strokes = pins.Of<effect_drops_stroke>(pane.Settings.Strokes.Map(static stroke => stroke.Parameters()).ToArray()), stroke_count = (uint)pane.Settings.Strokes.Count,
        };
    }
}
