using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Enhancements {
    internal static Fin<Work> Encode(Enhancement field, PixelExtent extent)
        => field switch {
            Enhancement.Guided guide => Fault.Unless(guide.Radius > 0 && guide.Downsample > 0 && guide.Epsilon is > 0f and < float.PositiveInfinity, ImagingReason.Range, guide)
                .Map(_ => Work.Draw((Guide: guide, Extent: extent), new TensorImage(extent),
                    static (scope, state, destination) => Guided(scope, state.Guide, state.Extent, destination))),
            Enhancement.Haze haze =>
                from valid in Fault.Unless(float.IsFinite(haze.Strength) && haze.MinimumTransmission is > 0f and <= 1f && haze.Density is >= 0f and < float.PositiveInfinity
                        && haze.Air.X is > 0f and < float.PositiveInfinity && haze.Air.Y is > 0f and < float.PositiveInfinity && haze.Air.Z is > 0f and < float.PositiveInfinity
                        && haze.AirTolerance is >= 0f and < float.PositiveInfinity && haze.RefinementRadius >= 0
                        && haze.RefinementRadius <= int.Max(extent.Width, extent.Height) && haze.Epsilon is > 0f and < float.PositiveInfinity,
                    ImagingReason.Range, haze)
                let estimate = new PixelPass.Kernel(new PixelKernel<Depth_haze>(new Depth_haze { air = haze.Air, density = haze.Density }), [haze.Distances, haze.Picture], extent)
                let refined = haze.RefinementRadius switch {
                    0 => (PixelPass)estimate,
                    var radius => new PixelPass.Filtered(estimate, new ImageFilter.Guided(haze.Picture.Straight, 2 * radius + 1, haze.Epsilon)),
                }
                select (Work)new Work.Kernel(Parameters.Of(haze.Parameters()).Called("remove_haze"), [haze.Picture, refined]),
        };

    private static IO<Unit> Guided(CommandScope scope, Enhancement.Guided filter, PixelExtent extent, MPSImage destination) {
        int rows = (extent.Height - 1) / filter.Downsample + 1;
        int width = (extent.Width - 1) / filter.Downsample + 1;
        const int Channels = 4;
        uint radius = (uint)((int.Min(filter.Radius, int.Max(extent.Width, extent.Height)) - 1) / filter.Downsample + 1);
        return (from fields in IO.lift(PixelExtent.Validated(width, checked(rows * Channels)))
                from picture in scope.Image(filter.Picture)
                from guide in scope.Image(filter.Guide)
                from source in IO.lift(picture.Dimensions)
                from guidance in IO.lift(guide.Dimensions)
                let external = !ReferenceEquals(picture, guide)
                let intervals = Intervals(width, source.Width, guidance.Width) * (long)Intervals(rows, source.Height, guidance.Height)
                from moments in scope.Scratch(fields)
                from prepared in scope.Dispatch(Kernel(new Guided_moments {
                    rows = (uint)rows, channels = Channels, luminance = filter.Luminance, external_guide = external.Flag,
                }, external ? 2L * intervals : intervals) with { Block = (1, Channels) }, moments, [picture, guide])
                from fitted in Seq((X: true, Epsilon: 0f), (X: false, filter.Epsilon), (X: true, Epsilon: 0f), (X: false, Epsilon: 0f))
                    .Filter(step => (step.X ? width : rows) > 1 || step.Epsilon > 0f)
                    .FoldM(moments, (prior, step) => scope.Chain(fields, prior, (input, output) => scope.Dispatch(new Guided_average {
                        radius = radius, rows = (uint)rows, column = (!step.X).Flag, tolerance = step.Epsilon,
                    }, output, [input], GatherReads(step.X ? width : rows, radius))))
                from restored in scope.Dispatch(new Guided_reconstruction { rows = (uint)rows, channels = Channels, luminance = filter.Luminance },
                    destination, [guide, fitted], Channels + (extent == guidance ? 1L : 4L))
                select restored).Bracket();

        static int Intervals(int length, int picture, int guide)
            => Segments(picture, length) + (picture == guide ? 0 : Segments(guide, length) - 1);

        static long GatherReads(int length, uint radius) {
            long span = long.Min(length, 2L * radius + 1L);
            return span is 1L ? 1L : span / 2L + 2L;
        }
    }
}
