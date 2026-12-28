using System.ComponentModel;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Transitions;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TransitionReading {
    [Description("The finished picture")] Picture,
    [Description("Share of the transition at which each place starts to change, how fast that share rises to the right and down in one meter, and the number of the piece the place belongs to, 0 for none. Dust, light or sound can follow it")] Arrival,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Transitions {
    extension(Picture first) {
        [Description("This picture as it changes into a second one. Both are linear light, premultiplied")]
        public Fin<Picture> Into(Picture second, PixelExtent extent, Transition transition, TransitionMoment moment, TransitionReading reading = TransitionReading.Picture) {
            shading_color_pixel light = new() { alpha = shading_color_alpha.premultiplied };
            float seconds = (float)transition.Scene.Timing.Seconds.TotalSeconds;
            effect_transition stated = transition.Parameters(
                Gamut.StandardRgb, light, light, light, moment.Frame, moment.Progress, moment.Rate.IfNone(seconds > 0f ? 1f / seconds : 0f), transition.Scene.Camera.Iris.Circumradius,
                moment.Motion.Map(static held => held.Field).IfNone(default(shading_motion_field)), moment.Returning.Map(static held => held.Field).IfNone(default(shading_motion_field)));
            Seq<TransitionGuide> missing = transition.Missing(moment);
            return from timed in Fault.Unless(moment.Progress is >= 0f and <= 1f, ImagingReason.Range, moment.Progress)
                   from guided in Fault.Unless(missing.IsEmpty, ImagingReason.Missing, missing)
                   select PlannedOperation.Of(nameof(Planners.effect_transition_plan), stated, reading is TransitionReading.Arrival ? effect_transition_role.arrival : effect_transition_role.picture, [
                       (effect_transition_role.first, first), (effect_transition_role.second, second),
                       (effect_transition_role.motion, moment.Motion.Map(static held => held.Vectors)), (effect_transition_role.returning, moment.Returning.Map(static held => held.Vectors)),
                       (effect_transition_role.first_depth, moment.Depths.Map(static held => held.First)), (effect_transition_role.second_depth, moment.Depths.Map(static held => held.Second)),
                       (effect_transition_role.guide, moment.Order), (effect_transition_role.density, moment.Density),
                   ]).Run(extent, Some(XxHash128.HashToUInt128(MemoryMarshal.AsBytes<effect_transition>([stated]))), new KernelOutput.Picture(extent)).Picture();
        }
    }
}
