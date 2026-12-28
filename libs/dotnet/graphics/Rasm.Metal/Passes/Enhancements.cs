using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Enhancements {
    internal static Fin<Work> Encode(Enhancement field, PixelExtent extent)
        => field switch {
            Enhancement.Guided guide => Fault.Unless(guide.Radius > 0 && guide.Downsample > 0 && guide.Epsilon is > 0f and < float.PositiveInfinity, ImagingReason.Range, guide)
                .Map(_ => Work.Draw((Guide: guide, Extent: extent), new TensorImage(extent),
                    static (scope, state, destination) => Guided(scope, state.Guide, state.Extent, destination))),
            Enhancement.Veil veil => Fault.Unless(veil.Density is >= 0f and < float.PositiveInfinity, ImagingReason.Range, veil)
                .Map(Work (_) => new Work.Kernel(Parameters.Of(new Depth_veil { density = veil.Density }).Called("imaging_depth_veil"), [veil.Distances], [])),
        };

    private static IO<Unit> Guided(CommandScope scope, Enhancement.Guided filter, PixelExtent extent, MPSImage destination) {
        uint radius = (uint)((filter.Radius - 1) / filter.Downsample + 1);
        return (from grid in IO.lift(PixelExtent.Validated((extent.Width - 1) / filter.Downsample + 1, (extent.Height - 1) / filter.Downsample + 1))
                from picture in scope.Image(filter.Picture)
                from guide in scope.Image(filter.Guide)
                from source in IO.lift(picture.Dimensions)
                from guidance in IO.lift(guide.Dimensions)
                let external = !ReferenceEquals(picture, guide)
                let light = Parameters.Of(new Guide_light { luminance = filter.Luminance, external = external.Flag })
                let texels = long.Max(Resampling.FootprintReads(source, grid), Resampling.FootprintReads(guidance, grid))
                from moments in scope.Scratch(grid, 12)
                from prepared in scope.Dispatch(light.Called("guided_moments", external ? 2L * texels : texels) with { WritesLayers = true }, moments, [picture, guide])
                from across in Averaged(grid, moments, column: false, 0f, 12)
                from fitted in Averaged(grid, across, column: true, filter.Epsilon, 8)
                from smoothed in Averaged(grid, fitted, column: false, 0f, 8)
                from finished in Averaged(grid, smoothed, column: true, 0f, 8)
                from restored in scope.Dispatch(light.Called("guided_reconstruction", 3L), destination, [guide, finished])
                select restored).Bracket();

        IO<MPSTemporaryImage> Averaged(PixelExtent grid, MPSTemporaryImage prior, bool column, float tolerance, int channels)
            => scope.Chain(grid, prior, (input, output) => scope.Dispatch(
                Kernel(new Guided_average { radius = radius, column = column.Flag, tolerance = tolerance },
                    (long)prior.FeatureChannels / 4L * (long.Min(column ? grid.Height : grid.Width, 2L * radius + 1L) / 2L + 2L)) with { WritesLayers = true, Vertical = column },
                output, [input]), channels: channels);
    }
}
