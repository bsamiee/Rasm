using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Transitions {
    private static readonly Seq<effect_transition_role> s_planes = [
        effect_transition_role.motion, effect_transition_role.returning, effect_transition_role.first_depth, effect_transition_role.second_depth, effect_transition_role.guide,
    ];

    extension(Picture first) {
        public Fin<Picture> Into(
            Picture second, PixelExtent extent, effect_transition transition, float progress, uint frame = 0u, Option<float> rate = default,
            HashMap<effect_transition_role, Picture> planes = default) {
            metal_pixel_encoding light = new() { alpha = metal_pixel_alpha.premultiplied };
            effect_transition_scene stated = transition.scene;
            effect_transition_scene scene = stated with {
                frame = stated.frame with { index = frame, source = light, destination = light, output = light },
                timing = stated.timing with { progress = progress, rate = rate.IfNone(1f / stated.timing.seconds) },
                motion = Meant(effect_transition_role.motion, stated.motion, 1f),
                returning = Meant(effect_transition_role.returning, stated.returning, -1f),
            };
            Seq<effect_transition_role> missing = Read(transition).Filter(role => !planes.ContainsKey(role)).Strict();
            return from timed in Fault.Unless(progress is >= 0f and <= 1f && scene.frame.taps <= (uint)effect_transition_limit.taps, ImagingReason.Range, (progress, scene.frame.taps))
                   from supplied in Fault.Unless(missing.IsEmpty, ImagingReason.Missing, missing)
                   from sheet in Sheet(transition)
                   let pictures = (Seq(first, second) + s_planes.Map(role => planes.Find(role).IfNone(KernelRecord.Clear))).Map(static picture => (KernelResource)picture)
                   from drawn in transition.geometry is effect_transition_geometry.prisms
                       ? Turned(pictures)
                       : KernelRecord.Kernel(scene, sheet.Function).Drawn(extent, pictures + sheet.Rows.Map(static rows => (KernelResource)rows).ToSeq())
                   select drawn;

            motion_field Meant(effect_transition_role role, motion_field motion, float seconds)
                => !planes.ContainsKey(role) ? default : motion.span is 0f ? ShadingTypes.motion_field_displacement(seconds) : motion;

            Fin<Picture> Turned(Seq<KernelResource> pictures) {
                effect_transition_prisms prisms = transition.prisms with { extent = Vector64.ConvertToSingle(Vector64.Create(extent.Width, extent.Height)) };
                int lanes = (int)effect_transition_limit.lanes;
                int span = lanes / (int)BitOperations.RoundUpToPowerOf2(uint.Clamp(scene.frame.taps, 4u, (uint)lanes));
                Seq<KernelResource> read = pictures.Add(KernelRows.Of(prisms));
                return from delays in scene.timing.stagger > 0f && progress is > 0f and < 1f
                           ? PixelExtent.Validated(Count(prisms.count[0]), Count(prisms.count[1] > 0f ? prisms.count[1] : MathF.Round(prisms.count[0] * extent.Height / extent.Width, MidpointRounding.AwayFromZero))).Map(size => Some(KernelRecord.Kernel(scene, ShaderFunction.EffectPrismDelays).Drawn(size, read)))
                           : Option<Picture>.None
                       select new KernelRun(KernelRecord.Kernel(scene, ShaderFunction.EffectPrismPicture) with { Reads = read.Add(KernelResource.Of(delays)) }, new KernelOutput.Picture(extent)) {
                           Grid = KernelGrid.Groups((extent.Width + span - 1) / span, extent.Height),
                       }.Picture();
            }
        }
    }

    private static Seq<effect_transition_role> Read(effect_transition transition)
        => (transition.geometry is effect_transition_geometry.morph || transition.scene.flow.carried is not 0f ? Seq(effect_transition_role.motion) : [])
           + (transition.scene.camera.parallax != Vector2.Zero ? Seq(effect_transition_role.first_depth, effect_transition_role.second_depth) : [])
           + (transition.scene.wipe is { influence: > 0f } wipe && wipe.light.X == wipe.light.Y ? Seq(effect_transition_role.guide) : []);

    private static Fin<(ShaderFunction Function, Option<KernelRows> Rows)> Sheet(effect_transition transition)
        => transition.geometry switch {
            effect_transition_geometry.flat => (ShaderFunction.EffectTransitionFlat, Option<KernelRows>.None),
            effect_transition_geometry.prisms => (ShaderFunction.EffectPrismPicture, Some(KernelRows.Of(transition.prisms))),
            effect_transition_geometry.panels => (ShaderFunction.EffectTransitionPanels, Some(KernelRows.Of(transition.panels))),
            effect_transition_geometry.page => (ShaderFunction.EffectTransitionPage, Some(KernelRows.Of(transition.page))),
            effect_transition_geometry.curtain => (ShaderFunction.EffectTransitionCurtain, Some(KernelRows.Of(transition.curtain))),
            effect_transition_geometry.melt => (ShaderFunction.EffectTransitionMelt, Some(KernelRows.Of(transition.melt))),
            effect_transition_geometry.genie => (ShaderFunction.EffectTransitionGenie, Some(KernelRows.Of(transition.genie))),
            effect_transition_geometry.container => (ShaderFunction.EffectTransitionContainer, Some(KernelRows.Of(transition.container))),
            effect_transition_geometry.morph => (ShaderFunction.EffectTransitionMorph, Some(KernelRows.Of(transition.morph))),
            effect_transition_geometry.shatter or _ => Fault.Of(ImagingReason.Unsupported, transition.geometry),
        };

    private static int Count(float value) => int.Clamp((int)value, 1, (int)effect_transition_limit.prisms);
}
