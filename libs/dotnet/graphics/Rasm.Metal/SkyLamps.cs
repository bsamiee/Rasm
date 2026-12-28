using System.ComponentModel;
using System.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SkyLamps {
    extension(Sky sky) {
        [Description("The suns and moons as they light a place in the world, after the air and before any cloud. Dark once they have set. A panorama without discs lights the same scene beside them")]
        public unsafe Seq<EffectLamp.Distant> Lamps(Vector3 place = default) {
            effect_sky_scene seen = Atmospheres.Lit(sky, new Camera(Matrix4x4.CreateTranslation(place), new LensProjection.Equirectangular(PixelExtent.Reference), None));
            shading_light[] lights = new shading_light[sky.Lights.Count];
            fixed (shading_light* first = lights)
                return lights.Length is 0 ? [] : Distant(lights.AsMemory(0, (int)NativeMethods.effect_sky_lights_read(&seen, first)));
        }

        [Description("The whole sky apart from the discs, in an equal-area octahedral map. Each level holds radiance and sampling weights. Turn takes world directions to the map")]
        public IO<(TextureLease Map, Quaternion Turn)> Radiance(MetalRenderer renderer, EffectContext context, int side = 512, Seq<CloudFields> fields = default) {
            Fin<TextureLease> Allocated() {
                using MTLTextureDescriptor descriptor = new() {
                    TextureType = MTLTextureType.k2D, PixelFormat = MTLPixelFormat.RGBA32Float, Width = (nuint)side, Height = (nuint)side, MipmapLevelCount = (nuint)(int.Log2(side) + 1),
                    StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
                };
                return renderer.Textures.Leased(descriptor);
            }

            return from power in IO.lift(Fault.Unless(int.IsPow2(side), ImagingReason.Range, side))
                   from view in IO.lift((sky with { Discs = false }).Seen(context with { Camera = context.Camera || Some(new Camera(Matrix4x4.Identity, new LensProjection.Equirectangular(context.Extent), None)) }))
                   from map in IO.lift(Allocated).Transferring(
                       texture => (from run in IO.lift(Atmospheres.Radiance(view with { Shade = None, Fields = fields }, texture))
                                   from submission in use(renderer.Submit(run))
                                   from done in submission.Completed
                                   select texture).Bracket(), static texture => IO.lift(texture.Dispose))
                   select (map, Atmospheres.SkyTurn);
        }

        [Description("Each sun and moon in sky order after air and clouds, at the camera or the origin when no camera is given")]
        public IO<Seq<EffectLamp.Distant>> Lamps(MetalRenderer renderer, EffectContext context, Seq<CloudFields> fields = default)
            => sky.Clouds.IsEmpty ? IO.lift(() => sky.Lamps(context.Camera.Map(static camera => camera.ViewToWorld.Translation).IfNone(Vector3.Zero)))
                : sky.Lights.IsEmpty ? IO.pure(Seq<EffectLamp.Distant>())
                : from view in IO.lift(sky.Lighting(context with { Camera = context.Camera || Some(new Camera(Matrix4x4.Identity, new LensProjection.Equirectangular(context.Extent), None)) }))
                  from rows in IO.lift(Atmospheres.Lamps(view with { Shade = None, Fields = fields }))
                  from lights in renderer.Measured(rows.Read<shading_light>())
                  select Distant(lights);
    }

    private static Seq<EffectLamp.Distant> Distant(ReadOnlyMemory<shading_light> lights)
        => toSeq(Range(0, lights.Length)).Map(index => {
            shading_light light = lights.Span[index];
            return (EffectLamp.Distant)EffectLamp.Of(light with { center = Atmospheres.Level(light.center) });
        }).Strict();

    extension(Lightning lightning) {
        [Description("Tubes that light a scene, or the clouds of a sky, as the bolt does at the time of the picture, in as few or many as fit: the channel in even lengths, then its largest forks")]
        public unsafe Fin<Seq<EffectLamp.Tube>> Lamps(EffectContext context, int most = 16)
            => lightning.Seen(context).Map(bolt => {
                using PinnedMemory pins = new();
                effect_lightning stated = Bolts.Parameters(bolt, pins);
                shading_light[] lights = new shading_light[int.Max(0, most)];
                fixed (shading_light* first = lights) {
                    int count = (int)NativeMethods.effect_lightning_lamps_read(&stated, first, (nuint)lights.Length);
                    return toSeq(Range(0, count)).Map(index => (EffectLamp.Tube)EffectLamp.Of(lights[index])).Strict();
                }
            });
    }
}
