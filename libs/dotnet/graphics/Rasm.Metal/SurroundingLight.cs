using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurroundingLight {
    extension(VolumeScene scene) {
        public Fin<SurroundingVolumes> Around(Camera camera, NodaTime.Duration time, Option<Picture> depth = default, Option<Picture> behind = default, Option<Accumulation> averaged = default, Option<SurroundingVolumes> before = default,
            HashMap<string, Picture> pictures = default, HashMap<SceneSight, (Camera Camera, Picture Depth)> sights = default, Option<SpriteScene> embers = default, uint stream = 0u,
            params Seq<VolumeGrid> grids) => scene.Given(grids.Count)
                .Bind(_ => Fault.Unless(embers.ForAll(held => held.Camera == camera), ImagingReason.Mismatch, nameof(SpriteScene.Camera))).Bind(_ => scene.Pictured(file => pictures.Find(file).ToFin(Fault.Of(ImagingReason.Missing, file)))).Map(masks => {
                    Option<DrawnSlices> last = before.Bind(static light => light.Drawn);
                    VolumePicture held = new(scene, camera, time.TotalSeconds, stream) { Scene = behind, Depth = depth, Grids = grids, Masks = masks, Shades = scene.Shaded(sights), Embers = embers.Map(static held => (held.Rows, held.Count)) };
                    PixelExtent extent = camera.Lens.Extent;
                    effect_froxels cut = Cut(held);
                    KernelOutput slices = new KernelOutput.Volume(PixelExtent.Validated((extent.Width - 1) / scene.View.Pixels + 1, (extent.Height - 1) / scene.View.Pixels + 1).ThrowIfFail(), scene.View.Slices);
                    KernelRun run = (LitVolumes.Stated(held, averaged.Map(settings => (settings, last))) with {
                        Written = Seq(effect_volume_role.light, effect_volume_role.transmission, effect_volume_role.froxel_light, effect_volume_role.froxel_transmission, effect_volume_role.froxel_fluence).Concat(behind.Map(static _ => effect_volume_role.bent).ToSeq())
                            .Map(PlannedOperation.Number).Strict(),
                    }).Run(extent, version: None, [new KernelOutput.Picture(extent), new KernelOutput.Picture(extent), slices, slices, slices, .. behind.Map(KernelOutput (_) => new KernelOutput.Picture(extent)).ToSeq()]);
                    return new SurroundingVolumes(run.Picture(0), run.Picture(1)) {
                        Slices = new VolumeSlices(run.Volume(2), run.Volume(3), UnitsNet.Length.FromMeters(cut.reach)) { Growth = cut.growth, Fluence = run.Volume(4) },
                        Behind = behind.Map(_ => run.Picture(5)),
                        Drawn = new DrawnSlices(new reconstruction_froxel_grid { camera = Atmospheres.Upright(camera).camera, reach = cut.reach, growth = cut.growth }, held.Time, last.Map(static light => light.Frame + 1u).IfNone(0u)),
                    };
                });
    }

    private static unsafe effect_froxels Cut(VolumePicture held) {
        using PinnedMemory pins = new();
        return NativeMethods.effect_volume_froxels(pins.Of<effect_volume_scene>(LitVolumes.Stated(held, pins)));
    }
}
