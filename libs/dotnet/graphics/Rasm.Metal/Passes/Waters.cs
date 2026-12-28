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
                .. Volumes(held).Map(static row => (row.Role, new PlannedSource(row.Volume))),
            ])
            select drawn);

    internal static PlannedOperation Planned(ProceduralField.Sea sea, PixelExtent size)
        => PlannedOperation.Asked(nameof(Planners.effect_water_plan), pins => Stated(sea, pins), size, effect_water_role.picture, [
            effect_water_role.scene, .. sea.Depth.Map(static _ => effect_water_role.depth).ToSeq(), .. sea.Whole.Map(static _ => effect_water_role.whole).ToSeq(),
            .. sea.WholeDepth.Map(static _ => effect_water_role.whole_depth).ToSeq(), .. Volumes(sea).Map(static row => row.Role),
        ]);

    private static Seq<(effect_water_role Role, KernelVolume Volume)> Volumes(ProceduralField.Sea sea)
        => Seq(
            (Role: effect_water_role.waves, Volume: sea.Relief.Map(static relief => relief.Waves)), (Role: effect_water_role.foam, Volume: sea.Relief.Bind(static relief => relief.Foam).Map(static foam => foam.Ages)),
            (Role: effect_water_role.ripples, Volume: sea.Relief.Bind(static relief => relief.Ripples).Map(static ripples => ripples.Heights.Cells)),
            (Role: effect_water_role.surroundings, Volume: sea.Surroundings.Map(static around => around.Radiance))).Choose(static row => row.Volume.Map(volume => (row.Role, volume)));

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
