using System.Drawing;
using Foundation;
using MathNet.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Resampling {
    internal static IO<Seq<(PixelExtent Extent, T Image)>> Pyramid<T>(
        PixelExtent extent, T source, int across, int down, Func<T, PixelExtent, int, IO<T>> reduce, bool roundUp = true)
        => Range(0, int.Max(across, down)).FoldM(Seq((Extent: extent, Image: source)), (levels, level) =>
            from next in IO.lift(PixelExtent.Validated(
                Smaller(extent.Width, int.Min(across, level + 1), roundUp), Smaller(extent.Height, int.Min(down, level + 1), roundUp)))
            from sampled in reduce(levels[^1].Image, next, level)
            select levels.Add((next, sampled)));

    private static int Smaller(int length, int shifts, bool roundUp) => roundUp ? ((length - 1) >> shifts) + 1 : length >> shifts;

    internal static IO<Unit> Bilinear(CommandScope scope, MPSImage source, MPSImage destination)
        => scope.Encode(MPSImageEdgeMode.Clamp, static device => new MPSImageBilinearScale(device), source, destination);

    internal static IO<MPSImage> Bilinear(CommandScope scope, MPSImage source, PixelExtent extent)
        => (source.Width, source.Height) == ((nuint)extent.Width, (nuint)extent.Height)
            ? IO.pure(source)
            : from temporary in scope.Scratch(extent, (int)source.FeatureChannels)
              from sampled in Bilinear(scope, source, temporary)
              select (MPSImage)temporary;

    // --- [REDUCTIONS]

    internal static IO<MPSImage> Reduced(CommandScope scope, MPSImage source, PixelExtent extent, int level, Pyramid_reduction reduction) {
        const int Levels = (int)InternalMetalTypes.pyramid_tile_levels, Threads = (int)InternalMetalTypes.pyramid_tile_threads,
            Reach = (int)InternalMetalTypes.pyramid_tile_reach, Texel = (int)InternalMetalTypes.pyramid_texel_bytes;
        MTLSize tiles = Halved(Levels), upper = Halved(2 * Levels);
        Imaging_pyramid settings = new() { reduction = reduction, extent = new metal_grid_origin { x = (uint)extent.Width, y = (uint)extent.Height } };
        return level is 0 ? IO.pure(source)
            : from size in IO.lift(PixelExtent.Validated((int)Halved(level).Width, (int)Halved(level).Height))
              from coarser in scope.Scratch(size, (int)source.FeatureChannels)
              from scratch in scope.Rented((nuint)Texel * (nuint)(1 + tiles.Width * tiles.Height + upper.Width * upper.Height))
              from cleared in scope.Stream.Blit(blit => blit.FillBuffer(scratch, new NSRange(0, Texel), 0))
              from reduced in scope.Dispatch(KernelRecord.Of(settings) with {
                  Grid = KernelGrid.Groups((int)tiles.Width, (int)tiles.Height),
                  GroupBytes = Texel * (Reach * Reach + Threads * Threads + 1),
                  Buffers = [new BufferRange(scratch)],
              }, toSeq(Range(0, (int)InternalMetalTypes.pyramid_level_slots + 1)).Map(slot => slot == level ? Some<MPSImage>(coarser) : slot == (int)InternalMetalTypes.pyramid_level_slots ? Some(source) : None))
              select (MPSImage)coarser;

        MTLSize Halved(int halvings) => new(int.Max(1, extent.Width >> halvings), int.Max(1, extent.Height >> halvings), 1);
    }

    internal static Picture Summed(Picture picture, PixelExtent extent)
        => Seq((Axis: 0, Last: new Rectangle(extent.Width - 1, 0, 1, extent.Height)), (Axis: 1, Last: new Rectangle(0, extent.Height - 1, 1, 1)))
            .Fold(picture, static (held, line) => new Picture.Filtered(new Picture.Filtered(held, new ImageFilter.CumulativeSum(line.Axis, Exclusive: false)), new ImageFilter.Crop(line.Last)));

    internal static Fin<(Picture Picture, PixelExtent Extent)> Halved(Picture picture, PixelExtent extent)
        => PixelExtent.Validated(int.Max(1, extent.Width / 2), int.Max(1, extent.Height / 2))
            .Map(size => ((Picture)new Picture.Filtered(picture, new ImageFilter.Scale(size, Sampling.Linear)), size));
}
