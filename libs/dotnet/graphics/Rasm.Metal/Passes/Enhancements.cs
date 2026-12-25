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
        PixelExtent grid = PixelExtent.Validated((extent.Width - 1) / filter.Downsample + 1, (extent.Height - 1) / filter.Downsample + 1).ThrowIfFail();
        uint radius = (uint)((int.Min(filter.Radius, int.Max(extent.Width, extent.Height)) - 1) / filter.Downsample + 1);
        return (from picture in scope.Image(filter.Picture)
                from guide in scope.Image(filter.Guide)
                from source in IO.lift(picture.Dimensions)
                from guidance in IO.lift(guide.Dimensions)
                let external = !ReferenceEquals(picture, guide)
                let light = Parameters.Of(new Guide_light { luminance = filter.Luminance, external = external.Flag })
                let texels = long.Max(Resampling.FootprintReads(source, grid), Resampling.FootprintReads(guidance, grid))
                from moments in scope.Scratch(grid, 12)
                from prepared in scope.Dispatch(light.Called("guided_moments", external ? 2L * texels : texels) with { WritesLayers = true }, moments, [picture, guide])
                from across in Averaged(moments, column: false, 0f, 12)
                from fitted in Averaged(across, column: true, filter.Epsilon, 8)
                from smoothed in Averaged(fitted, column: false, 0f, 8)
                from finished in Averaged(smoothed, column: true, 0f, 8)
                from restored in scope.Dispatch(light.Called("guided_reconstruction", 3L), destination, [guide, finished])
                select restored).Bracket();

        IO<MPSTemporaryImage> Averaged(MPSTemporaryImage prior, bool column, float tolerance, int channels)
            => scope.Chain(grid, prior, (input, output) => scope.Dispatch(
                Kernel(new Guided_average { radius = radius, column = column.Flag, tolerance = tolerance },
                    (long)prior.FeatureChannels / 4L * (long.Min(column ? grid.Height : grid.Width, 2L * radius + 1L) / 2L + 2L)) with { WritesLayers = true },
                output, [input]), channels: channels);
    }
}
