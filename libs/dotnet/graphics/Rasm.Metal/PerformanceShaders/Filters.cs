using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using CommunityToolkit.HighPerformance;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal.Encoding;
using Rasm.Metal.Graph;

namespace Rasm.Metal.PerformanceShaders;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct GhostSources;

internal readonly record struct BokehMagnitude;

internal readonly record struct BokehRadii;

internal readonly record struct StructureTensor;

internal readonly record struct OutlineSeeds;

internal sealed record Target(CommandScope Scope, MPSImage Source, MPSImage Destination, PixelExtent Extent) {
    internal IO<MPSTemporaryImage> Scratch => Scope.Scratch(Extent);

    internal IO<Unit> Dispatch(Call call, Seq<MPSImage> inputs) => Scope.Dispatch(call, Destination, inputs);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filters {
    private const float SliceSpacing = 12f / 31f;

    // --- [EXTENT]

    internal static PixelExtent Extent(ImageFilter filter, PixelExtent source) =>
        filter.Switch(source,
            gaussian: static (extent, _) => extent,
            separable: static (extent, _) => extent,
            convolution: static (extent, _) => extent,
            box: static (extent, _) => extent,
            integral: static (extent, _) => PixelExtent.Validated(extent.Width + 1, extent.Height + 1).ThrowIfFail(),
            laplacian: static (extent, _) => extent,
            dilate: static (extent, _) => extent,
            scale: static (_, scale) => scale.Extent,
            transpose: static (extent, _) => extent.Transposed,
            cumulativeSum: static (extent, _) => extent,
            rowMinimum: static (extent, _) => PixelExtent.Validated(2, extent.Height).ThrowIfFail(),
            normalScores: static (extent, _) => extent,
            bloom: static (extent, _) => extent,
            ghosts: static (extent, _) => extent,
            bokehGather: static (extent, _) => extent,
            localTone: static (extent, _) => extent,
            kuwaharaQuadrants: static (extent, _) => extent,
            kuwaharaSectors: static (extent, _) => extent,
            edgeResponse: static (extent, _) => extent,
            lines: static (extent, _) => extent,
            outlines: static (extent, _) => extent);

    // --- [ENCODING]

    internal static IO<Unit> Encode(CommandScope scope, ImageFilter filter, MPSImage source, MPSImage destination) =>
        from extent in source.Colored
        from written in destination.Colored
        from shaped in IO.lift(Fault.Unless(written == Extent(filter, extent), MetalReason.Mismatch, (written, extent)))
        from encoded in filter.Switch(new Target(scope, source, destination, extent),
            gaussian: static (target, gaussian) => Blur(target, gaussian.Sigma, gaussian.Border),
            separable: Separate,
            convolution: static (target, convolution) => Convolve(target, convolution),
            box: static (target, box) =>
                int.IsOddInteger(box.Width) && int.IsOddInteger(box.Height)
                    ? use(() => new MPSImageBox(target.Scope.Encoder.Device, (nuint)box.Width, (nuint)box.Height))
                        .Bind(kernel => Run(target, kernel, MPSImageEdgeMode.Clamp, (long)box.Width * box.Height)).Bracket()
                    : Convolve(target, new ImageFilter.Convolution(box.Width, box.Height, [.. Enumerable.Repeat(1f / (box.Width * box.Height), box.Width * box.Height)], WrapMode.Clamp)),
            integral: static (target, integral) =>
                target.Scope.Encode(
                    integral.Squares
                        ? target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Zero, static d => new MPSImageIntegralOfSquares(d))
                        : target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Zero, static d => new MPSImageIntegral(d)),
                    target.Source, target.Destination),
            laplacian: static (target, _) => target.Scope.Encode(target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Clamp, static d => new MPSImageLaplacian(d)), target.Source, target.Destination),
            dilate: static (target, dilate) =>
                (from probe in IO.lift(Odd(dilate.Width, dilate.Height, dilate.Probe.AsSpan(), float.MaxValue))
                 from kernel in use(() => new MPSImageDilate(target.Scope.Encoder.Device, (nuint)probe.Width, (nuint)probe.Height, probe.Values))
                 from dilated in target.Scope.Encode(kernel, target.Source, target.Destination, (long)probe.Width * probe.Height)
                 select dilated).Bracket(),
            scale: Resample,
            transpose: static (target, _) => target.Scope.Encode(target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Zero, static d => new MPSImageTranspose(d)), target.Source, target.Destination),
            cumulativeSum: static (target, sum) => Sorting.Accumulate(target.Scope, sum, target.Extent, target.Source, target.Destination),
            rowMinimum: static (target, _) => target.Scope.Encode(target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Zero, static d => new MPSImageReduceRowMin(d)), target.Source, target.Destination),
            normalScores: static (target, scores) => Sorting.Score(target.Scope, scores, target.Extent, target.Source, target.Destination),
            bloom: Bloom,
            ghosts: Ghosts,
            bokehGather: Gather,
            localTone: Tone,
            kuwaharaQuadrants: Quadrants,
            kuwaharaSectors: Sectors,
            edgeResponse: Respond,
            lines: Line,
            outlines: Outline)
        select encoded;

    // --- [CONVOLUTION]

    private static IO<Unit> Blur(Target target, double sigma, WrapMode border) => IO.lift(Gaussian.Kernel(sigma)).Bind(taps => Separate(target, new ImageFilter.Separable(taps, taps, border)));

    private static IO<Unit> Separate(Target target, ImageFilter.Separable separable) =>
        Seq((Width: separable.Row.Length, Height: 1, Taps: separable.Row), (Width: 1, Height: separable.Column.Length, Taps: separable.Column))
            .Filter(static pass => pass.Taps is not [1d])
            .Map(pass => new ImageFilter.Convolution(pass.Width, pass.Height, [.. pass.Taps.Select(static tap => (float)tap)], separable.Border)) switch {
                [] => target.Scope.Copy(target.Source, target.Destination, target.Extent),
                [var only] => Convolve(target, only),
                [var across, var down, ..] => (
                    from row in target.Scratch
                    from swept in Convolve(target with { Destination = row }, across)
                    from convolved in Convolve(target with { Source = row }, down)
                    select convolved).Bracket(),
            };

    private static IO<Unit> Convolve(Target target, ImageFilter.Convolution convolution) =>
        (from taps in IO.lift(Odd(convolution.Width, convolution.Height, convolution.Weights.AsSpan(), 0f))
         from kernel in use(() => Weighted(target.Scope.Encoder.Device, taps.Width, taps.Height, taps.Values))
         from convolved in Bordered(target, kernel, convolution.Border, (long)taps.Width * taps.Height)
         select convolved).Bracket();

    private static Fin<(int Width, int Height, float[] Values)> Odd(int width, int height, ReadOnlySpan<float> values, float fill) {
        if (width < 1 || height < 1 || (long)width * height != values.Length)
            return Fault.Of(ImagingReason.Miscounted, (width, height, values.Length));
        float[] odd = GC.AllocateUninitializedArray<float>((width | 1) * (height | 1));
        odd.AsSpan().Fill(fill);
        values.AsSpan2D(height, width).CopyTo(odd.AsSpan().AsSpan2D(height | 1, width | 1)[..height, ..width]);
        return (width | 1, height | 1, odd);
    }

    private static MPSImageConvolution Weighted(IMTLDevice device, int width, int height, float[] values) {
        fixed (float* weights = values)
            return Construct(device, (nuint)width, (nuint)height, (nint)weights);
    }

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    private static extern MPSImageConvolution Construct(IMTLDevice device, nuint kernelWidth, nuint kernelHeight, nint kernelWeights);

    // --- [BORDERS]

    private static IO<Unit> Bordered(Target target, MPSUnaryImageKernel kernel, WrapMode border, long taps) =>
        border.Switch((Target: target, Kernel: kernel, Taps: taps),
            black: static state => Run(state.Target, state.Kernel, MPSImageEdgeMode.Zero, state.Taps),
            clamp: static state => Run(state.Target, state.Kernel, MPSImageEdgeMode.Clamp, state.Taps),
            periodic: static state => Pad(state.Target, state.Kernel, WrapMode.Periodic, state.Taps),
            mirror: static state => Pad(state.Target, state.Kernel, WrapMode.Mirror, state.Taps));

    private static IO<Unit> Run(Target target, MPSUnaryImageKernel kernel, MPSImageEdgeMode edge, long taps) =>
        from edged in IO.lift(() => {
            kernel.EdgeMode = edge;
            return unit;
        })
        from encoded in target.Scope.Encode(kernel, target.Source, target.Destination, taps)
        select encoded;

    private static IO<Unit> Pad(Target target, MPSUnaryImageKernel kernel, WrapMode border, long taps) {
        MPSRegion window = kernel.SourceRegionForDestinationSize(new MTLSize(target.Extent.Width, target.Extent.Height, 1));
        Margins margins = new(
            int.Max(0, (int)double.Ceiling(-window.Origin.X)), int.Max(0, (int)double.Ceiling(-window.Origin.Y)),
            int.Max(0, (int)double.Ceiling(window.Origin.X + window.Size.Width - target.Extent.Width)), int.Max(0, (int)double.Ceiling(window.Origin.Y + window.Size.Height - target.Extent.Height)));
        return (
            from grown in IO.lift(PixelExtent.Validated(target.Extent.Width + margins.Left + margins.Right, target.Extent.Height + margins.Top + margins.Bottom))
            from padded in target.Scope.Scratch(grown)
            from filled in target.Scope.Execute(new Padding(target.Extent, grown, margins, border), [target.Source], [padded])
            from shifted in IO.lift(() => {
                kernel.Offset = new MPSOffset { X = margins.Left, Y = margins.Top };
                return unit;
            })
            from filtered in Run(target with { Source = padded }, kernel, MPSImageEdgeMode.Clamp, taps)
            select filtered).Bracket();
    }

    // --- [RESAMPLING]

    private static IO<Unit> Resample(Target target, ImageFilter.Scale scale) =>
        scale.Sampling.Switch((Target: target, scale.Extent),
            nearest: static state => Warp(state.Target, state.Extent, Sampling.Nearest),
            linear: static state => state.Target.Scope.Encode(state.Target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Clamp, static d => new MPSImageBilinearScale(d)), state.Target.Source, state.Target.Destination),
            cubic: static state => Warp(state.Target, state.Extent, Sampling.Cubic),
            lanczos: static state => state.Target.Scope.Encode(state.Target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Clamp, static d => new MPSImageLanczosScale(d)), state.Target.Source, state.Target.Destination));

    private static IO<Unit> Warp(Target target, PixelExtent extent, Sampling sampling) =>
        target.Dispatch(
            Calls.Warped(new PixelPass.Warped(
                new PixelPass.Frame(),
                [new WarpSample(
                    new CoordinateMap.Planar(Matrix3x2.CreateScale(target.Extent.Point(Vector2.One) / extent.Point(Vector2.One)), sampling, (WrapMode.Clamp, WrapMode.Clamp)), Vector4.One)])),
            [target.Source]);

    // --- [GLARE]

    private static IO<Unit> Bloom(Target target, ImageFilter.Bloom bloom) =>
        bloom.Levels < 1
            ? target.Scope.Copy(target.Source, target.Destination, target.Extent)
            : (from levels in toSeq(Range(0, bloom.Levels)).Fold(
                   IO.pure((target.Extent, Coarse: target.Source, Levels: Seq<(PixelExtent Extent, MPSImage Image)>())),
                   (held, level) => held.Bind(state => Downsample(target.Scope, state, level)))
               from merged in toSeq(Range(0, bloom.Levels)).Fold(
                   IO.pure(levels.Coarse),
                   (held, step) => held.Bind(coarse => Merge(target, levels.Levels, bloom.Levels - 1 - step, coarse)))
               select unit).Bracket();

    private static IO<(PixelExtent Extent, MPSImage Coarse, Seq<(PixelExtent Extent, MPSImage Image)> Levels)> Downsample(
        CommandScope scope, (PixelExtent Extent, MPSImage Coarse, Seq<(PixelExtent Extent, MPSImage Image)> Levels) state, int level) =>
        from half in IO.lift(PixelExtent.Validated((state.Extent.Width + 1) / 2, (state.Extent.Height + 1) / 2))
        from coarse in scope.Scratch(half)
        from reduced in scope.Dispatch(new BloomDownsample { Weighted = (level is 0).Flag }, coarse, [state.Coarse])
        select (half, (MPSImage)coarse, state.Levels.Add((half, coarse)));

    private static IO<MPSImage> Merge(Target target, Seq<(PixelExtent Extent, MPSImage Image)> levels, int level, MPSImage coarse) {
        BloomMerge weights = new() { Fine = 1f / (levels.Count - level + 1), Coarse = (float)(levels.Count - level) / (levels.Count - level + 1) };
        return level is 0
            ? target.Scope.Dispatch(weights, target.Destination, [target.Source, coarse]).Map(_ => target.Destination)
            : from finer in target.Scope.Scratch(levels[level - 1].Extent)
              from merged in target.Scope.Dispatch(weights, finer, [levels[level - 1].Image, coarse])
              select (MPSImage)finer;
    }

    private static IO<Unit> Ghosts(Target target, ImageFilter.Ghosts ghosts) =>
        ghosts.Iterations < 2
            ? Clear(target)
            : (from narrow in target.Scratch
               from wide in target.Scratch
               from blurred in Blur(target with { Destination = narrow }, ghosts.Sigma, WrapMode.Clamp)
               from spread in Blur(target with { Destination = wide }, 2d * ghosts.Sigma, WrapMode.Clamp)
               from sources in target.Scratch
               from placed in target.Scope.Dispatch(new GhostSources(), sources, [narrow, wide])
               from chained in toSeq(Range(1, ghosts.Iterations - 2)).Fold(
                   IO.pure(sources),
                   (held, pass) => held.Bind(prior => target.Scope.Chain(target.Extent, prior, (read, write) => target.Scope.Dispatch(new GhostCopies { Pass = pass, Iterations = ghosts.Iterations, Modulation = ghosts.Modulation }, write, [read]))))
               from copied in target.Scope.Dispatch(new GhostCopies { Pass = ghosts.Iterations - 1, Iterations = ghosts.Iterations, Modulation = ghosts.Modulation }, target.Destination, [chained])
               select copied).Bracket();

    private static IO<Unit> Clear(Target target) =>
        IO.lift(() => {
            using MTLRenderPassDescriptor pass = MTLRenderPassDescriptor.CreateRenderPassDescriptor();
            MTLRenderPassColorAttachmentDescriptor color = pass.ColorAttachments[0];
            (color.Texture, color.LoadAction, color.StoreAction, color.ClearColor) = (target.Destination.Texture, MTLLoadAction.Clear, MTLStoreAction.Store, new MTLClearColor(0d, 0d, 0d, 0d));
            using IMTLRenderCommandEncoder encoder = target.Scope.Buffer.CreateRenderCommandEncoder(pass);
            encoder.EndEncoding();
            return unit;
        });

    // --- [BOKEH]

    private static IO<Unit> Gather(Target target, ImageFilter.BokehGather gather) =>
        (from radius in target.Scope.Image(gather.Radius)
         from matched in radius.Colored.Bind(extent => IO.lift(Fault.Unless(extent == target.Extent, MetalReason.Mismatch, (extent, target.Extent))))
         from radii in gather.Smoothing > 0d ? Smooth(target, radius, gather.Smoothing) : IO.pure(radius)
         from strip in IO.lift(PixelExtent.Validated(2, 1))
         from extremes in target.Scope.Scratch(strip)
         from bounded in target.Scope.Encode(target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Zero, static d => new MPSImageStatisticsMinAndMax(d)), radii, extremes)
         from across in IO.lift(Gaussian.Taps(gather.Cap * gather.Iris.Circumradius / gather.Iris.Squeeze))
         from down in IO.lift(Gaussian.Taps(gather.Cap * gather.Iris.Circumradius))
         from gathered in target.Dispatch(
             Parameters.Of(new BokehGatherParameters { Iris = gather.Iris.Parameters, Fringe = (float)gather.Fringe, Cap = (float)gather.Cap }).Called(Calls.Named(gather)) with { Taps = (long)across * down },
             [target.Source, radii, extremes])
         select gathered).Bracket();

    private static IO<MPSImage> Smooth(Target target, MPSImage radius, double sigma) =>
        from magnitude in target.Scratch
        from blurred in target.Scratch
        from smoothed in target.Scratch
        from sized in target.Scope.Dispatch(new BokehMagnitude(), magnitude, [radius])
        from spread in Blur(target with { Source = magnitude, Destination = blurred }, sigma, WrapMode.Clamp)
        from signed in target.Scope.Dispatch(new BokehRadii(), smoothed, [radius, blurred])
        select (MPSImage)smoothed;

    // --- [LOCAL_TONE]

    private static IO<Unit> Tone(Target target, ImageFilter.LocalTone tone) {
        int pitch = (int)double.Ceiling(tone.Cell);
        int slices = 2 * ((int)float.Ceiling((float.Log2((float)Half.MaxValue) - float.Log2(FrameStatistic.Floor)) / SliceSpacing / 2f) + 1);
        return (
            from _ in IO.lift(Fault.Unless(pitch >= 1 && double.IsFinite(tone.Surround), ImagingReason.Range, (tone.Cell, tone.Surround)))
            let lattice = new ToneLattice(target.Extent, pitch, slices)
            from levels in target.Scratch
            from range in target.Scope.Scratch(Statistics.Bounds)
            from stops in target.Scratch
            from sums in lattice.Targets.TraverseM(image => target.Scope.Scratch(image.Extent)).As()
            from slabs in target.Scope.Scratch(lattice.Grid, 2 * slices)
            from cells in target.Scope.Scratch(lattice.Grid)
            from logged in target.Scope.Dispatch(Statistics.Luminance(Statistics.Region(target.Extent), tone.Working) with { Logarithmic = true.Flag, Stored = true.Flag }, levels, [target.Source])
            from bounded in Sorting.Ranked(target.Scope, [0f, 1f], target.Extent, levels, range)
            from placed in target.Scope.Dispatch(new ToneStops { Spacing = SliceSpacing, Slices = slices }, stops, [target.Source, levels, range])
            from splatted in target.Scope.Execute(lattice, [stops], sums.Map(static image => (MPSImage)image))
            from layered in toSeq(sums.Take(slices / 2).Index()).TraverseM(pair =>
                (from blurred in target.Scope.Scratch(lattice.Grid)
                 from spread in Blur(new Target(target.Scope, pair.Item, blurred, lattice.Grid), Spread(tone.Cell, pitch), WrapMode.Black)
                 from copied in target.Scope.Copy(blurred, slabs, new Rectangle(0, 0, lattice.Grid.Width, lattice.Grid.Height), Point.Empty, pair.Index)
                 select copied).Bracket()).As()
            from surrounded in Blur(new Target(target.Scope, sums[slices / 2], cells, lattice.Grid), Spread(tone.Surround, pitch), WrapMode.Black)
            from graded in target.Dispatch(
                Parameters.Of(new LocalToneParameters { Highlights = tone.Highlights, Shadows = tone.Shadows, Detail = tone.Detail, Pitch = pitch, MiddleGray = Metering.MiddleGray }).Called(Calls.Named(tone)),
                [target.Source, stops, slabs, cells])
            select graded).Bracket();
    }

    private static double Spread(double sigma, int pitch) => double.Sqrt(double.Max((sigma * sigma) - ((double)pitch * pitch / 4d), 0d)) / pitch;

    // --- [KUWAHARA]

    private static IO<Unit> Quadrants(Target target, ImageFilter.KuwaharaQuadrants quadrants) =>
        (from reach in IO.lift(Fault.Unless(quadrants.Radius is >= 0d and < int.MaxValue, ImagingReason.Range, quadrants.Radius).Map(_ => (int)quadrants.Radius))
         from squares in target.Scratch
         from squared in IO.lift(() => target.Scope.Encoder.MpsKernels.Multiply(target.Scope.Buffer, target.Source, target.Source, squares))
         from means in Box(target, reach)
         from spreads in Box(target with { Source = squares }, reach)
         from chosen in target.Dispatch(Parameters.Of(new KuwaharaQuadrantsParameters { Reach = reach }).Called(Calls.Named(quadrants)), [means, spreads])
         select chosen).Bracket();

    private static IO<MPSTemporaryImage> Box(Target target, int reach) =>
        from wide in IO.lift(PixelExtent.Validated(target.Extent.Width + reach, target.Extent.Height))
        from grown in IO.lift(PixelExtent.Validated(target.Extent.Width + reach, target.Extent.Height + reach))
        from taps in IO.lift(Odd(reach + 1, 1, [.. Enumerable.Repeat(1f / (reach + 1), reach + 1)], 0f))
        from row in target.Scope.Scratch(wide)
        from mean in target.Scope.Scratch(grown)
        from across in use(() => {
            MPSImageConvolution kernel = Weighted(target.Scope.Encoder.Device, taps.Width, 1, taps.Values);
            (kernel.EdgeMode, kernel.Offset) = (MPSImageEdgeMode.Clamp, new MPSOffset { X = (taps.Width / 2) - reach });
            return kernel;
        })
        from down in use(() => {
            MPSImageConvolution kernel = Weighted(target.Scope.Encoder.Device, 1, taps.Width, taps.Values);
            (kernel.EdgeMode, kernel.Offset) = (MPSImageEdgeMode.Clamp, new MPSOffset { Y = (taps.Width / 2) - reach });
            return kernel;
        })
        from swept in target.Scope.Encode(across, target.Source, row, taps.Width)
        from climbed in target.Scope.Encode(down, row, mean, taps.Width)
        select mean;

    private static IO<Unit> Sectors(Target target, ImageFilter.KuwaharaSectors sectors) {
        ImageFilter.Convolution across = EdgeOperator.Scharr.Kernels[0] with { Weights = [.. EdgeOperator.Scharr.Kernels[0].Weights.Select(static weight => weight * EdgeOperator.Scharr.Gain)] };
        ImageFilter.Convolution down = new(
            across.Height, across.Width, [.. Enumerable.Range(0, across.Weights.Length).Select(at => across.Weights[(at % across.Height * across.Width) + (at / across.Height)])], across.Border);
        return (
            from horizontal in target.Scratch
            from vertical in target.Scratch
            from tensor in target.Scratch
            from structure in target.Scratch
            from swept in Convolve(target with { Destination = horizontal }, across)
            from climbed in Convolve(target with { Destination = vertical }, down)
            from multiplied in target.Scope.Dispatch(new StructureTensor(), tensor, [horizontal, vertical])
            from smoothed in Blur(target with { Source = tensor, Destination = structure }, sectors.Uniformity, WrapMode.Clamp)
            from side in IO.lift(Gaussian.Taps(sectors.Radius * double.Max(1d + sectors.Eccentricity, 1d / (1d + sectors.Eccentricity))))
            from filtered in target.Dispatch(
                Parameters.Of(new KuwaharaSectorsParameters { Radius = (float)sectors.Radius, Sharpness = sectors.Sharpness, Eccentricity = sectors.Eccentricity }).Called(Calls.Named(sectors)) with {
                    Taps = (long)side * (side + 1) / 2,
                },
                [target.Source, structure])
            select filtered).Bracket();
    }

    // --- [EDGES]

    private static IO<Unit> Respond(Target target, ImageFilter.EdgeResponse edges) =>
        (from folded in edges.Operator.Kernels.Fold(
             IO.pure(Option<MPSTemporaryImage>.None),
             (held, kernel) => held.Bind(prior => Fold(target, kernel, edges.Operator.Strongest, prior)))
         from total in IO.lift(folded.ToFin(Fault.Of(ImagingReason.Empty, edges.Operator.Key)))
         from scaled in target.Dispatch(Parameters.Of(new EdgeResponseParameters { Strongest = edges.Operator.Strongest.Flag, Gain = edges.Operator.Gain }).Called(Calls.Named(edges)), [total])
         select scaled).Bracket();

    private static IO<Option<MPSTemporaryImage>> Fold(Target target, ImageFilter.Convolution kernel, bool strongest, Option<MPSTemporaryImage> prior) =>
        from response in target.Scratch
        from convolved in Convolve(target with { Destination = response }, kernel)
        from total in target.Scope.Chain(target.Extent, response, (read, write) =>
            target.Scope.Dispatch(new EdgeFold { Strongest = strongest.Flag, First = prior.IsNone.Flag }, write, [read, prior.IfNone(read)]))
        from freed in IO.lift(() => prior.Iter(static image => image.Free()))
        select Some(total);

    private static IO<Unit> Line(Target target, ImageFilter.Lines lines) =>
        (from line in target.Scope.Image(Calls.Lit(lines.Line))
         from under in target.Scope.Image(Calls.Lit(lines.Under))
         from seeds in target.Scope.Scratch(target.Extent, 1)
         from distances in target.Scope.Scratch(target.Extent, 1)
         from marked in target.Scope.Dispatch(new EdgeSeeds { Threshold = lines.Threshold }, seeds, [target.Source])
         from distanceKernel in use(() => new MPSImageEuclideanDistanceTransform(target.Scope.Encoder.Device) { SearchLimitRadius = lines.Width / 2f })
         from measured in target.Scope.Encode(distanceKernel, seeds, distances)
         from drawn in target.Dispatch(Parameters.Of(new LinesParameters { Width = lines.Width, Floor = lines.Floor }).Called(Calls.Named(lines)), [distances, line, under])
         select drawn).Bracket();

    // --- [OUTLINES]

    private static IO<Unit> Outline(Target target, ImageFilter.Outlines outlines) =>
        (from depth in target.Scope.Image(outlines.Depth)
         from drawn in outlines.Strokes.Filter(static stroke => !stroke.Sources.IsEmpty).Fold(
             IO.pure((Claims: Option<MPSTemporaryImage>.None, Layer: Option<MPSTemporaryImage>.None)),
             (held, stroke) => held.Bind(state => Draw(target, outlines, stroke, depth, state)))
         from backdrop in outlines.Paper.Match(Some: paper => Paper(target, paper), None: () => IO.pure(target.Source))
         from composited in drawn.Layer.Match(
             Some: layer => target.Dispatch(Calls.Composited(outlines.Mode.Composite(outlines.Depth, outlines.Depth, 1f, [])), [backdrop, layer]),
             None: () => target.Scope.Copy(backdrop, target.Destination, target.Extent))
         select composited).Bracket();

    private static IO<MPSImage> Paper(Target target, SignalLight paper) =>
        from light in target.Scope.Image(Calls.Lit(paper))
        from sheet in target.Scratch
        from filled in IO.lift(() => {
            using MPSImageAdd covered = new(target.Scope.Encoder.Device) {
                PrimaryScale = paper.Linear.W, SecondaryScale = 0f, PrimaryStrideInPixels = new MTLSize(0, 0, 0), SecondaryStrideInPixels = new MTLSize(0, 0, 0),
            };
            covered.EncodeToCommandBuffer(target.Scope.Buffer, light, light, sheet);
            return unit;
        })
        select (MPSImage)sheet;

    private static IO<(Option<MPSTemporaryImage> Claims, Option<MPSTemporaryImage> Layer)> Draw(
        Target target, ImageFilter.Outlines outlines, ContourLine stroke, MPSImage depth, (Option<MPSTemporaryImage> Claims, Option<MPSTemporaryImage> Layer) state) =>
        from found in stroke.Sources.Fold(
            IO.pure(Option<MPSTemporaryImage>.None),
            (held, source) => held.Bind(prior => target.Scope.Image(source.Guide).Bind(guide => Mark(target, outlines, source.Marks, guide, depth, prior))))
        from marks in IO.lift(found.ToFin(Fault.Of(ImagingReason.Empty, stroke.Sources.Count)))
        from claims in target.Scratch
        from claimed in target.Scope.Dispatch(new OutlineClaim { First = state.Claims.IsNone.Flag }, claims, [marks, state.Claims.IfNone(marks)])
        from freed in IO.lift(marks.Free)
        from seeds in target.Scratch
        from seeded in target.Scope.Dispatch(new OutlineSeeds(), seeds, [claims])
        from labels in Steps(target.Extent).Fold(
            IO.pure(seeds),
            (held, step) => held.Bind(prior => target.Scope.Chain(target.Extent, prior, (read, write) => target.Scope.Dispatch(new JumpFlood { Step = step }, write, [read]))))
        from light in target.Scope.Image(Calls.Lit(stroke.Color))
        from taper in stroke.Width.Taper.Traverse(near => target.Scope.Image(near.Taper)).As()
        from layer in target.Scope.Chain(target.Extent, labels, (read, write) =>
            target.Scope.Dispatch(
                Parameters.Of(Widths(stroke, state.Layer.IsNone)).Called(Calls.Named(outlines)), write,
                [read, claims, light, taper.IfNone(light), state.Layer.Match(Some: static held => held, None: () => light)]))
        from replaced in IO.lift(() => (state.Claims.ToSeq() + state.Layer.ToSeq()).Iter(static image => image.Free()))
        select (Some(claims), Some(layer));

    private static IO<Option<MPSTemporaryImage>> Mark(Target target, ImageFilter.Outlines outlines, ContourMarks marks, MPSImage guide, MPSImage depth, Option<MPSTemporaryImage> prior) {
        uint first = prior.IsNone.Flag;
        MPSImage held = prior.Match(Some: static image => image, None: () => depth);
        return
            from marked in target.Scratch
            from drawn in marks.Switch((Target: target, Outlines: outlines, First: first, Guide: guide, Depth: depth, Held: held, Marked: marked),
                identity: static (state, ids) => state.Target.Scope.Dispatch(
                    Parameters.Of(new OutlinesIdentityParameters { First = state.First }).Called(Calls.Named(state.Outlines, ids)), state.Marked, [state.Guide, state.Depth, state.Held]),
                silhouette: static (state, silhouette) => Silhouette(state.Target, state.Outlines, silhouette, state.First, state.Guide, state.Depth, state.Held, state.Marked),
                crease: static (state, crease) => state.Target.Scope.Dispatch(
                    Parameters.Of(new OutlinesCreaseParameters { First = state.First, Cosine = (float)double.Cos(crease.Angle) }).Called(Calls.Named(state.Outlines, crease)), state.Marked,
                    [state.Guide, state.Depth, state.Held]))
            from freed in IO.lift(() => prior.Iter(static image => image.Free()))
            select Some(marked);
    }

    private static IO<Unit> Silhouette(
        Target target, ImageFilter.Outlines outlines, ContourMarks.Silhouette silhouette, uint first, MPSImage guide, MPSImage depth, MPSImage prior, MPSImage marked) =>
        from disparity in target.Scratch
        from across in target.Scratch
        from down in target.Scratch
        from inverted in target.Scope.Dispatch(new OutlineDisparity { Orthographic = (silhouette.Lens is Projection.Orthographic).Flag }, disparity, [guide])
        from swept in Convolve(target with { Source = disparity, Destination = across }, new ImageFilter.Convolution(3, 1, [1f, -2f, 1f], WrapMode.Clamp))
        from climbed in Convolve(target with { Source = disparity, Destination = down }, new ImageFilter.Convolution(1, 3, [1f, -2f, 1f], WrapMode.Clamp))
        from drawn in target.Scope.Dispatch(
            Parameters.Of(new OutlinesSilhouetteParameters { First = first, StepSquared = (float)(silhouette.Step * silhouette.Step) }).Called(Calls.Named(outlines, silhouette)), marked,
            [disparity, depth, prior, across, down])
        from freed in IO.lift(() => Seq(disparity, across, down).Iter(static image => image.Free()))
        select freed;

    private static OutlinesParameters Widths(ContourLine stroke, bool first) =>
        new OutlinesParameters {
            Alignment = stroke.Alignment, First = first.Flag, Pixels = (float)stroke.Width.Pixels, HasTaper = stroke.Width.Taper.IsSome.Flag,
            Near = (float)stroke.Width.Taper.Map(static taper => taper.Near).IfNone(0d), HasWorld = stroke.Width.World.IsSome.Flag,
        } switch {
            var parameters => stroke.Width.World.Match(Some: world => parameters with { Meters = (float)world.Meters, Camera = world.Camera.Parameters }, None: () => parameters),
        };

    private static Seq<int> Steps(PixelExtent extent) =>
        toSeq(Range(0, 32 - int.LeadingZeroCount(int.Max(extent.Width, extent.Height) - 1))).Rev().Map(static power => 1 << power).Add(1);
}
