using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Volumes;

namespace Rasm.Metal.Simulation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VolumeSceneSimulation {
    extension(VolumeScene scene) {
        public Fin<Picture> With(Volume fire, Func<NodaTime.Duration, ParticleView, SpriteScene> embers, Seq<VolumeGrid> grids, Picture over, EffectContext context) {
            (NodaTime.Duration time, NodaTime.Duration held, uint _) = scene.Clock.At(context);
            Option<Picture> depth = context.Guide(PlaneRole.Depth);
            VolumeScene around = scene with {
                Volumes = scene.Volumes.Map(volume => volume.Form is VolumeForm.Sprites
                    ? volume with { Floor = fire.Floor, Turn = fire.Turn, SizeX = fire.SizeX, SizeY = fire.SizeY, SizeZ = fire.SizeZ } : volume).Strict(),
            };
            return from camera in context.Camera.ToFin(Fault.Of(MetalReason.Missing, nameof(EffectContext.Camera)))
                   from pictures in scene.Masks.Choose(static mask => mask.Picture).Distinct().Traverse(file => context.Image(file).Map(frame => (file, Picture.Of(frame, ColorEncoding.LinearSrgb)))).As()
                   from lit in around.Around(camera, time, depth, Some(over), pictures: toHashMap(pictures), sights: context.Sights, embers: Some(Seen(camera, None)), stream: context.Stream, grids: grids)
                   select (Seen(camera, Some(lit)) with { Scene = lit.Behind, Depth = depth }).Picture;

            Camera Inside(Camera camera) => camera with { ViewToWorld = camera.ViewToWorld * fire.Inside };
            SpriteScene Seen(Camera camera, Option<SurroundingVolumes> lit)
                => embers(held, new ParticleView(Inside(camera)) { Opened = context.PreviousCamera.Map(Inside), Volumes = lit }) with { Camera = camera };
        }
    }
}
