using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Transitions {
    private static readonly Seq<effect_transition_role> s_planes = [
        effect_transition_role.motion, effect_transition_role.returning, effect_transition_role.first_depth, effect_transition_role.second_depth, effect_transition_role.guide,
    ];

    extension(Picture first) {
        [Description("This picture as it changes into a second one, at a moment from 0 to 1. Planes are what the transition reads beside the two, by their roles. "
            + "Draw the arrival in place of the picture for when each place changes, how fast that runs over the frame and which piece the place is part of, which dust, light or sound can follow")]
        public Fin<Picture> Into(
            Picture second, PixelExtent extent, effect_transition transition, float progress, uint frame = 0u, Option<float> rate = default,
            HashMap<effect_transition_role, Picture> planes = default, effect_transition_role drawn = effect_transition_role.picture) {
            metal_pixel_encoding light = new() { alpha = metal_pixel_alpha.premultiplied };
            effect_transition_scene stated = transition.scene;
            effect_transition moment = transition with {
                scene = stated with {
                    frame = stated.frame with { index = frame, source = light, destination = light, output = light },
                    timing = stated.timing with { progress = progress, rate = rate.IfNone(stated.timing.seconds > 0f ? 1f / stated.timing.seconds : 0f) },
                    motion = Meant(effect_transition_role.motion, stated.motion, 1f),
                    returning = Meant(effect_transition_role.returning, stated.returning, -1f),
                },
            };
            Seq<effect_transition_role> missing = Read(transition).Filter(role => !planes.ContainsKey(role)).Strict();
            return from timed in Fault.Unless(progress is >= 0f and <= 1f, ImagingReason.Range, progress)
                   from shown in Fault.Unless(drawn is effect_transition_role.picture or effect_transition_role.arrival, ImagingReason.Unsupported, drawn)
                   from supplied in Fault.Unless(missing.IsEmpty, ImagingReason.Missing, missing)
                   select new KernelRun(new KernelPlan(typeof(Transitions).Assembly, BundledNativeLibrary.Export(nameof(Planners.effect_transition_plan)), extent, PlannedRun.Pinned(_ => moment)) {
                       Reads = (Seq((Role: effect_transition_role.first, Picture: first), (effect_transition_role.second, second))
                               + s_planes.Choose(role => planes.Find(role).Map(picture => (Role: role, Picture: picture))))
                           .Map(static row => ((uint)row.Role, (KernelResource)row.Picture)).Strict(),
                       Writes = [(uint)drawn],
                       Version = XxHash128.HashToUInt128(MemoryMarshal.AsBytes<effect_transition>([moment])),
                   }, new KernelOutput.Picture(extent)).Picture();

            motion_field Meant(effect_transition_role role, motion_field motion, float seconds)
                => !planes.ContainsKey(role) ? default : motion.span is 0f ? ShadingTypes.motion_field_displacement(seconds) : motion;
        }
    }

    private static Seq<effect_transition_role> Read(effect_transition transition)
        => (transition.geometry is effect_transition_geometry.morph || transition.scene.flow.carried is not 0f ? Seq(effect_transition_role.motion) : [])
           + (transition.scene.camera.parallax != Vector2.Zero ? Seq(effect_transition_role.first_depth, effect_transition_role.second_depth) : [])
           + (transition.scene.wipe is { influence: > 0f } wipe && wipe.light.X == wipe.light.Y ? Seq(effect_transition_role.guide) : []);
}
