using System.Drawing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Target(CommandScope Scope, MPSImage Source, MPSImage Destination, PixelExtent Extent) {
    internal IO<MPSTemporaryImage> Scratch => Scope.Scratch(Extent);

    internal IO<Unit> Dispatch(KernelDispatch dispatch, Seq<MPSImage> inputs) => Scope.Dispatch(dispatch, Destination, inputs);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filtering {
    private const float SliceSpacing = 12f / 31f;

    private static readonly int s_slices = 2 * ((int)float.Ceiling((float.Log2((float)Half.MaxValue) - float.Log2(FrameStatistic.Floor)) / SliceSpacing / 2f) + 1);
    private static readonly ImageFilter.Correlation s_scharr = EdgeOperator.Scharr.Kernels[0];
    private static readonly Convolution s_structureWindow = Window(s_scharr);
    private static readonly float[] s_structure = [
        .. s_scharr.Weights.Select(static weight => weight * EdgeOperator.Scharr.Gain),
        .. Range(0, s_scharr.Weights.Length).Select(static at => s_scharr.Weights[at % s_scharr.Height * s_scharr.Width + at / s_scharr.Height] * EdgeOperator.Scharr.Gain),
    ];

    // --- [EXTENT]

    internal static Fin<PixelExtent> Extent(ImageFilter filter, PixelExtent source)
        => filter switch {
            ImageFilter.Crop { Region: var region } =>
                from extent in PixelExtent.Validated(region.Width, region.Height)
                from valid in Fault.Unless(region.Left >= 0 && region.Top >= 0 && region.Left <= source.Width - region.Width && region.Top <= source.Height - region.Height,
                    ImagingReason.Range, (region, source))
                select extent,
            ImageFilter.Scale scale => scale.Extent,
            ImageFilter.Transpose => source.Transposed,
            ImageFilter.RowMinimum => PixelExtent.Validated(2, source.Height),
            ImageFilter.Gaussian or ImageFilter.Separable or ImageFilter.Correlation or ImageFilter.Box or ImageFilter.Integral or ImageFilter.Laplacian
                or ImageFilter.AdaptiveSharpen or ImageFilter.Dilate or ImageFilter.CumulativeSum or ImageFilter.NormalScores or ImageFilter.Bloom or ImageFilter.Ghosts
                or ImageFilter.BokehGather or ImageFilter.LocalTone or ImageFilter.Residual
                or ImageFilter.KuwaharaQuadrants or ImageFilter.KuwaharaSectors or ImageFilter.EdgeResponse or ImageFilter.Canny or ImageFilter.Lines or ImageFilter.Outlines
                or ImageFilter.Guided => source,
        };

    // --- [ENCODING]

    internal static IO<Unit> Encode(CommandScope scope, ImageFilter filter, MPSImage source, MPSImage destination)
        => from extent in source.Colored
           from written in destination.Colored
           from expected in IO.lift(Extent(filter, extent))
           from shaped in IO.lift(Fault.Unless(written == expected, MetalReason.Mismatch, (written, expected)))
           let target = new Target(scope, source, destination, extent)
           from encoded in filter switch {
               ImageFilter.Gaussian gaussian => Blur(target, gaussian.SigmaX, gaussian.SigmaY, gaussian.Border),
               ImageFilter.Separable separable => Separate(target, separable),
               ImageFilter.Correlation correlation => Correlate(target, correlation),
               ImageFilter.Box box =>
                   int.IsOddInteger(box.Width) && int.IsOddInteger(box.Height)
                       ? IO.lift(PixelExtent.Validated(box.Width, box.Height)).Bind(window => target.Scope.Encode(
                           MPSImageEdgeMode.Clamp, d => new MPSImageBox(d, (nuint)window.Width, (nuint)window.Height), target.Source, target.Destination, window))
                       : Box(target, box.Width, box.Height),
               ImageFilter.Integral integral =>
                   integral.Squares
                       ? target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageIntegralOfSquares(d), target.Source, target.Destination)
                       : target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageIntegral(d), target.Source, target.Destination),
               ImageFilter.Laplacian => target.Scope.Encode(MPSImageEdgeMode.Clamp, static d => new MPSImageLaplacian(d), target.Source, target.Destination),
               ImageFilter.AdaptiveSharpen sharpen =>
                   IO.lift(Fault.Unless(
                       sharpen.Amount is >= 0f and < float.PositiveInfinity && sharpen.Radius is >= 0f and < float.PositiveInfinity
                           && sharpen.Onset >= 0f && sharpen.Ceiling >= sharpen.Onset && float.IsFinite(sharpen.Ceiling), ImagingReason.Range, sharpen))
                       .Bind(_ => target.Dispatch(Parameters.Of(new Adaptive_sharpen_parameters {
                           luminance = sharpen.Working.Luminance, amount = sharpen.Amount, radius = sharpen.Radius, onset = sharpen.Onset, ceiling = sharpen.Ceiling,
                       }).Called(ShaderCalls.Named(sharpen)) with { WorkUnits = 9L }, [target.Source])),
               ImageFilter.Dilate dilate =>
                   (from probe in IO.lift(Odd(dilate))
                    from kernel in use(() => new MPSImageDilate(target.Scope.Encoder.Device, (nuint)probe.Width, (nuint)probe.Height, probe.Values))
                    from dilated in target.Scope.Encode(kernel, target.Source, target.Destination, (long)probe.Width * probe.Height)
                    select dilated).Bracket(),
               ImageFilter.Crop crop => target.Scope.Copy(target.Destination, [(target.Source, crop.Region, Point.Empty)]),
               ImageFilter.Scale scale => Resample(target, scale),
               ImageFilter.Transpose => target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageTranspose(d), target.Source, target.Destination),
               ImageFilter.CumulativeSum sum => Sorting.Accumulate(target.Scope, sum, target.Extent, target.Source, target.Destination),
               ImageFilter.RowMinimum => target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageReduceRowMin(d), target.Source, target.Destination),
               ImageFilter.NormalScores scores => Sorting.Score(target.Scope, scores, target.Extent, target.Source, target.Destination),
               ImageFilter.Bloom bloom => Bloom(target, bloom),
               ImageFilter.Residual residual =>
                   from reference in target.Scope.Image(residual.Reference)
                   from estimate in target.Scope.Image(residual.Estimate)
                   from before in reference.Colored
                   from after in estimate.Colored
                   let denoised = residual.Estimate is PixelPass.Denoised
                   from fitted in IO.lift(Fault.Unless(!denoised || before == after, MetalReason.Mismatch, (before, after)))
                   from restored in target.Scope.Dispatch(denoised ? "denoise_residual" : "apply_residual",
                       target.Destination, [target.Source, reference, estimate])
                   select restored,
               ImageFilter.Ghosts ghosts => target.Scope.Image(ghosts.Wide).Bind(wide => target.Scope.Dispatch(
                   new Ghost_copies { count = ghosts.Count, first = ghosts.First, last = ghosts.Last, modulation = ghosts.Modulation, shift = ghosts.Shift },
                   target.Destination, [target.Source, wide], ghosts.Count)),
               ImageFilter.BokehGather gather => Gather(target, gather),
               ImageFilter.LocalTone tone => Tone(target, tone),
               ImageFilter.KuwaharaQuadrants quadrants => Quadrants(target, quadrants),
               ImageFilter.KuwaharaSectors sectors => Sectors(target, sectors),
               ImageFilter.EdgeResponse response => Respond(target, response),
               ImageFilter.Canny canny => CoreImageRendering.Canny(target, canny),
               ImageFilter.Lines lines => Line(target, lines),
               ImageFilter.Outlines outlines => Outline(target, outlines),
               ImageFilter.Guided guided => Guide(target, guided),
           }
           select encoded;

    // --- [CONVOLUTION]

    private static IO<Unit> Blur(Target target, double sigma, WrapMode border) => Blur(target, sigma, sigma, border);

    private static IO<Unit> Blur(Target target, double sigmaX, double sigmaY, WrapMode border) {
        int levelX = Decimation(sigmaX, target.Extent.Width, border);
        int levelY = Decimation(sigmaY, target.Extent.Height, border);
        int steps = int.Max(levelX, levelY);
        return sigmaX == sigmaY && sigmaX is >= 0.5d and <= 4d && border == WrapMode.Clamp
            ? target.Scope.Encode(MPSImageEdgeMode.Clamp, device => new MPSImageGaussianBlur(device, (float)sigmaX), target.Source, target.Destination)
            : steps is 0
            ? (from row in IO.lift(Gaussian.Kernel(sigmaX))
               from column in sigmaY == sigmaX ? IO.pure(row) : IO.lift(Gaussian.Kernel(sigmaY))
               from blurred in Separate(target, new ImageFilter.Separable(row, column, border))
               select blurred)
            : (from _ in IO.lift(Gaussian.Taps(4d * sigmaX).Bind(__ => Gaussian.Taps(4d * sigmaY)))
               let channels = (int)target.Source.FeatureChannels
               from reduced in Reduced(target, levelX, levelY)
               let coarseX = CoarseSigma(sigmaX, target.Extent.Width, reduced.Extent.Width, levelX)
               let coarseY = CoarseSigma(sigmaY, target.Extent.Height, reduced.Extent.Height, levelY)
               from row in IO.lift(Gaussian.Kernel(coarseX))
               from column in coarseY == coarseX ? IO.pure(row) : IO.lift(Gaussian.Kernel(coarseY))
               from blurred in target.Scope.Scratch(reduced.Extent, channels)
               from filtered in Separate(new Target(target.Scope, reduced.Image, blurred, reduced.Extent), new ImageFilter.Separable(row, column, border))
               from upsampled in target.Scope.Dispatch("cubic_upsample", target.Destination, [blurred])
               select upsampled).Bracket();
    }

    private static IO<(PixelExtent Extent, MPSImage Image)> Reduced(Target target, int levelX, int levelY)
        => toSeq(Range(0, int.Max(levelX, levelY))).FoldM(
            (target.Extent, Image: target.Source),
            (held, step) =>
                from next in IO.lift(PixelExtent.Validated(
                    step < levelX ? (held.Extent.Width + 1) / 2 : held.Extent.Width,
                    step < levelY ? (held.Extent.Height + 1) / 2 : held.Extent.Height))
                from coarse in target.Scope.Scratch(next, (int)target.Source.FeatureChannels)
                from scaled in target.Scope.Encode(MPSImageEdgeMode.Clamp, static d => new MPSImageBilinearScale(d), held.Image, coarse)
                select (Extent: next, Image: (MPSImage)coarse));

    private static int Decimation(double sigma, int extent, WrapMode border)
        => border == WrapMode.Clamp && sigma > 4d && extent > 64
            ? int.Clamp((int)double.Floor(double.Log2(sigma / 3d)), 1, int.Max(1, double.ILogB(extent) - 5))
            : 0;

    private static double CoarseSigma(double sigma, int full, int coarse, int levels)
        => levels is 0
            ? sigma
            : ((double)full / coarse) is var scale
                ? double.Sqrt(double.Max(sigma * sigma - (5d * scale * scale - 1d) / 12d, 0d)) / scale
                : sigma;

    private static IO<Unit> Separate(Target target, ImageFilter.Separable separable)
        => Seq((Width: separable.Row.Length, Height: 1, Taps: separable.Row), (Width: 1, Height: separable.Column.Length, Taps: separable.Column))
            .Filter(static pass => pass.Taps is not [1d])
            .Map(pass => new ImageFilter.Correlation(pass.Width, pass.Height, [.. pass.Taps.Select(static tap => (float)tap)], separable.Border)) switch {
                [] => target.Scope.Copy(target.Source, target.Destination, target.Extent),
                [var only] => Correlate(target, only),
                [var across, var down, ..] => (
                    from row in target.Scope.Scratch(target.Extent, (int)target.Source.FeatureChannels)
                    from swept in Correlate(target with { Destination = row }, across)
                    from correlated in Correlate(target with { Source = row }, down)
                    select correlated).Bracket(),
            };

    private static IO<Unit> Box(Target target, int width, int height)
        => Separate(target, new ImageFilter.Separable([.. Enumerable.Repeat(1d / width, width)], [.. Enumerable.Repeat(1d / height, height)], WrapMode.Clamp));

    private static Convolution Window(ImageFilter.Correlation kernel)
        => new() {
            width = (uint)kernel.Width, height = (uint)kernel.Height, origin_x = -(kernel.Width / 2), origin_y = -(kernel.Height / 2),
            across = kernel.Border.Code, down = kernel.Border.Code,
        };

    private static bool Vertical(Convolution window) => window.width is 1 && window.height > 1;

    private static bool Tiled(Convolution window)
        => (Vertical(window) ? (Width: 8L, Height: 32L) : (Width: 32L, Height: 8L)) is var (width, height) && (width + window.width - 1L) * (height + window.height - 1L) <= 1024L;

    private static IO<Unit> Correlate(Target target, ImageFilter.Correlation correlation) => Correlate(target, Window(correlation), correlation.Weights.AsMemory());

    private static IO<Unit> Correlate(Target target, Convolution window, ReadOnlyMemory<float> weights)
        => ((int)window.width, (int)window.height) switch {
            var (width, height) when width > 0 && height > 0 && (long)width * height == weights.Length => target.Scope.Dispatch(
                Parameters.Of(window).Called(Tiled(window) ? "convolution_tiled" : "convolution") with { WorkUnits = weights.Length, Vertical = Vertical(window) },
                target.Destination, [target.Source], inlineWeights: weights),
            var (width, height) => IO.fail<Unit>(Fault.Of(ImagingReason.Miscounted, (width, height, weights.Length))),
        };

    private static Fin<(int Width, int Height, float[] Values)> Odd(ImageFilter.Dilate dilation)
        => from counted in Fault.Unless(
               dilation.Width > 0 && dilation.Height > 0 && (long)dilation.Width * dilation.Height == dilation.Probe.Length,
               ImagingReason.Miscounted, (dilation.Width, dilation.Height, dilation.Probe.Length))
           let width = dilation.Width | 1
           let height = dilation.Height | 1
           select (width, height, Range(0, checked(width * height))
               .Select(at => at / width < dilation.Height && at % width < dilation.Width ? dilation.Probe[at / width * dilation.Width + at % width] : float.MaxValue).ToArray());

    // --- [RESAMPLING]

    private static IO<Unit> Resample(Target target, ImageFilter.Scale scale)
        => scale.Sampling.Switch((Target: target, scale.Extent),
            nearest: static state => Warp(state.Target, state.Extent, Sampling.Nearest),
            linear: static state => state.Target.Scope.Encode(MPSImageEdgeMode.Clamp, static d => new MPSImageBilinearScale(d), state.Target.Source, state.Target.Destination),
            cubic: static state => Warp(state.Target, state.Extent, Sampling.Cubic),
            lanczos: static state => state.Extent.Width < state.Target.Extent.Width || state.Extent.Height < state.Target.Extent.Height
                ? state.Target.Scope.Encode(MPSImageEdgeMode.Clamp, static d => new MPSImageLanczosScale(d), state.Target.Source, state.Target.Destination)
                : Warp(state.Target, state.Extent, Sampling.Lanczos));

    private static IO<Unit> Warp(Target target, PixelExtent extent, Sampling sampling)
        => IO.lift(ShaderCalls.Warped(new PixelPass.Warped(
                new PixelPass.Frame(),
                [new WarpSample(
                    new CoordinateMap.Planar(
                        Matrix3x2.CreateScale(target.Extent.Point(Vector2.One) / extent.Point(Vector2.One)), sampling, (WrapMode.Clamp, WrapMode.Clamp)),
                    Vector4.One)])))
            .Bind(dispatch => target.Dispatch(dispatch, [target.Source]));

    // --- [GLARE]

    private static IO<Unit> Bloom(Target target, ImageFilter.Bloom bloom)
        => from valid in IO.lift(Fault.Unless(bloom.Levels >= 0 && bloom.Core is >= 0f and < float.PositiveInfinity && bloom.Falloff is >= 0f and <= 8f
               && bloom.OutermostWeight is >= 0f and <= 1f && bloom.OutlierSuppressionLevels >= 0
               && float.IsFinite(bloom.Tint.X) && float.IsFinite(bloom.Tint.Y) && float.IsFinite(bloom.Tint.Z),
               ImagingReason.Range, bloom))
           let limit = (int)double.Ceiling(double.Log2(int.Max(target.Extent.Width, target.Extent.Height)))
           let count = int.Min(limit, bloom.Levels)
           from encoded in count is 0 ? target.Scope.Copy(target.Source, target.Destination, target.Extent)
               : Bloom(target, bloom, count)
           select encoded;

    private static IO<Unit> Bloom(Target target, ImageFilter.Bloom bloom, int count) {
        Seq<int> steps = toSeq(Range(0, count));
        float decay = float.Exp2(-bloom.Falloff);
        return steps.FoldM(Seq((target.Extent, Image: target.Source)), Reduce).Bind(Merge).Bracket();

        IO<Seq<(PixelExtent Extent, MPSImage Image)>> Reduce(Seq<(PixelExtent Extent, MPSImage Image)> levels, int level)
            => from half in IO.lift(PixelExtent.Validated((levels[^1].Extent.Width + 1) / 2, (levels[^1].Extent.Height + 1) / 2))
               from coarse in target.Scope.Scratch(half)
               from reduced in target.Scope.Dispatch(new Bloom_downsample { weighted = (level < bloom.OutlierSuppressionLevels).Flag }, coarse, [levels[^1].Image])
               select levels.Add((half, coarse));

        IO<Unit> Merge(Seq<(PixelExtent Extent, MPSImage Image)> pyramid) {
            return steps.Rev().FoldM((pyramid[^1].Image, Halo: 0f), Expand).Map(unit);

            IO<(MPSImage Image, float Halo)> Expand((MPSImage Image, float Halo) coarse, int level) {
                float share = level == bloom.Levels - 1 ? bloom.OutermostWeight : 1f;
                float halo = decay * (share + coarse.Halo);
                Bloom_merge blend = new() {
                    weight = halo is 0f ? 0f : halo / (halo + (level is 0 ? bloom.Core : 1f)), tint = level is 0 ? bloom.Tint : Vector3.One,
                };
                IO<MPSImage> next = level is 0 ? IO.pure(target.Destination) : target.Scope.Scratch(pyramid[level].Extent).Map<MPSImage>(static image => image);
                return next.Bind(finer => target.Scope.Dispatch(blend, finer, [pyramid[level].Image, coarse.Image]).Map(_ => (Image: finer, Halo: halo)));
            }
        }
    }

    // --- [BOKEH]

    private static IO<Unit> Gather(Target target, ImageFilter.BokehGather gather)
        => (from radius in target.Scope.Image(gather.Radius)
            from matched in radius.Colored.Bind(extent => IO.lift(Fault.Unless(extent == target.Extent, MetalReason.Mismatch, (extent, target.Extent))))
            from depth in gather.Depth.Traverse(target.Scope.Image).As()
            from radii in gather.Smoothing > 0d ? Smooth(target, radius, gather.Smoothing) : IO.pure(radius)
            let scale = gather.ChannelScale.IfNone(Vector4.One)
            from valid in IO.lift(Fault.Unless(Vector4.GreaterThanOrEqualAll(scale, Vector4.Zero) && gather.CatEye is >= 0f and <= 1f && float.IsFinite(gather.Swirl)
                && gather.Highlights is >= 0f and < float.PositiveInfinity, ImagingReason.Range, (scale, gather.CatEye, gather.Swirl, gather.Highlights)))
            let maxScale = float.Max(float.Max(scale.X, scale.Y), float.Max(scale.Z, scale.W))
            let footprint = gather.Cap * gather.Iris.Reach * maxScale
            let reduction = footprint <= 5d ? 0 : int.Min(int.Max(0, int.Log2(target.Extent.ShortSide) - 6), (int)double.Ceiling(double.Log2(footprint / 5d)))
            from gathered in reduction is 0
                ? GatherDirect(target, gather, radii, depth, scale, gather.Cap)
                : GatherPyramid(target, gather, radii, depth, scale, reduction)
            select gathered).Bracket();

    private static IO<Unit> GatherDirect(Target target, ImageFilter.BokehGather gather, MPSImage radii, Option<MPSImage> depth, Vector4 scale, double cap)
        => (from extremes in target.Scope.Scratch(Statistics.Bounds, (int)radii.FeatureChannels)
            from bounded in target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageStatisticsMinAndMax(d), radii, extremes)
            let reach = cap * (gather.Swirl is 0f ? gather.Iris.Circumradius : gather.Iris.Reach) * float.Max(float.Max(scale.X, scale.Y), float.Max(scale.Z, scale.W))
            from across in IO.lift(Gaussian.Taps(gather.Swirl is 0f ? reach / gather.Iris.Squeeze : reach))
            from down in IO.lift(Gaussian.Taps(reach))
            from gathered in target.Dispatch(
                Parameters.Of(bind => new metal_bokeh_gather_parameters {
                    iris = gather.Iris.Parameters, fringe = (float)gather.Fringe, cap = (float)cap, channel_scale = scale,
                    cat_eye = gather.CatEye, swirl = gather.Swirl, highlights = gather.Highlights, border = gather.Border.Code,
                    depth = depth.Map(plane => bind(plane)).IfNone(default(metal_table_texture)),
                }).Called(ShaderCalls.Named(gather)) with { WorkUnits = (long)across * down },
                [target.Source, radii, extremes])
            select gathered).Bracket();

    private static IO<Unit> GatherPyramid(Target target, ImageFilter.BokehGather gather, MPSImage radii, Option<MPSImage> depth, Vector4 scale, int reduction) {
        bool uniform = gather.Radius is PixelPass.Filtered {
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
                from fine in GatherLevel(pyramid[finer], finer == reduction ? gather.Cap : 5d * target.Extent.Height / pyramid[finer].Extent.Height / gather.Iris.Reach)
                from wide in finer == reduction ? IO.pure(fine) : GatherLevel(pyramid[reduction], gather.Cap)
                from resolved in target.Dispatch(Parameters.Of(scale).Called("bokeh_resolve"), [target.Source, radii, fine, wide])
                select resolved).Bracket();

        IO<MPSImage> GatherLevel((PixelExtent Extent, MPSImage Color, MPSImage Radii, Option<MPSImage> Depth) level, double limit)
            => from filtered in target.Scope.Scratch(level.Extent)
               from encoded in GatherDirect(new Target(target.Scope, level.Color, filtered, level.Extent), gather, level.Radii, level.Depth, scale,
                   double.Min(gather.Cap, limit) * level.Extent.Height / target.Extent.Height)
               select (MPSImage)filtered;
    }

    private static IO<MPSImage> Smooth(Target target, MPSImage radius, double sigma)
        => from magnitude in target.Scope.Scratch(target.Extent, 1)
           from blurred in target.Scope.Scratch(target.Extent, 1)
           from smoothed in target.Scope.Scratch(target.Extent, 1)
           from sized in target.Scope.Dispatch("bokeh_magnitude", magnitude, [radius])
           from spread in Blur(target with { Source = magnitude, Destination = blurred }, sigma, WrapMode.Clamp)
           from signed in target.Scope.Dispatch("bokeh_radii", smoothed, [radius, blurred])
           select (MPSImage)smoothed;

    // --- [LOCAL_TONE]

    private static IO<Unit> Tone(Target target, ImageFilter.LocalTone tone)
        => (from _ in IO.lift(Fault.Unless(tone.Cell is > 0d and <= int.MaxValue && double.IsFinite(tone.Surround) && tone.BaseMix is >= 0f and <= 1f,
                ImagingReason.Range, (tone.Cell, tone.Surround, tone.BaseMix)))
            let pitch = (int)double.Ceiling(tone.Cell)
            from grid in IO.lift(PixelExtent.Validated((target.Extent.Width + pitch - 1) / pitch, (target.Extent.Height + pitch - 1) / pitch))
            from levels in target.Scratch
            from range in target.Scope.Scratch(Statistics.Bounds)
            from stops in target.Scratch
            from slabs in target.Scope.Scratch(grid, 2 * s_slices)
            from scratchSlabs in target.Scope.Scratch(grid, 2 * s_slices)
            from rawCells in target.Scope.Scratch(grid)
            from cells in target.Scope.Scratch(grid)
            from logged in target.Scope.Dispatch(Statistics.Luminance(Statistics.Region(target.Extent), tone.Working) with {
                logarithmic = true.Flag,
                stored = true.Flag,
                uncovered = float.PositiveInfinity,
            }, levels, [target.Source])
            from bounded in target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageStatisticsMinAndMax(d), levels, range)
            from placed in target.Scope.Dispatch(new Tone_stops { density = 1f / SliceSpacing, slices = s_slices }, stops, [target.Source, levels, range])
            from splatted in target.Scope.Dispatch(
                Parameters.Of(new Tone_splat { pitch = pitch, slices = s_slices }).Called("tone_splat") with { Tile = Some(new MTLSize(16, 16, 1)) },
                slabs, [stops], additionalDestinations: [rawCells])
            from taps in IO.lift(Gaussian.Kernel(Spread(tone.Cell, pitch)))
            let weights = taps.Select(static tap => (float)tap).ToArray()
            let sliceThreads = new MTLSize(int.Max(32, (int)BitOperations.RoundUpToPowerOf2((uint)(s_slices / 2))), 1, 1)
            from layered in weights.Length <= 1
                ? IO.pure(unit)
                : target.Scope.Dispatch(
                    Parameters.Of(new Tone_blur { taps = (uint)weights.Length }).Called("tone_blur") with { Tile = Some(sliceThreads) },
                    scratchSlabs, [slabs], inlineWeights: weights).Bind(_ => target.Scope.Dispatch(
                        Parameters.Of(new Tone_blur { taps = (uint)weights.Length, vertical = 1u }).Called("tone_blur") with { Tile = Some(sliceThreads) },
                        slabs, [scratchSlabs], inlineWeights: weights))
            from surrounded in Blur(new Target(target.Scope, rawCells, cells, grid), Spread(tone.Surround, pitch), WrapMode.Black)
            from graded in target.Dispatch(
                Parameters.Of(new Local_tone_parameters {
                    highlights = tone.Highlights, shadows = tone.Shadows, detail = tone.Detail,
                    scale = 1f / pitch, pivot = float.Log2(Metering.MiddleGray), base_mix = tone.BaseMix,
                }).Called(ShaderCalls.Named(tone)),
                [target.Source, stops, slabs, cells])
            select graded).Bracket();

    private static double Spread(double sigma, int pitch) => double.Sqrt(double.Max(sigma * sigma - (double)pitch * pitch / 4d, 0d)) / pitch;

    // --- [KUWAHARA]

    private static IO<Unit> Quadrants(Target target, ImageFilter.KuwaharaQuadrants quadrants)
        => quadrants.Radius.Coverage.IsSome
            ? (from valid in IO.lift(Fault.Unless(
                   quadrants.Radius.Value >= 0f && quadrants.Radius.Magnitude < int.MaxValue - int.Max(target.Extent.Width, target.Extent.Height),
                   ImagingReason.Range, quadrants.Radius))
               from sums in target.Scratch
               from squares in target.Scratch
               from first in Encode(target.Scope, new ImageFilter.Integral(Squares: false), target.Source, sums)
               from second in Encode(target.Scope, new ImageFilter.Integral(Squares: true), target.Source, squares)
               from chosen in target.Dispatch(
                   Parameters.Of(bind => new Kuwahara_quadrants_varied_parameters {
                       reach = quadrants.Radius.Parameters(plane => bind(plane)), finish = Finish(quadrants.Finish),
                   }).Called("kuwahara_quadrants_varied"), [sums, squares, target.Source])
               select chosen).Bracket()
            : (from reach in IO.lift(Fault.Unless(quadrants.Radius.Value is >= 0f and < int.MaxValue, ImagingReason.Range, quadrants.Radius).Map(_ => (int)quadrants.Radius.Value))
               let width = target.Extent.Width + (long)reach
               let height = target.Extent.Height + (long)reach
               from room in IO.lift(Fault.Unless(long.Max(width, height) <= TexturePool.MaximumExtent, MetalReason.Oversize, (width, height)))
               from wide in IO.lift(PixelExtent.Validated((int)width, target.Extent.Height))
               from grown in IO.lift(PixelExtent.Validated((int)width, (int)height))
               from rowMeans in target.Scope.Temporary(wide, 1, 4)
               from rowSquares in target.Scope.Temporary(wide, 1, 4)
               from means in target.Scope.Temporary(grown, 1, 4)
               from squares in target.Scope.Temporary(grown, 1, 4)
               from rows in target.Scope.Dispatch(
                   Parameters.Of(new Box_moments_parameters { reach = reach, across = 1, square_values = 1 }).Called("box_moments") with { WorkUnits = reach + 1L },
                   rowMeans, [target.Source, target.Source], additionalDestinations: [rowSquares])
               from columns in target.Scope.Dispatch(
                   Parameters.Of(new Box_moments_parameters { reach = reach, down = 1 }).Called("box_moments") with { WorkUnits = reach + 1L },
                   means, [rowMeans, rowSquares], additionalDestinations: [squares])
               from chosen in target.Dispatch(
                   Parameters.Of(new Kuwahara_quadrants_parameters { reach = reach, finish = Finish(quadrants.Finish) }).Called(ShaderCalls.Named(quadrants)),
                   [means, squares, target.Source])
               select chosen).Bracket();

    private static IO<Unit> Sectors(Target target, ImageFilter.KuwaharaSectors sectors) {
        int levels = sectors.Radius.Coverage.IsSome ? 0 : Decimation(sectors.Radius.Magnitude / 2d, target.Extent.ShortSide, WrapMode.Clamp);
        return (from reduced in Reduced(target, levels, levels)
                let ratio = (float)reduced.Extent.ShortSide / target.Extent.ShortSide
                let radius = sectors.Radius with { Value = sectors.Radius.Value * ratio }
                from tensor in target.Scope.Scratch(reduced.Extent)
                from structure in target.Scope.Scratch(reduced.Extent)
                from multiplied in target.Scope.Dispatch(
                    Parameters.Of(s_structureWindow).Called("convolution_tensor_tiled") with { WorkUnits = s_structure.Length },
                    tensor, [reduced.Image], inlineWeights: s_structure)
                from smoothed in Blur(new Target(target.Scope, tensor, structure, reduced.Extent), sectors.Uniformity * ratio, WrapMode.Clamp)
                from side in IO.lift(Gaussian.Taps(radius.Magnitude * double.Max(1d + sectors.Eccentricity, 1d / (1d + sectors.Eccentricity))))
                from paint in target.Scope.Scratch(reduced.Extent)
                from filtered in target.Scope.Dispatch(
                    Parameters.Of(bind => new Kuwahara_sectors_parameters {
                        radius = radius.Parameters(plane => bind(plane)), sharpness = sectors.Sharpness, eccentricity = sectors.Eccentricity,
                    }).Called(ShaderCalls.Named(sectors)) with { WorkUnits = side * (side + 1L) / 2L }, paint, [reduced.Image, structure])
                from resolved in target.Dispatch(
                    Parameters.Of(new Brush_resolve_parameters {
                        finish = Finish(sectors.Finish), impasto = sectors.Impasto,
                        length = 2f * (float)sectors.Radius.Magnitude, bristle = float.Max(1f, (float)sectors.Radius.Magnitude / 4f),
                    }).Called("brush_resolve") with { WorkUnits = 19L },
                    [target.Source, paint, structure])
                select resolved).Bracket();
    }

    private static Kuwahara_finish_parameters Finish(Option<KuwaharaFinish> finish)
        => finish.Map(static settings => new Kuwahara_finish_parameters {
            hold = settings.Hold, low = settings.Band.Low, high = settings.Band.High, relief = settings.Relief, pitch = settings.Pitch,
            weave = new Canvas_weave_parameters {
                rotation = (float)double.Ieee754Remainder((double)settings.Weave.Rotation.Radians, double.Tau),
                pitch_ratio = settings.Weave.PitchRatio, raised_yarn = settings.Weave.RaisedYarn, recessed_yarn = settings.Weave.RecessedYarn,
                slub = settings.Weave.Slub, tooth = settings.Weave.Tooth, seed = settings.Weave.Seed,
            },
        }).IfNone(default(Kuwahara_finish_parameters));

    // --- [EDGES]

    private static IO<Unit> Respond(Target target, ImageFilter.EdgeResponse edges)
        => edges.Operator switch {
            { Kernels: [var first, ..] } edge when first is { Width: > 0, Height: > 0 } && Window(first) is var window && Tiled(window) && edge.Kernels.All(kernel =>
                (kernel.Width, kernel.Height, kernel.Border, kernel.Weights.Length) == (first.Width, first.Height, first.Border, (long)first.Width * first.Height)) =>
                target.Scope.Dispatch(
                    Parameters.Of(new Convolution_edges { window = window, response = Response(edge), count = (uint)edge.Kernels.Count }).Called("convolution_edges_tiled") with {
                        WorkUnits = (long)first.Weights.Length * edge.Kernels.Count,
                        Vertical = Vertical(window),
                    }, target.Destination, [target.Source], inlineWeights: edge.Kernels.SelectMany(static kernel => kernel.Weights).ToArray()),
            var edge => (
                from folded in edge.Kernels.FoldM(Option<MPSTemporaryImage>.None, (prior, kernel) => Fold(target, kernel, edge.Strongest, prior))
                from total in IO.lift(folded.ToFin(Fault.Of(ImagingReason.NoSamples, edge.Key)))
                from scaled in target.Dispatch(Parameters.Of(Response(edge)).Called("edge_response"), [total])
                select scaled).Bracket(),
        };

    private static Edge_response_parameters Response(EdgeOperator edge) => new() { strongest = edge.Strongest.Flag, gain = edge.Gain };

    private static IO<Option<MPSTemporaryImage>> Fold(Target target, ImageFilter.Correlation kernel, bool strongest, Option<MPSTemporaryImage> prior)
        => from response in target.Scratch
           from correlated in Correlate(target with { Destination = response }, kernel)
           from total in target.Scope.Chain(target.Extent, response, (read, write) =>
               target.Scope.Dispatch(new Edge_fold { strongest = strongest.Flag, first = prior.IsNone.Flag }, write, [read, prior.IfNone(read)]))
           from freed in IO.lift(() => prior.Iter(static image => image.Free()))
           select Some(total);

    private static IO<Unit> Line(Target target, ImageFilter.Lines lines)
        => (from valid in IO.lift(Fault.Unless(
                lines.Width.Value is >= 0f and < float.PositiveInfinity && float.IsFinite(lines.Width.Least) && float.IsFinite(lines.Threshold)
                    && lines.Floor is >= 0f and <= 1f && lines.WidthByStrength is >= 0f and <= 1f,
                ImagingReason.Range, (lines.Width, lines.Threshold, lines.Floor, lines.WidthByStrength)))
            from line in target.Scope.Image(ShaderCalls.Lit(lines.Line))
            from under in lines.Underlay.Match(
                Some: underlay => from image in target.Scope.Image(underlay)
                                  from extent in image.Colored
                                  from fitted in IO.lift(Fault.Unless(extent == target.Extent, MetalReason.Mismatch, (extent, target.Extent)))
                                  select image,
                None: () => target.Scope.Image(ShaderCalls.Lit(lines.Under)))
            from seeds in target.Scratch
            from marked in target.Scope.Dispatch(new Edge_seeds { threshold = lines.Threshold }, seeds, [target.Source])
            from labels in Flood(target, seeds, 0.5f * lines.Width.Magnitude + 0.5f)
            from strength in lines.Strength.Traverse(target.Scope.Image).As()
            from drawn in target.Dispatch(Parameters.Of(bind => ParameterMaps.Map(lines, lines.Width.Parameters(plane => bind(plane)))).Called(ShaderCalls.Named(lines)),
                [labels, strength.IfNone(target.Source), line, under])
            select drawn).Bracket();

    // --- [OUTLINES]

    private static IO<Unit> Guide(Target target, ImageFilter.Guided guided) {
        int scale = (target.Extent.ShortSide, guided.Diameter) switch { ( >= 512, >= 9) => 4, ( >= 256, >= 5) => 2, _ => 1 };
        return (from guide in target.Scope.Image(guided.Guide)
                from extent in guide.Colored
                from fitted in IO.lift(Fault.Unless(extent == target.Extent, MetalReason.Mismatch, (extent, target.Extent)))
                from weights in guided.Weights.Traverse(target.Scope.Image).As()
                from weightsFitted in weights.Traverse(image => image.Colored.Bind(size => IO.lift(Fault.Unless(size == target.Extent, MetalReason.Mismatch,
                    (size, target.Extent))))).As()
                from shaped in IO.lift(Fault.Unless(
                    int.IsOddInteger(guided.Diameter) && guided.Diameter > 0 && float.IsFinite(guided.Epsilon) && guided.Epsilon >= 0f && guide.FeatureChannels >= 3,
                    ImagingReason.Range, (guided.Diameter, guided.Epsilon, guide.FeatureChannels)))
                from grid in IO.lift(PixelExtent.Validated((extent.Width + scale - 1) / scale, (extent.Height + scale - 1) / scale))
                from source in Plane(target.Source, grid)
                from weight in weights.Traverse(image => Plane(image, grid)).As()
                from guidance in Scaled(guide, grid)
                from coefficients in target.Scope.Scratch(grid)
                from filter in use(() => new MPSImageGuidedFilter(target.Scope.Encoder.Device, (nuint)(guided.Diameter / scale | 1)) { Epsilon = guided.Epsilon })
                from regressed in IO.lift(() => filter.EncodeRegression(
                    target.Scope.Stream.Settled().RootCommandBuffer, source.Texture, guidance.Texture, weight.Map(static held => held.Texture).ValueUnsafe(), coefficients.Texture))
                from full in Scaled(coefficients, extent)
                from reconstructed in target.Scope.Scratch(extent, 1)
                from encoded in IO.lift(() => filter.EncodeReconstruction(target.Scope.Stream.Settled().RootCommandBuffer, guide.Texture, full.Texture, reconstructed.Texture))
                from spread in target.Scope.Dispatch("image_first_channel", target.Destination, [reconstructed])
                select spread).Bracket();

        IO<MPSImage> Plane(MPSImage image, PixelExtent grid)
            => from plane in target.Scope.Scratch(target.Extent, 1)
               from copied in target.Scope.Dispatch("image_first_channel", plane, [image])
               from scaled in Scaled(plane, grid)
               select scaled;

        IO<MPSImage> Scaled(MPSImage image, PixelExtent size)
            => scale is 1 ? IO.pure(image)
                : from scaled in target.Scope.Scratch(size, (int)image.FeatureChannels)
                  from encoded in target.Scope.Encode(MPSImageEdgeMode.Clamp, static device => new MPSImageBilinearScale(device), image, scaled)
                  select (MPSImage)scaled;
    }

    private static IO<Unit> Outline(Target target, ImageFilter.Outlines outlines)
        => (from depth in target.Scope.Image(outlines.Depth)
            from drawn in outlines.Strokes.Filter(static stroke => !stroke.Sources.IsEmpty).FoldM(
                (Claims: Option<MPSTemporaryImage>.None, Layer: Option<MPSTemporaryImage>.None),
                (state, stroke) => Draw(target, outlines, stroke, depth, state))
            from light in target.Scope.Image(ShaderCalls.Lit(outlines.Paper))
            from sheet in target.Scratch
            from filled in IO.lift(() => {
                using MPSImageAdd covered = new(target.Scope.Encoder.Device) {
                    PrimaryScale = outlines.Paper.Linear.W, SecondaryScale = 0f, PrimaryStrideInPixels = new MTLSize(0, 0, 0), SecondaryStrideInPixels = new MTLSize(0, 0, 0),
                };
                covered.EncodeToCommandBuffer(target.Scope.Stream.Settled(), light, light, sheet);
                return unit;
            })
            from composited in drawn.Layer.Match(
                Some: layer => target.Dispatch(ShaderCalls.Composited(BlendingMode.Normal.Composite(outlines.Depth, outlines.Depth, 1f, [])), [sheet, layer]),
                None: () => target.Scope.Copy(sheet, target.Destination, target.Extent))
            select composited).Bracket();

    private static IO<(Option<MPSTemporaryImage> Claims, Option<MPSTemporaryImage> Layer)> Draw(
        Target target, ImageFilter.Outlines outlines, ContourLine stroke, MPSImage depth, (Option<MPSTemporaryImage> Claims, Option<MPSTemporaryImage> Layer) state)
        => from valid in IO.lift(Fault.Unless(
               stroke.Alignment is >= -1f and <= 1f && stroke.Wobble is >= 0f and < float.PositiveInfinity && stroke.Breaks is >= 0f and <= 1f
                   && (stroke is { Wobble: 0f, Breaks: 0f } || stroke.Spacing is > 0f and < float.PositiveInfinity), ImagingReason.Range, stroke))
           from found in stroke.Sources.FoldM(
            Option<MPSTemporaryImage>.None,
            (prior, source) => target.Scope.Image(source.Guide).Bind(guide => Mark(target, outlines, source.Marks, guide, depth, prior)))
           from marks in IO.lift(found.ToFin(Fault.Of(ImagingReason.NoSamples, stroke.Sources.Count)))
           from claims in target.Scratch
           from claimed in target.Scope.Dispatch(new Outline_claim { first = state.Claims.IsNone.Flag }, claims, [marks, state.Claims.IfNone(marks)])
           from freed in IO.lift(marks.Free)
           from seeds in target.Scratch
           from seeded in target.Scope.Dispatch("outline_seeds", seeds, [claims])
           let reach = stroke.Width.Taper.IsSome
               ? float.PositiveInfinity
               : 0.5f * (1f + float.Abs(stroke.Alignment)) * stroke.Width.Pixels.Magnitude + stroke.Wobble + 1f
           from labels in Flood(target, seeds, reach)
           from light in target.Scope.Image(ShaderCalls.Lit(stroke.Color))
           from taper in stroke.Width.Taper.Traverse(near => target.Scope.Image(near.Taper)).As()
           from layer in target.Scope.Chain(target.Extent, labels, (read, write) =>
               target.Scope.Dispatch(
                   Parameters.Of(bind => stroke.Width.World.Fold(
                       new Outlines_parameters {
                           alignment = stroke.Alignment, first = state.Layer.IsNone.Flag, pixels = stroke.Width.Pixels.Parameters(plane => bind(plane)),
                           has_taper = stroke.Width.Taper.IsSome.Flag, near = (float)stroke.Width.Taper.Map(static near => near.Near).IfNone(0d),
                           has_world = stroke.Width.World.IsSome.Flag,
                           wobble = stroke.Wobble, breaks = stroke.Breaks, spacing = stroke.Spacing, seed = stroke.Seed,
                       },
                       static (parameters, world) => parameters with { meters = (float)world.Meters, camera = world.Camera.Parameters }))
                       .Called(ShaderCalls.Named(outlines)), write,
                   [read, claims, light, taper.IfNone(light), state.Layer.Match(Some: static held => held, None: () => light)]))
           from replaced in IO.lift(() => (state.Claims.ToSeq() + state.Layer.ToSeq()).Iter(static image => image.Free()))
           select (Some(claims), Some(layer));

    private static IO<Option<MPSTemporaryImage>> Mark(
        Target target, ImageFilter.Outlines outlines, ContourMarks marks, MPSImage guide, MPSImage depth, Option<MPSTemporaryImage> prior) {
        uint first = prior.IsNone.Flag;
        MPSImage held = prior.Match(Some: static image => image, None: () => depth);
        return
            from marked in target.Scratch
            from drawn in marks switch {
                ContourMarks.Identity ids => target.Scope.Dispatch(
                    Parameters.Of(new Outlines_identity_parameters { first = first }).Called(ShaderCalls.Named(outlines, ids)), marked, [guide, depth, held]),
                ContourMarks.Silhouette silhouette => target.Scope.Dispatch(
                    Parameters.Of(new Outlines_silhouette_parameters {
                        first = first, step_squared = (float)(silhouette.Step * silhouette.Step), orthographic = (silhouette.Lens is Projection.Orthographic).Flag,
                    }).Called(ShaderCalls.Named(outlines, silhouette)) with { WorkUnits = 9L }, marked, [guide, depth, held]),
                ContourMarks.Crease crease => target.Scope.Dispatch(
                    Parameters.Of(new Outlines_crease_parameters { first = first, cosine = (float)double.Cos(crease.Angle) }).Called(ShaderCalls.Named(outlines, crease)), marked,
                    [guide, depth, held]),
            }
            from freed in IO.lift(() => prior.Iter(static image => image.Free()))
            select Some(marked);
    }

    private static IO<MPSTemporaryImage> Flood(Target target, MPSTemporaryImage seeds, float reach) {
        int limit = (int)float.Min(float.Ceiling(reach), int.Max(target.Extent.Width, target.Extent.Height));
        int levels = 32 - int.LeadingZeroCount(int.Max(0, limit - 1));
        Seq<int> steps = levels is 0 ? [] : toSeq(Range(0, levels)).Rev().Map(static power => 1 << power).Add(1);
        return steps.FoldM(seeds, (prior, step) =>
            target.Scope.Chain(target.Extent, prior, (read, write) => target.Scope.Dispatch(new Jump_flood { step = step }, write, [read])));
    }
}
