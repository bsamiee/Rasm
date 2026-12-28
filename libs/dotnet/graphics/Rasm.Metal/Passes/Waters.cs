using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Waters {
    private static readonly Vector2 s_across = new(1f, -1f);

    internal static Work Encode(ProceduralField.Sea sea, PixelExtent extent)
        => Work.Draw(sea, extent, static (scope, held, destination) =>
            from whole in held.Whole.Traverse(scope.Leveled).As()
            from drawn in scope.Record(nameof(Planners.effect_water_plan), pins => Stated(held, pins), (effect_water_role.picture, destination), [
                (effect_water_role.scene, held.Scene), (effect_water_role.depth, held.Depth), (effect_water_role.whole, whole), (effect_water_role.whole_depth, held.WholeDepth),
                .. Seq(
                    (effect_water_role.waves, held.Relief.Map(static relief => relief.Waves)), (effect_water_role.foam, held.Relief.Bind(static relief => relief.Foam).Map(static foam => foam.Ages)),
                    (effect_water_role.ripples, held.Relief.Bind(static relief => relief.Ripples).Map(static ripples => ripples.Heights.Cells)), (effect_water_role.surroundings, held.Surroundings.Map(static around => around.Radiance)))
                    .Choose(static row => row.Item2.Map(volume => (row.Item1, new PlannedSource(volume)))),
            ])
            select drawn);

    private static unsafe effect_water_scene Stated(ProceduralField.Sea sea, PinnedMemory pins) {
        Sea stated = sea.Settings;
        return new() {
            look = stated.Look.Parameters(working: Gamut.StandardRgb), bands = sea.Relief.Map(static relief => relief.Bands).IfNone(default(effect_water_bands)),
            window = sea.Relief.Bind(static relief => relief.Foam).Map(static foam => foam.Region).IfNone(default(effect_water_window)),
            ripples = sea.Relief.Bind(static relief => relief.Ripples).Map(static ripples => new effect_water_ripples {
                corner = ripples.Heights.Reading.place.origin.AsVector2() * s_across, size = ripples.Heights.Reading.extent.AsVector2() * s_across, highest = (float)ripples.Highest.Meters,
            }).IfNone(default(effect_water_ripples)),
            view = Atmospheres.Upright(sea.Camera), whole = Atmospheres.Whole(sea.Camera, sea.Window), surroundings = Atmospheres.Around(sea.Surroundings.Map(static around => around.Environment)),
            lamps = pins.Of<metal_light>(stated.Lamps.Map(LampRecords.Parameters).ToArray()), lamp_count = (uint)stated.Lamps.Count, level = (float)stated.Level.Meters,
            steps = (uint)stated.Steps, samples = (uint)stated.Samples,
        };
    }
}
