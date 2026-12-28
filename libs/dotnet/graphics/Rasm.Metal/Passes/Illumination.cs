using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Illumination {
    internal static Work Encode(ProceduralField.IndirectLight light, PixelExtent extent)
        => Work.Draw(light, extent, static (scope, held, destination) =>
            scope.Record(nameof(Planners.effect_indirect_light_plan), _ => held.Settings.Parameters(working: Gamut.StandardRgb, source: default, destination: default), (effect_indirect_light_role.picture, destination), [
                (effect_indirect_light_role.scene, held.Scene), (effect_indirect_light_role.sources, held.Sources), (effect_indirect_light_role.walls, held.Walls),
            ]));
}
