using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Storms {
    internal static PlannedOperation Stated(WeatherView weather)
        => PlannedOperation.Of(nameof(NativeMethods.effect_precipitation_plan), pins => Falling(weather, pins), effect_precipitation_role.picture, [
            (effect_precipitation_role.scene, weather.Scene), (effect_precipitation_role.depth, weather.Depth), (effect_precipitation_role.shelter, weather.Shelter.Map(static above => above.Depth)), (effect_precipitation_role.whole, PictureCopies.WithMipmaps(weather.Whole)),
            (effect_precipitation_role.crystal, PlannedSource.Of(weather.Settings.Crystal)),
            .. weather.Surroundings.Map(static around => (effect_precipitation_role.surroundings, new PlannedSource(around.Radiance))).ToSeq(),
        ]);

    [Description("Moves the drops on and shows the scene through them. One on the way to another moves them alone")]
    internal static PlannedOperation Stated(PaneFrame pane, PixelExtent size, double elapsed)
        => PlannedOperation.Of(nameof(NativeMethods.effect_drops_plan), pins => Struck(pane, (float)double.Min(elapsed, pane.Settings.Step.TotalSeconds), size, pins),
            pane.Passing.IsSome ? Seq(effect_drops_role.drops, effect_drops_role.film) : Seq(effect_drops_role.picture),
            [(effect_drops_role.scene, pane.Picture), (effect_drops_role.whole, PictureCopies.WithMipmaps(pane.Whole)), (effect_drops_role.form, pane.Form)]);

    private static unsafe effect_precipitation_scene Falling(WeatherView weather, PinnedMemory pins) {
        return new() {
            time = weather.Time, storm = weather.Settings.Storm.Parameters(), look = weather.Settings.Look.Parameters(working: Gamut.StandardRgb),
            lamps = pins.Of<shading_light>(weather.Settings.Lamps.Map(Atmospheres.Upright).ToArray()), lamp_count = (uint)weather.Settings.Lamps.Count,
            surroundings = Atmospheres.Around(weather.Surroundings.Map(static around => around.Environment)), travel = Atmospheres.Upright(weather.Settings.Travel), view = Atmospheres.Upright(weather.Camera), whole = Atmospheres.Whole(weather.Camera, weather.Window),
            shelter = weather.Shelter.Map(static above => Atmospheres.Upright(above.Camera)).IfNone(default(shading_camera_view)),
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
