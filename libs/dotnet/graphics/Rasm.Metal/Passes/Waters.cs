using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Color;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Waters {
    private static readonly Vector2 s_across = new(1f, -1f);

    internal static PlannedOperation Stated(SeaView sea)
        => PlannedOperation.Of(nameof(Planners.effect_water_plan), pins => Scene(sea, pins), effect_water_role.picture, [
            (effect_water_role.scene, sea.Scene), (effect_water_role.depth, sea.Depth), (effect_water_role.sunlight, sea.SunlightShare), (effect_water_role.whole, PictureCopies.WithMipmaps(sea.Whole)), (effect_water_role.whole_depth, sea.WholeDepth),
            (effect_water_role.waves, PlannedSource.Of(sea.Relief.Map(static relief => relief.Waves))),
            (effect_water_role.foam, PlannedSource.Of(sea.Relief.Bind(static relief => relief.Foam).Map(static foam => foam.Ages))),
            (effect_water_role.ripples, PlannedSource.Of(sea.Relief.Bind(static relief => relief.Ripples).Map(static ripples => ripples.Heights.Cells))),
            (effect_water_role.surroundings, PlannedSource.Of(sea.Surroundings.Map(static around => around.Radiance))),
        ]);

    private static unsafe effect_water_scene Scene(SeaView sea, PinnedMemory pins) {
        Sea stated = sea.Settings;
        shading_camera_view view = Atmospheres.Upright(sea.Camera);
        effect_water_gathering gathering = stated.Gathering.Parameters();
        return new() {
            look = stated.Look.Parameters(working: Gamut.StandardRgb), bands = sea.Relief.Map(static relief => relief.Bands).IfNone(default(effect_water_bands)),
            window = sea.Relief.Bind(static relief => relief.Foam).Map(static foam => foam.Region).IfNone(default(effect_water_window)),
            ripples = sea.Relief.Bind(static relief => relief.Ripples).Map(static ripples => new effect_water_ripples {
                corner = ripples.Heights.Reading.place.origin.AsVector2() * s_across, size = ripples.Heights.Reading.extent.AsVector2() * s_across, highest = (float)ripples.Highest.Meters,
            }).IfNone(default(effect_water_ripples)),
            gathering = gathering with { center = gathering.center * s_across },
            view = view, whole = sea.Window.Whole(view), surroundings = Atmospheres.Around(sea.Surroundings),
            backdrop = pins.Of(stated.Backdrop.Map(static room => room.Parameters()).ToNullable()),
            lamps = pins.Of<shading_light>(stated.Lamps.Map(Atmospheres.Upright).ToArray()), lamp_count = (uint)stated.Lamps.Count, level = (float)stated.Level.Meters,
            steps = (uint)stated.Steps, samples = (uint)stated.Samples,
        };
    }
}
