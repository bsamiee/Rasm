using System.ComponentModel;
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
        [Description("Draws the plants into the frame of a renderer of one's own, once its scene is drawn and before what stands in front of all of it. They are hidden behind the scene and hide what lies behind them. "
            + "The picture is linear light and a render target. The clip takes a place in the world, in meters, to the clip space of the depth buffer, which the scene was drawn into with the same comparison. "
            + "Encode the run into the Metal 3 commands of that frame, or submit it in order with its Metal 4 queue")]
        public KernelRun Into(IMTLTexture picture, IMTLTexture depth, Matrix4x4 clip, Vector3 eye, MTLCompareFunction comparison = MTLCompareFunction.LessEqual)
            => PlannedOperation.Of(nameof(NativeMethods.effect_ground_cover_plan), pins => Stated(planting, clip, eye, comparison, pins), effect_ground_cover_role.picture, [
                (effect_ground_cover_role.depth, Lent(depth)), (effect_ground_cover_role.terrain, PlannedSource.Of(planting.Terrain)),
                (effect_ground_cover_role.density, PlannedSource.Of(planting.Density)), (effect_ground_cover_role.sunlight, PlannedSource.Of(planting.Sunlight)),
            ]).Run(PixelExtent.Validated((int)picture.Width, (int)picture.Height).ThrowIfFail(), version: None, new KernelOutput.Updated(Lent(picture)));
    }

    private static KernelResource Lent(IMTLTexture texture) => new KernelVolume.Held(TextureLease.Lent(texture));

    private static unsafe effect_ground_cover_scene Stated(GroundPlanting planting, Matrix4x4 clip, Vector3 eye, MTLCompareFunction comparison, PinnedMemory pins)
        => new() {
            time = planting.Time.TotalSeconds, plants = pins.Of<effect_ground_plant>(planting.Plants.Map(static plant => plant.Parameters(working: Gamut.StandardRgb)).ToArray()),
            plant_count = (uint)planting.Plants.Count, storm = planting.Storm.Parameters(), cover = planting.Cover.Parameters(), snow = planting.Snow.Parameters(working: Gamut.StandardRgb),
            clip = Atmospheres.Level(clip), eye = Atmospheres.Upright(eye), light = Grounds.Lit(planting.Sun, planting.Sky),
            comparison = (scheduling_comparison)comparison,
        };
}
