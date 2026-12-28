using System.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Defocus {
    private const double CoarseFootprint = 5d;

    internal static IO<Unit> Gather(Target target, ImageFilter.BokehGather gather)
        => (from support in IO.lift(gather.Taps)
            let aperture = new Defocus_gather {
                pupil = new Lens_pupil { iris = gather.Shape.Iris.Parameters(), axial_color = (float)gather.Shape.Fringe, barrel = gather.Shape.CatEye, swirl = gather.Shape.Swirl },
                limit = (float)gather.Cap, channel_scale = gather.ChannelScale.IfNone(Vector4.One), highlights = gather.Shape.Highlights, border = gather.Border.Code,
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
        int level = (int)double.Ceiling(double.Log2(1d + double.Min(InternalMetalTypes.defocus_reach_limit, aperture.limit * Reach(aperture))));
        return (from nearest in Resampling.Reduced(target.Scope, radii, target.Extent, int.Min(level, int.Log2(int.Max(target.Extent.Width, target.Extent.Height))), Pyramid_reduction.least)
                from gathered in target.Scope.Dispatch(
                    KernelRecord.Of(bind => aperture with {
                        depth = depth.Map(plane => bind(plane)).IfNone(default(metal_table_texture)),
                    }).Called(foreground.IsSome ? ShaderFunction.DefocusLayers : ShaderFunction.DefocusGather),
                    target.Destination, [.. foreground.ToSeq().Map(Some), target.Source, radii, nearest])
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
                            new KernelRecord(held.Depth.IsSome ? ShaderFunction.DefocusReduceGuided : ShaderFunction.DefocusReduce), nextColor,
                            [nextRadius, .. nextDepth.ToSeq().Map(Some), held.Color, held.Radii, .. held.Depth.ToSeq().Map(Some)])
                        select (Color: (MPSImage)nextColor, Radii: (MPSImage)nextRadius, Depth: nextDepth),
                    roundUp: false)
                from foreground in target.Scope.Scratch(pyramid[finer].Extent)
                from levels in Seq(finer, reduction).Distinct().MapM(level => GatherLevel(pyramid[level], level == reduction
                    ? aperture.limit : CoarseFootprint * target.Extent.Height / pyramid[level].Extent.Height / Reach(aperture), Some<MPSImage>(foreground).Filter(_ => level == finer)))
                from resolved in target.Dispatch(KernelRecord.Of(scale).Called(ShaderFunction.DefocusResolve), [target.Source, radii, levels[0], levels[^1], foreground])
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
           from sized in target.Scope.Dispatch(new KernelRecord(ShaderFunction.DefocusMagnitude), magnitude, [radius])
           from spread in Filtering.Blur(target with { Source = magnitude, Destination = blurred }, sigma, sigma, WrapMode.Clamp)
           from signed in target.Scope.Dispatch(new KernelRecord(ShaderFunction.DefocusLimited), smoothed, [radius, blurred])
           select (MPSImage)smoothed;
}

internal static class Sensors {
    internal static IO<Unit> Captured(Target target, ImageFilter.Captured pass)
        => from infrared in pass.Infrared.Traverse(target.Scope.Image).As()
           from lamp in pass.Lamp.Traverse(target.Scope.Image).As()
           from exposed in target.Scope.Record(nameof(Planners.imaging_sensor_plan),
               _ => pass.Camera.Parameters(working: pass.Working, seed: pass.Frame.Parameters(),
                   origin: pass.Window.Map(static held => new metal_grid_origin { x = (uint)held.Origin.X, y = (uint)held.Origin.Y }).IfNone(default(metal_grid_origin)),
                   whole: pass.Window.Map(static held => new metal_grid_origin { x = (uint)held.Extent.Width, y = (uint)held.Extent.Height }).IfNone(default(metal_grid_origin))), target.Extent,
               ((uint)imaging_sensor_role.picture, target.Destination), [
                   ((uint)imaging_sensor_role.scene, target.Source), ((uint)imaging_sensor_role.infrared, infrared), ((uint)imaging_sensor_role.lamp, lamp),
               ])
           select exposed;
}
