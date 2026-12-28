using System.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Defocus {
    private const double CoarseFootprint = 5d;

    internal static IO<Unit> Gather(Target target, ImageFilter.BokehGather gather)
        => (from support in IO.lift(Bokeh.Taps(gather))
            let aperture = new Defocus_gather {
                pupil = new Lens_pupil { iris = gather.Iris.Parameters(), axial_color = (float)gather.Fringe, barrel = gather.CatEye, swirl = gather.Swirl },
                limit = (float)gather.Cap, channel_scale = gather.ChannelScale.IfNone(Vector4.One), highlights = gather.Highlights, border = gather.Border.Code,
            }
            from radius in target.Read(gather.Radius)
            from depth in gather.Depth.Traverse(target.Read).As()
            from radii in gather.Smoothing is 0d ? IO.pure(radius) : Smooth(target, radius, gather.Smoothing)
            let footprint = aperture.limit * Reach(aperture)
            let reduction = footprint <= CoarseFootprint ? 0
                : int.Min(int.Max(0, int.Log2(target.Extent.ShortSide) - 6), (int)double.Ceiling(double.Log2(footprint / CoarseFootprint)))
            from gathered in reduction is 0
                ? GatherDirect(target, aperture, radii, depth)
                : GatherPyramid(target, gather.Radius, aperture, radii, depth, reduction)
            select gathered).Bracket();

    private static float Widest(Vector4 scale) => float.Max(float.Max(scale.X, scale.Y), float.Max(scale.Z, scale.W));

    private static double Reach(Defocus_gather aperture)
        => (double)aperture.pupil.iris.circumradius * Widest(aperture.channel_scale) / float.Min(aperture.pupil.iris.squeeze, 1f);

    private static IO<Unit> GatherDirect(Target target, Defocus_gather aperture, MPSImage radii, Option<MPSImage> depth, Option<MPSImage> foreground = default) {
        float footprint = aperture.limit * Widest(aperture.channel_scale) * aperture.pupil.iris.circumradius + 0.5f;
        float stretch = 1f / aperture.pupil.iris.squeeze;
        bool turn = aperture.pupil.swirl is not 0f && aperture.pupil.iris.squeeze is not 1f;
        int level = (int)double.Ceiling(double.Log2(1d + double.Min(InternalMetalTypes.defocus_reach_limit, aperture.limit * Reach(aperture))));
        int acrossLevels = int.Min(level, int.Log2(target.Extent.Width));
        int downLevels = int.Min(level, int.Log2(target.Extent.Height));
        return (from across in IO.lift(Gaussian.Taps(footprint * (turn ? float.Max(stretch, 1f) : stretch)))
                from down in IO.lift(Gaussian.Taps(footprint * (turn ? float.Max(stretch, 1f) : 1f)))
                from nearest in Resampling.Pyramid(target.Extent, radii, acrossLevels, downLevels,
                    (finer, extent, _) =>
                        from coarser in target.Scope.Scratch(extent, 1)
                        from reduced in target.Scope.Dispatch(Parameters.NoArguments.Called("pyramid_minimum_level", taps: 9L), coarser, [finer])
                        select (MPSImage)coarser, roundUp: false)
                from gathered in target.Scope.Dispatch(
                    Parameters.Of(bind => aperture with {
                        depth = depth.Map(plane => bind(plane)).IfNone(default(metal_table_texture)),
                    }).Called(foreground.Match(Some: static _ => "defocus_layers", None: PixelKernel.DefaultEntry<Defocus_gather>)) with { WorkUnits = (long)(across - 2) * (down - 2) },
                    target.Destination, [target.Source, radii, nearest[^1].Image], additionalDestinations: foreground.ToSeq())
                select gathered).Bracket();
    }

    private static IO<Unit> GatherPyramid(
        Target target, Picture radiusPass, Defocus_gather aperture, MPSImage radii, Option<MPSImage> depth, int reduction) {
        Vector4 scale = aperture.channel_scale;
        bool uniform = radiusPass is Picture.Filtered {
            Input: Picture.Image { Source: ImageSource.Frame { Data: { Size.Width: 1, Size.Height: 1 } frame } }, Filter: ImageFilter.Scale,
        } && float.Abs(frame.Block[0]) * float.Min(float.Min(scale.X, scale.Y), float.Min(scale.Z, scale.W)) >= 2.5f * (1 << reduction);
        int finer = uniform ? reduction : int.Max(1, reduction - 1);
        return (from pyramid in Resampling.Pyramid(target.Extent, (Color: target.Source, Radii: radii, Depth: depth), reduction, reduction,
                    (held, next, _) =>
                        from nextColor in target.Scope.Scratch(next)
                        from nextRadius in target.Scope.Scratch(next, 1)
                        from nextDepth in held.Depth.Traverse(_ => target.Scope.Scratch(next, 1).Map<MPSImage>(static image => image)).As()
                        from encoded in target.Scope.Dispatch(
                            Parameters.NoArguments.Called(held.Depth.IsSome ? "defocus_reduce_guided" : "defocus_reduce"), nextColor,
                            [held.Color, held.Radii, .. held.Depth.ToSeq()], additionalDestinations: [nextRadius, .. nextDepth.ToSeq()])
                        select (Color: (MPSImage)nextColor, Radii: (MPSImage)nextRadius, Depth: nextDepth),
                    roundUp: false)
                from foreground in target.Scope.Scratch(pyramid[finer].Extent)
                from levels in Seq(finer, reduction).Distinct().MapM(level => GatherLevel(pyramid[level], level == reduction
                    ? aperture.limit : CoarseFootprint * target.Extent.Height / pyramid[level].Extent.Height / Reach(aperture), Some<MPSImage>(foreground).Filter(_ => level == finer)))
                from resolved in target.Dispatch(Parameters.Of(scale).Called("defocus_resolve"), [target.Source, radii, levels[0], levels[^1], foreground])
                select resolved).Bracket();

        IO<MPSImage> GatherLevel((PixelExtent Extent, (MPSImage Color, MPSImage Radii, Option<MPSImage> Depth) Image) level, double limit, Option<MPSImage> foreground)
            => from filtered in target.Scope.Scratch(level.Extent)
               from encoded in GatherDirect(target with { Source = level.Image.Color, Destination = filtered, Extent = level.Extent },
                   aperture with { limit = (float)(double.Min(aperture.limit, limit) * level.Extent.Height / target.Extent.Height) }, level.Image.Radii, level.Image.Depth, foreground)
               select (MPSImage)filtered;
    }

    private static IO<MPSImage> Smooth(Target target, MPSImage radius, double sigma)
        => from magnitude in target.Scope.Scratch(target.Extent, 1)
           from blurred in target.Scope.Scratch(target.Extent, 1)
           from smoothed in target.Scope.Scratch(target.Extent, 1)
           from sized in target.Scope.Dispatch("defocus_magnitude", magnitude, [radius])
           from spread in Filtering.Blur(target with { Source = magnitude, Destination = blurred }, sigma, sigma, WrapMode.Clamp)
           from signed in target.Scope.Dispatch("defocus_limited", smoothed, [radius, blurred])
           select (MPSImage)smoothed;
}
