using System.ComponentModel;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurroundingLight {
    extension(VolumeScene scene) {
        [Description("Light of the volumes apart from what stands in them, with its slices of distance, so particles and sprites are lit and hidden inside the smoke. One drawing gives it all. A volume that names a grid not given is refused by its number")]
        public Fin<SurroundingVolumes> Around(Camera camera, NodaTime.Duration time, Option<Picture> depth = default, params Seq<VolumeGrid> grids) => scene.Given(grids.Count).Map(_ => {
            ProceduralField.Volumes held = new(scene, camera, time.TotalSeconds, 0u) { Depth = depth, Grids = grids };
            PixelExtent extent = camera.Lens.Extent;
            effect_froxels cut = Cut(held);
            KernelOutput slices = new KernelOutput.Volume(PixelExtent.Validated((extent.Width - 1) / scene.View.Pixels + 1, (extent.Height - 1) / scene.View.Pixels + 1).ThrowIfFail(), scene.View.Slices);
            KernelRun run = (LitVolumes.Stated(held) with {
                Written = Seq(effect_volume_role.light, effect_volume_role.transmission, effect_volume_role.froxel_light, effect_volume_role.froxel_transmission, effect_volume_role.froxel_fluence)
                    .Map(PlannedOperation.Number).Strict(),
            }).Run(extent, version: None, new KernelOutput.Picture(extent), new KernelOutput.Picture(extent), slices, slices, slices);
            return new SurroundingVolumes(run.Picture(0), run.Picture(1)) {
                Slices = new VolumeSlices(run.Volume(2), run.Volume(3), UnitsNet.Length.FromMeters(cut.reach)) { Growth = cut.growth, Fluence = run.Volume(4) },
            };
        });
    }

    private static unsafe effect_froxels Cut(ProceduralField.Volumes held) {
        using PinnedMemory pins = new();
        return NativeMethods.effect_volume_froxels(pins.Of<effect_volume_scene>(new[] { LitVolumes.Stated(held, pins) }));
    }
}
