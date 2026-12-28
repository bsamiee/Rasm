using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using UnitsNet;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A sun or moon as a lamp so far away that its light comes from one direction")]
public sealed record SkyLamp(
    [property: Description("Direction toward it in the world")] Vector3 Direction, Angle Radius,
    [property: Description("Light of its face in the values of the picture, linear Rec.709")] Vector3 Radiance);

[Description("A straight piece of a bolt as a glowing tube")]
public sealed record BoltLamp(
    Vector3 Start, Vector3 End, float Radius, [property: Description("Light of its side in the values of the picture, linear Rec.709")] Vector3 Radiance);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SkyLamps {
    extension(Sky sky) {
        [Description("The suns and moons as they light a place in the world, after the air and before any cloud. Dark once they have set. A panorama without discs lights the same scene beside them")]
        public unsafe Seq<SkyLamp> Lamps(Vector3 place = default) {
            effect_sky_scene seen = Atmospheres.Lit(sky, new Camera(Matrix4x4.CreateTranslation(place), new Projection.Equirectangular(PixelExtent.Reference), None));
            metal_light[] lights = new metal_light[sky.Lights.Count];
            fixed (metal_light* first = lights)
                return toSeq(lights).Take((int)NativeMethods.effect_sky_lights_read(&seen, first))
                    .Map(static light => new SkyLamp(Atmospheres.Level(light.center), Angle.FromRadians(light.angular_radius), light.radiance)).Strict();
        }
    }

    extension(Lightning lightning) {
        [Description("Tubes that light a scene as the bolt does at the time of the picture, in as few or many as fit: the channel in even lengths, then its largest forks")]
        public unsafe Fin<Seq<BoltLamp>> Lamps(EffectContext context, int most = 16)
            => lightning.Seen(context).Map(bolt => {
                using PinnedMemory pins = new();
                effect_lightning stated = Bolts.Stated(bolt, pins);
                metal_light[] lights = new metal_light[most];
                fixed (metal_light* first = lights)
                    return toSeq(lights).Take((int)NativeMethods.effect_lightning_lamps_read(&stated, first, (nuint)most))
                        .Map(static light => new BoltLamp(light.center - light.across, light.center + light.across, light.up.Length(), light.radiance)).Strict();
            });
    }
}
