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
        => (from aperture in IO.lift(Aperture(gather))
            from radius in target.Read(gather.Radius)
            from depth in gather.Depth.Traverse(target.Read).As()
            from radii in gather.Smoothing is 0d ? IO.pure(radius) : Smooth(target, radius, gather.Smoothing)
            let footprint = aperture.cap * Reach(aperture)
            let reduction = footprint <= CoarseFootprint ? 0
                : int.Min(int.Max(0, int.Log2(target.Extent.ShortSide) - 6), (int)double.Ceiling(double.Log2(footprint / CoarseFootprint)))
            from gathered in reduction is 0
                ? GatherDirect(target, aperture, radii, depth)
                : GatherPyramid(target, gather.Radius, aperture, radii, depth, reduction)
            select gathered).Bracket();

    private static Fin<metal_bokeh_gather_parameters> Aperture(ImageFilter.BokehGather gather) {
        Vector4 scale = gather.ChannelScale.IfNone(Vector4.One);
        return from valid in Fault.Unless(
                   Vector4.GreaterThanOrEqualAll(scale, Vector4.Zero) && Widest(scale) < float.PositiveInfinity
                   && gather.Fringe is >= -float.MaxValue and <= float.MaxValue && gather.CatEye is >= 0f and <= 1f && float.IsFinite(gather.Swirl)
                   && gather.Cap is >= 0d and <= float.MaxValue && gather.Smoothing is >= 0d and < double.PositiveInfinity
                   && gather.Highlights >= 0f && float.IsFinite(float.Exp2(gather.Highlights)),
                   ImagingReason.Range, gather)
               let aperture = new metal_bokeh_gather_parameters {
                   iris = gather.Iris.Parameters(), fringe = (float)gather.Fringe, cap = (float)gather.Cap, channel_scale = scale,
                   cat_eye = gather.CatEye, swirl = gather.Swirl, highlights = gather.Highlights, border = gather.Border.Code(),
               }
               from footprint in Gaussian.Taps(aperture.cap * Reach(aperture))
               select aperture;
    }

    private static float Widest(Vector4 scale) => float.Max(float.Max(scale.X, scale.Y), float.Max(scale.Z, scale.W));

    private static double Reach(metal_bokeh_gather_parameters aperture)
        => (double)aperture.iris.circumradius * Widest(aperture.channel_scale) / float.Min(aperture.iris.squeeze, 1f);

    private static IO<Unit> GatherDirect(Target target, metal_bokeh_gather_parameters aperture, MPSImage radii, Option<MPSImage> depth) {
        float footprint = aperture.cap * Widest(aperture.channel_scale) * aperture.iris.circumradius + 0.5f;
        float stretch = 1f / aperture.iris.squeeze;
        bool turn = aperture.swirl is not 0f && aperture.iris.squeeze is not 1f;
        return (from across in IO.lift(Gaussian.Taps(footprint * (turn ? float.Max(stretch, 1f) : stretch)))
                from down in IO.lift(Gaussian.Taps(footprint * (turn ? float.Max(stretch, 1f) : 1f)))
                from extremes in target.Scope.Scratch(Statistics.Bounds, (int)radii.FeatureChannels)
                from bounded in target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageStatisticsMinAndMax(d), radii, extremes)
                from gathered in target.Dispatch(
                    Parameters.Of(bind => aperture with {
                        depth = depth.Map(plane => bind(plane)).IfNone(default(metal_table_texture)),
                    }).Called("bokeh_gather") with { WorkUnits = (long)(across - 2) * (down - 2) },
                    [target.Source, radii, extremes])
                select gathered).Bracket();
    }

    private static IO<Unit> GatherPyramid(
        Target target, PixelPass radiusPass, metal_bokeh_gather_parameters aperture, MPSImage radii, Option<MPSImage> depth, int reduction) {
        Vector4 scale = aperture.channel_scale;
        bool uniform = radiusPass is PixelPass.Filtered {
            Input: PixelPass.Image { Source: ImageSource.Frame { Data: { Size.Width: 1, Size.Height: 1 } frame } }, Filter: ImageFilter.Scale,
        } && float.Abs(frame.Block[0]) * float.Min(float.Min(scale.X, scale.Y), float.Min(scale.Z, scale.W)) >= 2.5f * (1 << reduction);
        int finer = uniform ? reduction : int.Max(1, reduction - 1);
        return (from pyramid in toSeq(Range(0, reduction)).FoldM(
                    Seq((target.Extent, Color: target.Source, Radii: radii, Depth: depth)),
                    (levels, _) => {
                        (PixelExtent extent, MPSImage color, MPSImage radius, Option<MPSImage> guide) = levels[^1];
                        return from next in IO.lift(PixelExtent.Validated(extent.Width / 2, extent.Height / 2))
                               from nextColor in target.Scope.Scratch(next)
                               from nextRadius in target.Scope.Scratch(next, 1)
                               from nextDepth in guide.Traverse(_ => target.Scope.Scratch(next, 1).Map<MPSImage>(static image => image)).As()
                               from encoded in target.Scope.Dispatch(
                                   Parameters.NoArguments.Called(guide.IsSome ? "bokeh_reduce_guided" : "bokeh_reduce"), nextColor,
                                   [color, radius, .. guide.ToSeq()], additionalDestinations: [nextRadius, .. nextDepth.ToSeq()])
                               select levels.Add((next, nextColor, nextRadius, nextDepth));
                    })
                from levels in Seq(finer, reduction).Distinct().MapM(level => GatherLevel(pyramid[level], level == reduction
                    ? aperture.cap : CoarseFootprint * target.Extent.Height / pyramid[level].Extent.Height / Reach(aperture)))
                from resolved in target.Dispatch(Parameters.Of(scale).Called("bokeh_resolve"), [target.Source, radii, levels[0], levels[^1]])
                select resolved).Bracket();

        IO<MPSImage> GatherLevel((PixelExtent Extent, MPSImage Color, MPSImage Radii, Option<MPSImage> Depth) level, double limit)
            => from filtered in target.Scope.Scratch(level.Extent)
               from encoded in GatherDirect(new Target(target.Scope, level.Color, filtered, level.Extent),
                   aperture with { cap = (float)(double.Min(aperture.cap, limit) * level.Extent.Height / target.Extent.Height) }, level.Radii, level.Depth)
               select (MPSImage)filtered;
    }

    private static IO<MPSImage> Smooth(Target target, MPSImage radius, double sigma)
        => from magnitude in target.Scope.Scratch(target.Extent, 1)
           from blurred in target.Scope.Scratch(target.Extent, 1)
           from smoothed in target.Scope.Scratch(target.Extent, 1)
           from sized in target.Scope.Dispatch("bokeh_magnitude", magnitude, [radius])
           from spread in Filtering.Blur(target with { Source = magnitude, Destination = blurred }, sigma, sigma, WrapMode.Clamp)
           from signed in target.Scope.Dispatch("bokeh_radii", smoothed, [radius, blurred])
           select (MPSImage)smoothed;
}
