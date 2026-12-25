using MathNet.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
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

    internal static Fin<PixelPass> Summed(PixelPass picture, PixelExtent extent)
        => from row in PixelExtent.Validated(extent.Width, 1)
           from texel in PixelExtent.Validated(1, 1)
           select (PixelPass)new PixelPass.Kernel(KernelPrograms.Unary("image_sum", extent.Width), [new PixelPass.Kernel(KernelPrograms.Unary("image_sum", extent.Height), [picture], row)], texel);

    internal static Fin<(PixelPass Picture, PixelExtent Extent)> Halved(PixelPass picture, PixelExtent extent)
        => PixelExtent.Validated(int.Max(1, extent.Width / 2), int.Max(1, extent.Height / 2))
            .Map(size => ((PixelPass)new PixelPass.Filtered(picture, new ImageFilter.Scale(size, Sampling.Linear)), size));

    internal static long FootprintReads(PixelExtent source, PixelExtent target)
        => (long)Segments(source.Width, target.Width) * Segments(source.Height, target.Height);

    private static int Segments(int source, int target)
        => 1 + (target + source - (int)Euclid.GreatestCommonDivisor(source, target) - 1) / target;
}
