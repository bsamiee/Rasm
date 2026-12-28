using System.Drawing;
using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using static Rasm.Metal.Pipelines.KernelPrograms;
using static Rasm.Metal.Pipelines.PixelKernels;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Particles {
    private static readonly metal_noise_source_parameters s_glint =
        new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, NoiseBasis.Perlin.Plain.Noise.Octaves, 0f, Fractal.Fbm, 0f, 1f)).Parameters();
    private static readonly SortOrder s_descending = SortOrder.Keyed.Validated(0, @descending: true).ThrowIfFail();
    private static Fin<PixelTable> Quadrature { get; } = PixelTable.Row([.. Iris.Quadrature.Select(static node => new Vector4(node, 0f, 0f))]);

    internal static Fin<Work> Encode(ProceduralField.Particles field, PixelExtent extent)
        => Seq(16, 8, 4, 2, 1).Map(band => (Band: band, Lattices: field.Lattices(extent, band)))
            .Find(static cut => Motes(cut.Lattices) <= InternalMetalTypes.particle_most_candidates).ToFin(Fault.Of(MetalReason.Oversize, field.Elements))
            .Bind(cut => Encode(field with { Integration = Bounded(field.Integration) }, extent, cut.Band, cut.Lattices));

    private static double Motes(Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> lattices) => lattices.Sum(static held => (double)held.Window.Z * held.Window.W);

    private static GaussLegendreRule Bounded(GaussLegendreRule rule)
        => rule.Order <= InternalMetalTypes.particle_most_nodes ? rule : new(rule.IntervalBegin, rule.IntervalEnd, (int)InternalMetalTypes.particle_most_nodes);

    private static Fin<Work> Encode(ProceduralField.Particles particles, PixelExtent extent, int band, Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> lattices) {
        bool emitted = particles.Emitter.Z > 0f;
        bool windy = particles.Turbulence is not 0f && particles.Eddy > 0f;
        bool stationary = !windy && particles.Velocity == Vector2.Zero && particles.Gravity is 0f && particles.Twinkle is 0f
            && (!particles.Covering || particles.Incandescence <= 0f || particles.Fade is 0f);
        double frame = (double)extent.Width / extent.ShortSide;
        long candidates = long.CreateSaturating(lattices.Sum(held => held.Window.W * (emitted ? held.Window.Z
            : double.Clamp(held.Window.Z + 1d - double.Floor(frame / held.Window.X), 1d, held.Window.Z))));
        metal_noise_source_parameters wind = particles.Wind.Parameters();
        return from motes in PixelExtent.Validated((int)Motes(lattices), (extent.Height - 1) / band + 1)
               from lattice in PixelTable.Row(lattices.Bind(static held => Seq(held.Window, held.Travel, held.Slice)).AsSpan())
               from nodes in PixelTable.Row([.. particles.Nodes.Map(static node => new Vector4(node, 0f, 0f))])
               from quadrature in Quadrature
               from block in PixelExtent.Validated(1, (int)InternalMetalTypes.particle_field_planes)
               from planes in PixelExtent.Validated(motes.Width, block.Height * motes.Height)
               let placement = lattices.Count + (windy ? (particles.Shutter > 0d ? 4L : 2L) * (1L + (long)float.Ceiling(wind.octaves.detail)) : 0L)
                   + (particles.Twinkle is 0f || particles.Radiance.IsNone ? 0L : particles.Shutter > 0d ? 4L : 1L)
               let arcs = (particles.Gravity is 0f ? 1L : 2L) * (emitted ? 2L : 1L)
               let paints = particles.Shutter is 0d ? 1L : arcs * (stationary ? 1L : nodes.Width)
               let field = new Picture.Kernel(Parameters.Bound(
                   (Func<Picture, metal_table_texture> bind) => new Dust_field { particles = Layered(bind), width = (uint)extent.Width, height = (uint)extent.Height },
                   (value, reads) => new PixelKernel<Dust_field>(value) { Taps = placement, Block = Some(block), Tables = [lattice], Planes = reads }), [], planes)
               let bounds = new Picture.Filtered(field, new ImageFilter.Crop(new Rectangle(0, 0, motes.Width, motes.Height)))
               select (Work)Dispatch(Layered,
                   [
                       new Picture.Sorted(bounds, s_descending),
                       ColorKernels.Table([.. particles.Colors.Samples, .. particles.Coating.Samples, .. particles.Glow.Samples], particles.Encoding.Transfer),
                       field,
                   ], taps: motes.Width + candidates * (block.Height - 1L + paints), tables: [nodes, quadrature]);

        Particle_layer Layered(Func<Picture, metal_table_texture> bind)
            => new() {
                wind = wind, glint = s_glint, elements = Scattering(particles.Elements, bind),
                scene = particles.Scene.Map(held => bind(held.Depth)).IfNone(default(metal_table_texture)), disc = particles.Aperture.Parameters(), velocity = particles.Velocity,
                softness = particles.Softness, shutter = (float)particles.Shutter, depth = particles.Depth, focal = (float)particles.Focal, defocus = particles.Defocus,
                turbulence = particles.Turbulence, eddy = particles.Eddy, evolution = particles.Evolution,
                radiance = particles.Radiance.Map(static exposure => float.Exp2(exposure)).IfNone(0f),
                incandescence = particles.Incandescence, fade = particles.Fade, fringe = particles.Fringe, twinkle = particles.Twinkle, twinkle_rate = particles.TwinkleRate,
                nearest = particles.Scene.Map(static held => held.Nearest).IfNone(0f), haze = particles.Haze, cooling = particles.Cooling,
                emitter = particles.Emitter, launch = particles.Launch, rim = particles.Rim, cat_eye = particles.CatEye,
                drop_range = particles.DropRange, gravity = particles.Gravity,
                band = (uint)band, covering = particles.Covering.Flag,
                color_count = (uint)particles.Colors.Samples.Length, coating_count = (uint)particles.Coating.Samples.Length, glow_count = (uint)particles.Glow.Samples.Length,
            };
    }
}
