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
        [Description("Light of the volumes apart from what stands in them, with its slices of distance, so particles and sprites are lit and hidden inside the smoke. One drawing gives it all")]
        public SurroundingVolumes Around(Camera camera, NodaTime.Duration time, Option<Picture> depth = default, params Seq<VolumeGrid> grids) {
            ProceduralField.Volumes held = new(scene, camera, time.TotalSeconds, 0u) { Depth = depth, Grids = grids };
            PixelExtent extent = camera.Lens.Extent;
            effect_froxels cut = Cut(held);
            KernelOutput slices = new KernelOutput.Volume(PixelExtent.Validated((extent.Width - 1) / scene.View.Pixels + 1, (extent.Height - 1) / scene.View.Pixels + 1).ThrowIfFail(), scene.View.Slices);
            KernelRun run = new(new KernelPlan(typeof(SurroundingLight).Assembly, BundledNativeLibrary.Export(nameof(NativeMethods.effect_volume_plan)), extent, () => Stated(held)) {
                Reads = [
                    .. depth.Map(static picture => ((uint)effect_volume_role.depth, (KernelResource)picture)).ToSeq(),
                    .. grids.Map(static (grid, number) => ((uint)effect_volume_role.grid + (uint)number, (KernelResource)grid.Cells)),
                ],
                Writes = [
                    (uint)effect_volume_role.light, (uint)effect_volume_role.transmission,
                    (uint)effect_volume_role.froxel_light, (uint)effect_volume_role.froxel_transmission, (uint)effect_volume_role.froxel_fluence,
                ],
            }, new KernelOutput.Picture(extent), new KernelOutput.Picture(extent), slices, slices, slices);
            return new SurroundingVolumes(run.Picture(0), run.Picture(1)) {
                Slices = new VolumeSlices(run.Volume(2), run.Volume(3), UnitsNet.Length.FromMeters(cut.reach)) { Growth = cut.growth, Fluence = run.Volume(4) },
            };
        }
    }

    private static unsafe (nint Address, IDisposable Owner) Stated(ProceduralField.Volumes held) {
        PinnedMemory pins = new();
        return ((nint)pins.Of<effect_volume_scene>(new[] { LitVolumes.Stated(held, pins) }), pins);
    }

    private static unsafe effect_froxels Cut(ProceduralField.Volumes held) {
        (nint address, IDisposable owner) = Stated(held);
        using (owner)
            return NativeMethods.effect_volume_froxels((effect_volume_scene*)address);
    }
}
