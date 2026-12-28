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

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Frame of a renderer of one's own, which holds its scene and its depth buffer. What is drawn into it is hidden behind the scene and hides what lies behind it")]
public sealed record PlantedFrame(
    [property: Description("Linear light of the scene, a render target")] IMTLTexture Picture, [property: Description("Depth buffer the scene was drawn with")] IMTLTexture Depth,
    [property: Description("Takes a place in the world, in meters, to the clip space of that buffer")] Matrix4x4 Clip, [property: Description("Place of the eye in the world, in meters")] Vector3 Eye) {
    [Description("Test the scene was drawn with: less for depth that grows with distance, greater for one that falls")]
    public MTLCompareFunction Comparison { get; init; } = MTLCompareFunction.LessEqual;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlantedFrames {
    extension(GroundPlanting planting) {
        [Description("Draws the plants into a frame, picture and depth alike. Submit the run once the scene is drawn and before what stands in front of all of it")]
        public KernelRun Into(PlantedFrame frame)
            => new(new KernelPlan(typeof(PlantedFrame).Assembly, BundledNativeLibrary.Export(nameof(NativeMethods.effect_ground_cover_plan)),
                PixelExtent.Validated((int)frame.Picture.Width, (int)frame.Picture.Height).ThrowIfFail(), () => Stated(planting, frame)) {
                Reads = Seq(
                    (Role: effect_ground_cover_role.depth, Resource: Some(Lent(frame.Depth))), (effect_ground_cover_role.terrain, planting.Terrain),
                    (effect_ground_cover_role.density, planting.Density), (effect_ground_cover_role.sunlight, planting.Sunlight))
                    .Choose(static row => row.Resource.Map(resource => ((uint)row.Role, resource))).Strict(),
                Writes = [(uint)effect_ground_cover_role.picture],
            }, new KernelOutput.Updated(Lent(frame.Picture)));
    }

    private static KernelResource Lent(IMTLTexture texture) => new KernelVolume.Held(TextureLease.Lent(texture));

    private static unsafe (nint Address, IDisposable Owner) Stated(GroundPlanting planting, PlantedFrame frame) {
        PinnedMemory pins = new();
        return ((nint)pins.Of<effect_ground_cover_scene>(new[] {
            new effect_ground_cover_scene {
                time = planting.Time.TotalSeconds, plants = pins.Of<effect_ground_plant>(planting.Plants.Map(static plant => plant.Parameters(working: Gamut.StandardRgb)).ToArray()),
                plant_count = (uint)planting.Plants.Count, storm = planting.Storm.Parameters(), cover = planting.Cover.Parameters(), snow = planting.Snow.Parameters(working: Gamut.StandardRgb),
                clip = Atmospheres.Level(frame.Clip), eye = Atmospheres.Upright(frame.Eye), light = Grounds.Lit(planting.Sun, planting.Sky),
                comparison = (scheduling_comparison)frame.Comparison,
            },
        }), pins);
    }
}
