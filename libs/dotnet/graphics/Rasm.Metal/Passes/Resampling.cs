using MetalPerformanceShaders;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Resampling {
    internal static IO<Seq<(PixelExtent Extent, T Image)>> Pyramid<T>(
        PixelExtent extent, T source, int across, int down, Func<T, PixelExtent, int, IO<T>> reduce, bool roundUp = true)
        => toSeq(Range(0, int.Max(across, down))).FoldM(Seq((Extent: extent, Image: source)), (levels, level) =>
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
}
