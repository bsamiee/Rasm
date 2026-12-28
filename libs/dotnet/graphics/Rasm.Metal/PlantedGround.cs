using System.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlantedGround {
    extension(GroundPlanting planting) {
        public KernelRun Into(IMTLTexture picture, IMTLTexture depth, Matrix4x4 clip, Vector3 eye, MTLCompareFunction comparison = MTLCompareFunction.LessEqual)
            => PlannedOperation.Of(nameof(NativeMethods.effect_ground_cover_plan), pins => Stated(planting, clip, eye, comparison, pins), effect_ground_cover_role.picture, [
                (effect_ground_cover_role.depth, Lent(depth)), (effect_ground_cover_role.terrain, PlannedSource.Of(planting.Terrain)),
                (effect_ground_cover_role.density, PlannedSource.Of(planting.Density)), (effect_ground_cover_role.sunlight, PlannedSource.Of(planting.Sunlight)),
            ]).Run(picture.Dimensions.ThrowIfFail(), version: None, new KernelOutput.Updated(Lent(picture)));
    }

    private static KernelVolume.Held Lent(IMTLTexture texture) => new KernelVolume.Held(TextureLease.Lent(texture));

    private static unsafe effect_ground_cover_scene Stated(GroundPlanting planting, Matrix4x4 clip, Vector3 eye, MTLCompareFunction comparison, PinnedMemory pins)
        => new() {
            time = planting.Time.TotalSeconds, plants = pins.Of<effect_ground_plant>(planting.Plants.Map(static plant => plant.Parameters(working: Gamut.StandardRgb)).ToArray()),
            plant_count = (uint)planting.Plants.Count, storm = planting.Storm.Parameters(), cover = planting.Cover.Parameters(), snow = planting.Snow.Parameters(working: Gamut.StandardRgb),
            clip = Atmospheres.Level(clip), eye = Atmospheres.Upright(eye), light = Grounds.Lit(planting.Sun, planting.Sky),
            comparison = (scheduling_comparison)comparison,
        };
}
