using System.ComponentModel;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Volumes;

namespace Rasm.Metal.Simulation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VolumeSceneSimulation {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    extension(VolumeScene scene) {
        [Description("The scene over a picture with the embers of one of its fires in it, for EffectSupply.Embers. Their light falls on the smoke in the box of that fire, wherever their own volume states one, and they are lit and hidden by all the scene holds")]
        public Fin<Picture> With(Volume fire, Func<NodaTime.Duration, Camera, Option<SurroundingVolumes>, SpriteScene> embers, Seq<VolumeGrid> grids, Picture over, EffectContext context) {
            (NodaTime.Duration time, NodaTime.Duration held, uint _) = scene.Clock.At(context);
            Option<Picture> depth = context.Guide(PlaneRole.Depth);
            VolumeScene around = scene with {
                Volumes = scene.Volumes.Map(volume => volume.Form is VolumeForm.Sprites
                    ? volume with { Floor = fire.Floor, Turn = fire.Turn, SizeX = fire.SizeX, SizeY = fire.SizeY, SizeZ = fire.SizeZ } : volume).Strict(),
            };
            return from camera in context.Camera.ToFin(Fault.Of(MetalReason.Missing, nameof(EffectContext.Camera)))
                   from pictures in scene.Masks.Choose(static mask => mask.Picture).Distinct().Traverse(file => context.Image(file).Map(frame => (file, Picture.Of(frame, s_light)))).As()
                   from lit in around.Around(camera, time, depth, Some(over), pictures: toHashMap(pictures), sights: context.Sights, embers: Some(Seen(camera, None)), grids: grids)
                   select (Seen(camera, Some(lit)) with { Scene = lit.Behind, Depth = depth }).Picture;

            SpriteScene Seen(Camera camera, Option<SurroundingVolumes> lit) => embers(held, camera with { ViewToWorld = camera.ViewToWorld * fire.Inside }, lit) with { Camera = camera };
        }
    }
}
