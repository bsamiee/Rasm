using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Transitions {
    private static readonly Seq<effect_transition_role> s_planes = [
        effect_transition_role.motion, effect_transition_role.returning, effect_transition_role.confidence, effect_transition_role.first_depth, effect_transition_role.second_depth,
        effect_transition_role.guide,
    ];

    extension(PixelPass first) {
        public Fin<PixelPass> Into(
            PixelPass second, PixelExtent extent, effect_transition transition, float progress, uint frame = 0u, Option<float> rate = default,
            HashMap<effect_transition_role, PixelPass> planes = default) {
            metal_pixel_encoding light = new() { alpha = metal_pixel_alpha.premultiplied };
            effect_transition_scene stated = transition.scene;
            effect_transition_scene scene = stated with {
                frame = stated.frame with { index = frame, source = light, destination = light, output = light },
                timing = stated.timing with { progress = progress, rate = rate.IfNone(1f / stated.timing.seconds) },
            };
            Seq<effect_transition_role> missing = Read(transition).Filter(role => !planes.ContainsKey(role)).Strict();
            return from timed in Fault.Unless(progress is >= 0f and <= 1f && scene.frame.taps <= (uint)effect_transition_limit.taps, ImagingReason.Range, (progress, scene.frame.taps))
                   from supplied in Fault.Unless(missing.IsEmpty, ImagingReason.Missing, missing)
                   from sheet in Sheet(transition)
                   from trusted in PixelPass.Table([Vector4.One])
                   let taps = long.Max(sheet.Least, scene.frame.taps)
                   let pictures = Seq(first, second) + s_planes.Map(role => planes.Find(role).IfNone(role is effect_transition_role.confidence ? trusted : KernelPrograms.Clear))
                   from drawn in transition.geometry is effect_transition_geometry.prisms
                       ? Turned(taps, sheet.Reads, pictures)
                       : (PixelPass)new PixelPass.Kernel(
                           new PixelKernel<effect_transition_scene>(scene, sheet.Reads * taps) { Entry = $"effect_transition_{transition.geometry}", Companion = sheet.Record }, pictures, extent)
                   select drawn;

            Fin<PixelPass> Turned(long taps, long reads, Seq<PixelPass> pictures) {
                effect_transition_prisms prisms = transition.prisms with { extent = Vector64.ConvertToSingle(Vector64.Create(extent.Width, extent.Height)) };
                return from lanes in PixelExtent.Validated((int)effect_transition_limit.lanes, 1)
                       from block in PixelExtent.Validated(lanes.Width / (int)BitOperations.RoundUpToPowerOf2((uint)long.Min(taps, lanes.Width)), 1)
                       from delays in scene.timing.stagger > 0f && progress is > 0f and < 1f
                           ? PixelExtent.Validated(Count(prisms.count[0]), Count(prisms.count[1] > 0f ? prisms.count[1] : MathF.Round(prisms.count[0] * extent.Height / extent.Width, MidpointRounding.AwayFromZero))).Map(size => Some<PixelPass>(new PixelPass.Kernel(
                               new PixelKernel<effect_transition_scene>(scene) { Entry = "effect_prism_delays", Companion = Bytes(prisms) }, pictures, size)))
                           : Option<PixelPass>.None
                       select (PixelPass)new PixelPass.Kernel(
                           new PixelKernel<effect_transition_scene>(scene, reads * taps * block.Width) { Entry = "effect_prism_picture", Companion = Bytes(prisms), Group = lanes, Block = block },
                           pictures + delays.ToSeq(), extent);
            }
        }
    }

    private static Seq<effect_transition_role> Read(effect_transition transition)
        => (transition.geometry is effect_transition_geometry.morph ? Seq(effect_transition_role.motion, effect_transition_role.returning) : [])
           + (transition.scene.flow.sampled > 0f ? Seq(effect_transition_role.motion) : [])
           + (transition.scene.camera.parallax != Vector2.Zero ? Seq(effect_transition_role.first_depth, effect_transition_role.second_depth) : [])
           + (transition.scene.wipe is { influence: > 0f, guide.kind: not shader_coverage_kind.light } ? Seq(effect_transition_role.guide) : []);

    private static Fin<(ReadOnlyMemory<byte> Record, long Least, long Reads)> Sheet(effect_transition transition)
        => transition.geometry switch {
            effect_transition_geometry.flat => (ReadOnlyMemory<byte>.Empty, 1L, transition.scene.camera.parallax == Vector2.Zero ? 64L : 66L + (2L * transition.scene.camera.steps)),
            effect_transition_geometry.prisms => (Bytes(transition.prisms), 4L, 384L),
            effect_transition_geometry.panels => (Bytes(transition.panels), 4L, 192L),
            effect_transition_geometry.page => (Bytes(transition.page), 4L, 8L),
            effect_transition_geometry.curtain => (Bytes(transition.curtain), 4L, 384L),
            effect_transition_geometry.melt => (Bytes(transition.melt), 4L, 4L),
            effect_transition_geometry.genie => (Bytes(transition.genie), 1L, 2L),
            effect_transition_geometry.container => (Bytes(transition.container), 1L, 2L),
            effect_transition_geometry.morph => (Bytes(transition.morph), 1L, 15L),
            effect_transition_geometry.sand or effect_transition_geometry.shatter or _ => Fault.Of(ImagingReason.Unsupported, transition.geometry),
        };

    private static int Count(float value) => int.Clamp((int)value, 1, (int)effect_transition_limit.prisms);

    private static ReadOnlyMemory<byte> Bytes<T>(T record) where T : unmanaged => MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in record)).ToArray();
}
