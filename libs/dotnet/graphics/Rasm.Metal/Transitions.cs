using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union TransitionRecord(
    shader_order_transition, shader_camera_transition, shader_container_transition, shader_genie_transition, shader_morph_transition, shader_parallax_transition,
    shader_prism_transition, shader_panel_transition, shader_page_transition, shader_cloth_transition, shader_melt_transition);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Transitions {
    private const string Prefix = "shader_";
    private const string Suffix = "_transition";

    extension(PixelPass first) {
        public Fin<PixelPass> Into(PixelPass second, PixelExtent extent, TransitionRecord record, float progress, uint frame = 0u, Option<PixelPass> field = default) {
            return record switch {
                shader_order_transition order => Drawn(order with { frame = Framed(order.frame) }, order.frame, least: 1L, reads: 64L),
                shader_camera_transition camera => Drawn(camera with { frame = Framed(camera.frame) }, camera.frame, least: 1L, reads: 2L),
                shader_container_transition container => Drawn(container with { frame = Framed(container.frame) }, container.frame, least: 1L, reads: 2L),
                shader_genie_transition genie => Drawn(genie with { frame = Framed(genie.frame) }, genie.frame, least: 1L, reads: 2L),
                shader_morph_transition morph => Drawn(morph with { frame = Framed(morph.frame) }, morph.frame, least: 1L, reads: 6L),
                shader_parallax_transition parallax => Drawn(parallax with { frame = Framed(parallax.frame) }, parallax.frame, least: 1L, reads: 514L),
                shader_prism_transition prism => Prisms(prism with { frame = Framed(prism.frame), extent = Vector64.ConvertToSingle(Vector64.Create(extent.Width, extent.Height)) }),
                shader_panel_transition panel => Drawn(panel with { frame = Framed(panel.frame) }, panel.frame, least: 4L, reads: 192L),
                shader_page_transition page => Drawn(page with { frame = Framed(page.frame) }, page.frame, least: 4L, reads: 8L),
                shader_cloth_transition cloth => Drawn(cloth with { frame = Framed(cloth.frame) }, cloth.frame, least: 4L, reads: 384L),
                shader_melt_transition melt => Drawn(melt with { frame = Framed(melt.frame) }, melt.frame, least: 4L, reads: 4L),
            };

            shader_transition_frame Framed(shader_transition_frame stated) {
                metal_pixel_encoding light = new() { encoding = metal_display_encoding.linear_srgb, alpha = metal_pixel_alpha.premultiplied };
                return stated with { progress = progress, index = frame, source = light, destination = light, output = light };
            }

            Fin<Unit> Timed(shader_transition_frame shown)
                => Fault.Unless(progress is >= 0f and <= 1f && shown.taps <= (uint)shader_transition_limit.taps, ImagingReason.Range, (progress, shown.taps));

            Fin<PixelPass> Prisms(shader_prism_transition prism)
                => from timed in Timed(prism.frame)
                   from lanes in PixelExtent.Validated((int)TransitionTypes.shader_transition_lanes, 1)
                   let taps = uint.Max(TransitionTypes.shader_prism_samples, prism.frame.taps)
                   from block in PixelExtent.Validated(lanes.Width / (int)BitOperations.RoundUpToPowerOf2(uint.Min(taps, (uint)lanes.Width)), 1)
                   from delays in Delays(prism)
                   select (PixelPass)new PixelPass.Kernel(
                       new PixelKernel<shader_prism_transition>(prism, 384L * taps * block.Width) { Entry = "transition_prism", Group = lanes, Block = block },
                       [first, second, .. delays.ToSeq()], extent);

            Fin<Option<PixelPass>> Delays(shader_prism_transition prism)
                => prism.stagger > 0f && progress is > 0f and < 1f
                    ? PixelExtent.Validated(Count(prism.count[0]), Count(prism.count[1])).Map(size => Some<PixelPass>(new PixelPass.Kernel(
                        new PixelKernel<shader_prism_transition>(prism) { Entry = "transition_prism_delays" }, [first, second, .. field.ToSeq()], size)))
                    : Option<PixelPass>.None;

            static int Count(float value) => int.Clamp((int)value, 1, (int)shader_transition_limit.prisms);

            Fin<PixelPass> Drawn<T>(T stated, shader_transition_frame shown, long least, long reads) where T : unmanaged
                => Timed(shown).Map(PixelPass (_) => new PixelPass.Kernel(
                    new PixelKernel<T>(stated, reads * long.Max(least, shown.taps)) {
                        Library = typeof(Transitions).Assembly, Entry = $"transition_{typeof(T).Name[Prefix.Length..^Suffix.Length]}",
                    }, [first, second, .. field.ToSeq()], extent));
        }
    }
}
