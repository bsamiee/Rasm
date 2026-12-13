using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Target(CommandScope Scope, MPSImage Source, MPSImage Destination, PixelExtent Extent) {
    internal IO<MPSTemporaryImage> Scratch => Scope.Scratch(Extent);

    internal IO<Unit> Dispatch(KernelDispatch dispatch, Seq<MPSImage> inputs) => Scope.Dispatch(dispatch, Destination, inputs);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filters {
    private const float SliceSpacing = 12f / 31f;

    // --- [EXTENT]

    internal static PixelExtent Extent(ImageFilter filter, PixelExtent source)
        => filter.Switch(source,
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

    internal static IO<Unit> Encode(CommandScope scope, ImageFilter filter, MPSImage source, MPSImage destination)
        => from extent in source.Colored
           from written in destination.Colored
           from shaped in IO.lift(Fault.Unless(written == Extent(filter, extent), MetalReason.Mismatch, (written, extent)))
           from encoded in filter.Switch(new Target(scope, source, destination, extent),
               gaussian: static (target, gaussian) => Blur(target, gaussian.Sigma, gaussian.Border),
               separable: Separate,
               convolution: static (target, convolution) => Convolve(target, convolution),
               box: static (target, box) =>
                   int.IsOddInteger(box.Width) && int.IsOddInteger(box.Height)
                       ? use(() => new MPSImageBox(target.Scope.Encoder.Device, (nuint)box.Width, (nuint)box.Height) { EdgeMode = MPSImageEdgeMode.Clamp })
                           .Bind(kernel => target.Scope.Encode(kernel, target.Source, target.Destination, (long)box.Width * box.Height)).Bracket()
                       : Box(target, box.Width, box.Height),
               integral: static (target, integral) =>
                   target.Scope.Encode(
                       integral.Squares
                           ? target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Zero, static d => new MPSImageIntegralOfSquares(d))
                           : target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Zero, static d => new MPSImageIntegral(d)),
                       target.Source, target.Destination),
               laplacian: static (target, _) => target.Scope.Encode(target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Clamp, static d => new MPSImageLaplacian(d)), target.Source, target.Destination),
               dilate: static (target, dilate) =>
                   (from probe in IO.lift(Odd(dilate))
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

    private static IO<Unit> Separate(Target target, ImageFilter.Separable separable)
        => Seq((Width: separable.Row.Length, Height: 1, Taps: separable.Row), (Width: 1, Height: separable.Column.Length, Taps: separable.Column))
            .Filter(static pass => pass.Taps is not [1d])
            .Map(pass => new ImageFilter.Convolution(pass.Width, pass.Height, [.. pass.Taps.Select(static tap => (float)tap)], separable.Border)) switch {
                [] => target.Scope.Copy(target.Source, target.Destination, target.Extent),
                [var only] => Convolve(target, only),
                [var across, var down, ..] => (
                    from row in target.Scope.Scratch(target.Extent, (int)target.Source.FeatureChannels)
                    from swept in Convolve(target with { Destination = row }, across)
                    from convolved in Convolve(target with { Source = row }, down)
                    select convolved).Bracket(),
            };

    private static IO<Unit> Box(Target target, int width, int height)
        => Separate(target, new ImageFilter.Separable([.. Enumerable.Repeat(1d / width, width)], [.. Enumerable.Repeat(1d / height, height)], WrapMode.Clamp));

    private static Convolution Window(ImageFilter.Convolution kernel) => new() {
        width = (uint)kernel.Width, height = (uint)kernel.Height, origin_x = -(kernel.Width / 2), origin_y = -(kernel.Height / 2),
        across = kernel.Border.Code, down = kernel.Border.Code,
    };

    private static bool Vertical(Convolution window) => window.width is 1 && window.height > 1;

    private static bool Tiled(Convolution window) {
        (long width, long height) = Vertical(window) ? (8L, 32L) : (32L, 8L);
        return (width + window.width - 1L) * (height + window.height - 1L) <= 1024L;
    }

    private static IO<Unit> Convolve(Target target, ImageFilter.Convolution convolution)
        => Convolve(target, Window(convolution), convolution.Weights.AsMemory());

    private static IO<Unit> Convolve(Target target, Convolution window, ReadOnlyMemory<float> weights)
        => ((int)window.width, (int)window.height) switch {
            var (width, height) when width > 0 && height > 0 && (long)width * height == weights.Length => target.Scope.Dispatch(
                Parameters.Of(window).Called(Tiled(window) ? "convolution_tiled" : "convolution") with { WorkUnits = weights.Length, Vertical = Vertical(window) },
                target.Destination, [target.Source], inlineWeights: weights),
            var (width, height) => IO.fail<Unit>(Fault.Of(ImagingReason.Miscounted, (width, height, weights.Length))),
        };

    private static Fin<(int Width, int Height, float[] Values)> Odd(ImageFilter.Dilate dilation)
        => guard<Error>(dilation.Width > 0 && dilation.Height > 0 && (long)dilation.Width * dilation.Height == dilation.Probe.Length,
            () => Fault.Of(ImagingReason.Miscounted, (dilation.Width, dilation.Height, dilation.Probe.Length))).ToFin().Map(_ => {
                (int width, int height) = (dilation.Width | 1, dilation.Height | 1);
                float[] odd = GC.AllocateUninitializedArray<float>(checked(width * height));
                odd.AsSpan().Fill(float.MaxValue);
                dilation.Probe.AsSpan().AsSpan2D(dilation.Height, dilation.Width).CopyTo(odd.AsSpan().AsSpan2D(height, width)[..dilation.Height, ..dilation.Width]);
                return (width, height, odd);
            });

    // --- [RESAMPLING]

    private static IO<Unit> Resample(Target target, ImageFilter.Scale scale)
        => scale.Sampling.Switch((Target: target, scale.Extent),
            nearest: static state => Warp(state.Target, state.Extent, Sampling.Nearest),
            linear: static state => state.Target.Scope.Encode(state.Target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Clamp, static d => new MPSImageBilinearScale(d)), state.Target.Source, state.Target.Destination),
            cubic: static state => Warp(state.Target, state.Extent, Sampling.Cubic),
            lanczos: static state => state.Target.Scope.Encode(state.Target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Clamp, static d => new MPSImageLanczosScale(d)), state.Target.Source, state.Target.Destination));

    private static IO<Unit> Warp(Target target, PixelExtent extent, Sampling sampling)
        => IO.lift(ShaderCalls.Warped(new PixelPass.Warped(
                new PixelPass.Frame(),
                [new WarpSample(
                    new CoordinateMap.Planar(Matrix3x2.CreateScale(target.Extent.Point(Vector2.One) / extent.Point(Vector2.One)), sampling, (WrapMode.Clamp, WrapMode.Clamp)), Vector4.One)])))
            .Bind(dispatch => target.Dispatch(dispatch, [target.Source]));

    // --- [GLARE]

    private static IO<Unit> Bloom(Target target, ImageFilter.Bloom bloom)
        => bloom.Levels < 1
            ? target.Scope.Copy(target.Source, target.Destination, target.Extent)
            : (from levels in toSeq(Range(0, bloom.Levels)).Fold(
                   IO.pure((target.Extent, Coarse: target.Source, Levels: Seq<(PixelExtent Extent, MPSImage Image)>())),
                   (held, level) => held.Bind(state => Downsample(target.Scope, state, level)))
               from merged in toSeq(Range(0, bloom.Levels)).Fold(
                   IO.pure(levels.Coarse),
                   (held, step) => held.Bind(coarse => Merge(target, levels.Levels, bloom.Levels - 1 - step, coarse)))
               select unit).Bracket();

    private static IO<(PixelExtent Extent, MPSImage Coarse, Seq<(PixelExtent Extent, MPSImage Image)> Levels)> Downsample(
        CommandScope scope, (PixelExtent Extent, MPSImage Coarse, Seq<(PixelExtent Extent, MPSImage Image)> Levels) state, int level)
        => from half in IO.lift(PixelExtent.Validated((state.Extent.Width + 1) / 2, (state.Extent.Height + 1) / 2))
           from coarse in scope.Scratch(half)
           from reduced in scope.Dispatch(new Bloom_downsample { weighted = (level is 0).Flag }, coarse, [state.Coarse])
           select (half, (MPSImage)coarse, state.Levels.Add((half, coarse)));

    private static IO<MPSImage> Merge(Target target, Seq<(PixelExtent Extent, MPSImage Image)> levels, int level, MPSImage coarse) {
        Bloom_merge weights = new() { fine = 1f / (levels.Count - level + 1), coarse = (float)(levels.Count - level) / (levels.Count - level + 1) };
        return level is 0
            ? target.Scope.Dispatch(weights, target.Destination, [target.Source, coarse]).Map(_ => target.Destination)
            : from finer in target.Scope.Scratch(levels[level - 1].Extent)
              from merged in target.Scope.Dispatch(weights, finer, [levels[level - 1].Image, coarse])
              select (MPSImage)finer;
    }

    private static IO<Unit> Ghosts(Target target, ImageFilter.Ghosts ghosts)
        => ghosts.Iterations < 2
            ? Clear(target)
            : (from narrow in target.Scratch
               from wide in target.Scratch
               from blurred in Blur(target with { Destination = narrow }, ghosts.Sigma, WrapMode.Clamp)
               from spread in Blur(target with { Destination = wide }, 2d * ghosts.Sigma, WrapMode.Clamp)
               from sources in target.Scratch
               from placed in target.Scope.Dispatch("ghost_sources", sources, [narrow, wide])
               from chained in toSeq(Range(1, ghosts.Iterations - 2)).Fold(
                   IO.pure(sources),
                   (held, pass) => held.Bind(prior => target.Scope.Chain(target.Extent, prior, (read, write) => target.Scope.Dispatch(new Ghost_copies { pass = pass, iterations = ghosts.Iterations, modulation = ghosts.Modulation }, write, [read]))))
               from copied in target.Scope.Dispatch(new Ghost_copies { pass = ghosts.Iterations - 1, iterations = ghosts.Iterations, modulation = ghosts.Modulation }, target.Destination, [chained])
               select copied).Bracket();

    private static IO<Unit> Clear(Target target)
        => IO.lift(() => {
            using NSAutoreleasePool pool = new();
            using MTLRenderPassDescriptor pass = MTLRenderPassDescriptor.CreateRenderPassDescriptor();
            MTLRenderPassColorAttachmentDescriptor color = pass.ColorAttachments[0];
            (color.Texture, color.LoadAction, color.StoreAction, color.ClearColor) = (target.Destination.Texture, MTLLoadAction.Clear, MTLStoreAction.Store, new MTLClearColor(0d, 0d, 0d, 0d));
            using IMTLCommandBuffer root = target.Scope.Buffer.RootCommandBuffer;
            return Optional(root.CreateRenderCommandEncoder(pass)).ToFin(Fault.Of(MetalReason.Refused, nameof(Clear))).Map(static encoder => {
                using (encoder)
                    encoder.EndEncoding();
                return unit;
            });
        });

    // --- [BOKEH]

    private static IO<Unit> Gather(Target target, ImageFilter.BokehGather gather)
        => (from radius in target.Scope.Image(gather.Radius)
            from matched in radius.Colored.Bind(extent => IO.lift(Fault.Unless(extent == target.Extent, MetalReason.Mismatch, (extent, target.Extent))))
            from radii in gather.Smoothing > 0d ? Smooth(target, radius, gather.Smoothing) : IO.pure(radius)
            from strip in IO.lift(PixelExtent.Validated(2, 1))
            from extremes in target.Scope.Scratch(strip, (int)radii.FeatureChannels)
            from bounded in target.Scope.Encode(target.Scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Zero, static d => new MPSImageStatisticsMinAndMax(d)), radii, extremes)
            from across in IO.lift(Gaussian.Taps(gather.Cap * gather.Iris.Circumradius / gather.Iris.Squeeze))
            from down in IO.lift(Gaussian.Taps(gather.Cap * gather.Iris.Circumradius))
            from gathered in target.Dispatch(
                Parameters.Of(new rasm_metal_bokeh_gather_parameters { iris = gather.Iris.Parameters, fringe = (float)gather.Fringe, cap = (float)gather.Cap }).Called(ShaderCalls.Named(gather)) with { WorkUnits = (long)across * down },
                [target.Source, radii, extremes])
            select gathered).Bracket();

    private static IO<MPSImage> Smooth(Target target, MPSImage radius, double sigma)
        => from magnitude in target.Scope.Scratch(target.Extent, 1)
           from blurred in target.Scope.Scratch(target.Extent, 1)
           from smoothed in target.Scope.Scratch(target.Extent, 1)
           from sized in target.Scope.Dispatch("bokeh_magnitude", magnitude, [radius])
           from spread in Blur(target with { Source = magnitude, Destination = blurred }, sigma, WrapMode.Clamp)
           from signed in target.Scope.Dispatch("bokeh_radii", smoothed, [radius, blurred])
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
            from logged in target.Scope.Dispatch(Statistics.Luminance(Statistics.Region(target.Extent), tone.Working) with { logarithmic = true.Flag, stored = true.Flag }, levels, [target.Source])
            from bounded in Sorting.Ranked(target.Scope, [0f, 1f], target.Extent, levels, range)
            from placed in target.Scope.Dispatch(new Tone_stops { density = 1f / SliceSpacing, slices = slices }, stops, [target.Source, levels, range])
            from splatted in target.Scope.Execute(lattice, [stops], sums.Map(static image => (MPSImage)image))
            from layered in toSeq(sums.Take(slices / 2).Index()).TraverseM(pair =>
                (from blurred in target.Scope.Scratch(lattice.Grid)
                 from spread in Blur(new Target(target.Scope, pair.Item, blurred, lattice.Grid), Spread(tone.Cell, pitch), WrapMode.Black)
                 from copied in target.Scope.Copy(blurred, slabs, new Rectangle(0, 0, lattice.Grid.Width, lattice.Grid.Height), Point.Empty, pair.Index)
                 select copied).Bracket()).As()
            from surrounded in Blur(new Target(target.Scope, sums[slices / 2], cells, lattice.Grid), Spread(tone.Surround, pitch), WrapMode.Black)
            from graded in target.Dispatch(
                Parameters.Of(new Local_tone_parameters { highlights = tone.Highlights, shadows = tone.Shadows, detail = tone.Detail, scale = 1f / pitch, pivot = float.Log2(Metering.MiddleGray) }).Called(ShaderCalls.Named(tone)),
                [target.Source, stops, slabs, cells])
            select graded).Bracket();
    }

    private static double Spread(double sigma, int pitch) => double.Sqrt(double.Max((sigma * sigma) - ((double)pitch * pitch / 4d), 0d)) / pitch;

    // --- [KUWAHARA]

    private static IO<Unit> Quadrants(Target target, ImageFilter.KuwaharaQuadrants quadrants)
        => (from reach in IO.lift(Fault.Unless(quadrants.Radius is >= 0d and < int.MaxValue, ImagingReason.Range, quadrants.Radius).Map(_ => (int)quadrants.Radius))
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
                Parameters.Of(new Box_moments_parameters { reach = reach, down = 1 }).Called("box_moments") with { WorkUnits = 2L * (reach + 1L) },
                means, [rowMeans, rowSquares], additionalDestinations: [squares])
            from chosen in target.Dispatch(Parameters.Of(new Kuwahara_quadrants_parameters { reach = reach }).Called(ShaderCalls.Named(quadrants)), [means, squares])
            select chosen).Bracket();

    private static IO<Unit> Sectors(Target target, ImageFilter.KuwaharaSectors sectors) {
        EdgeOperator scharr = EdgeOperator.Scharr;
        ImageFilter.Convolution kernel = scharr.Kernels[0];
        float gain = scharr.Gain;
        float[] across = [.. kernel.Weights.Select(weight => weight * gain)];
        float[] weights = [.. across, .. Range(0, across.Length).Select(at => across[(at % kernel.Height * kernel.Width) + (at / kernel.Height)])];
        Convolution window = Window(kernel);
        return (
            from tensor in target.Scratch
            from structure in target.Scratch
            from multiplied in target.Scope.Dispatch(
                Parameters.Of(window).Called("convolution_tensor_tiled") with { WorkUnits = weights.Length }, tensor, [target.Source], inlineWeights: weights)
            from smoothed in Blur(target with { Source = tensor, Destination = structure }, sectors.Uniformity, WrapMode.Clamp)
            from side in IO.lift(Gaussian.Taps(sectors.Radius * double.Max(1d + sectors.Eccentricity, 1d / (1d + sectors.Eccentricity))))
            from filtered in target.Dispatch(
                Parameters.Of(ParameterMaps.Map(sectors)).Called(ShaderCalls.Named(sectors)) with { WorkUnits = (long)side * (side + 1) / 2 },
                [target.Source, structure])
            select filtered).Bracket();
    }

    // --- [EDGES]

    private static IO<Unit> Respond(Target target, ImageFilter.EdgeResponse edges) {
        EdgeOperator edge = edges.Operator;
        Edge_response_parameters response = new() { strongest = edge.Strongest.Flag, gain = edge.Gain };
        return edge.Kernels switch {
            [var first, ..] when first is { Width: > 0, Height: > 0 } && Window(first) is var window && Tiled(window) && edge.Kernels.All(kernel =>
                (kernel.Width, kernel.Height, kernel.Border, kernel.Weights.Length) == (first.Width, first.Height, first.Border, (long)first.Width * first.Height)) =>
                target.Scope.Dispatch(
                    Parameters.Of(new Convolution_edges { window = window, response = response, count = (uint)edge.Kernels.Count }).Called("convolution_edges_tiled") with {
                        WorkUnits = (long)first.Weights.Length * edge.Kernels.Count,
                        Vertical = Vertical(window),
                    }, target.Destination, [target.Source], inlineWeights: edge.Kernels.SelectMany(static kernel => kernel.Weights).ToArray()),
            _ => Respond(target, edge, response),
        };
    }

    private static IO<Unit> Respond(Target target, EdgeOperator edge, Edge_response_parameters response)
        => (from folded in edge.Kernels.Fold(
             IO.pure(Option<MPSTemporaryImage>.None),
             (held, kernel) => held.Bind(prior => Fold(target, kernel, edge.Strongest, prior)))
            from total in IO.lift(folded.ToFin(Fault.Of(ImagingReason.NoSamples, edge.Key)))
            from scaled in target.Dispatch(Parameters.Of(response).Called("edge_response"), [total])
            select scaled).Bracket();

    private static IO<Option<MPSTemporaryImage>> Fold(Target target, ImageFilter.Convolution kernel, bool strongest, Option<MPSTemporaryImage> prior)
        => from response in target.Scratch
           from convolved in Convolve(target with { Destination = response }, kernel)
           from total in target.Scope.Chain(target.Extent, response, (read, write) =>
               target.Scope.Dispatch(new Edge_fold { strongest = strongest.Flag, first = prior.IsNone.Flag }, write, [read, prior.IfNone(read)]))
           from freed in IO.lift(() => prior.Iter(static image => image.Free()))
           select Some(total);

    private static IO<Unit> Line(Target target, ImageFilter.Lines lines)
        => (from line in target.Scope.Image(ShaderCalls.Lit(lines.Line))
            from under in target.Scope.Image(ShaderCalls.Lit(lines.Under))
            from seeds in target.Scope.Scratch(target.Extent, 1)
            from distances in target.Scope.Scratch(target.Extent, 1)
            from marked in target.Scope.Dispatch(new Edge_seeds { threshold = lines.Threshold }, seeds, [target.Source])
            from distanceKernel in use(() => new MPSImageEuclideanDistanceTransform(target.Scope.Encoder.Device) { SearchLimitRadius = lines.Width / 2f })
            from measured in target.Scope.Encode(distanceKernel, seeds, distances)
            from drawn in target.Dispatch(Parameters.Of(ParameterMaps.Map(lines)).Called(ShaderCalls.Named(lines)), [distances, line, under])
            select drawn).Bracket();

    // --- [OUTLINES]

    private static IO<Unit> Outline(Target target, ImageFilter.Outlines outlines)
        => (from depth in target.Scope.Image(outlines.Depth)
            from drawn in outlines.Strokes.Filter(static stroke => !stroke.Sources.IsEmpty).Fold(
                IO.pure((Claims: Option<MPSTemporaryImage>.None, Layer: Option<MPSTemporaryImage>.None)),
                (held, stroke) => held.Bind(state => Draw(target, outlines, stroke, depth, state)))
            from backdrop in outlines.Paper.Match(Some: paper => Paper(target, paper), None: () => IO.pure(target.Source))
            from composited in drawn.Layer.Match(
                Some: layer => target.Dispatch(ShaderCalls.Composited(outlines.Mode.Composite(outlines.Depth, outlines.Depth, 1f, [])), [backdrop, layer]),
                None: () => target.Scope.Copy(backdrop, target.Destination, target.Extent))
            select composited).Bracket();

    private static IO<MPSImage> Paper(Target target, SignalLight paper)
        => from light in target.Scope.Image(ShaderCalls.Lit(paper))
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
        Target target, ImageFilter.Outlines outlines, ContourLine stroke, MPSImage depth, (Option<MPSTemporaryImage> Claims, Option<MPSTemporaryImage> Layer) state)
        => from found in stroke.Sources.Fold(
            IO.pure(Option<MPSTemporaryImage>.None),
            (held, source) => held.Bind(prior => target.Scope.Image(source.Guide).Bind(guide => Mark(target, outlines, source.Marks, guide, depth, prior))))
           from marks in IO.lift(found.ToFin(Fault.Of(ImagingReason.NoSamples, stroke.Sources.Count)))
           from claims in target.Scratch
           from claimed in target.Scope.Dispatch(new Outline_claim { first = state.Claims.IsNone.Flag }, claims, [marks, state.Claims.IfNone(marks)])
           from freed in IO.lift(marks.Free)
           from seeds in target.Scratch
           from seeded in target.Scope.Dispatch("outline_seeds", seeds, [claims])
           from labels in Steps(target.Extent).Fold(
               IO.pure(seeds),
               (held, step) => held.Bind(prior => target.Scope.Chain(target.Extent, prior, (read, write) => target.Scope.Dispatch(new Jump_flood { step = step }, write, [read]))))
           from light in target.Scope.Image(ShaderCalls.Lit(stroke.Color))
           from taper in stroke.Width.Taper.Traverse(near => target.Scope.Image(near.Taper)).As()
           from layer in target.Scope.Chain(target.Extent, labels, (read, write) =>
               target.Scope.Dispatch(
                   Parameters.Of(Widths(stroke, state.Layer.IsNone)).Called(ShaderCalls.Named(outlines)), write,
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
                    Parameters.Of(new Outlines_identity_parameters { first = state.First }).Called(ShaderCalls.Named(state.Outlines, ids)), state.Marked, [state.Guide, state.Depth, state.Held]),
                silhouette: static (state, silhouette) => state.Target.Scope.Dispatch(
                    Parameters.Of(new Outlines_silhouette_fused_parameters {
                        marking = new Outlines_silhouette_parameters { first = state.First, step_squared = (float)(silhouette.Step * silhouette.Step) },
                        orthographic = (silhouette.Lens is Projection.Orthographic).Flag,
                    }).Called("outlines_silhouette_fused") with { WorkUnits = 9L }, state.Marked, [state.Guide, state.Depth, state.Held]),
                crease: static (state, crease) => state.Target.Scope.Dispatch(
                    Parameters.Of(new Outlines_crease_parameters { first = state.First, cosine = (float)double.Cos(crease.Angle) }).Called(ShaderCalls.Named(state.Outlines, crease)), state.Marked,
                    [state.Guide, state.Depth, state.Held]))
            from freed in IO.lift(() => prior.Iter(static image => image.Free()))
            select Some(marked);
    }

    private static Outlines_parameters Widths(ContourLine stroke, bool first)
        => new Outlines_parameters {
            alignment = stroke.Alignment, first = first.Flag, pixels = (float)stroke.Width.Pixels, has_taper = stroke.Width.Taper.IsSome.Flag,
            near = (float)stroke.Width.Taper.Map(static taper => taper.Near).IfNone(0d), has_world = stroke.Width.World.IsSome.Flag,
        } switch {
            var parameters => stroke.Width.World.Match(Some: world => parameters with { meters = (float)world.Meters, camera = world.Camera.Parameters }, None: () => parameters),
        };

    private static Seq<int> Steps(PixelExtent extent)
        => toSeq(Range(0, 32 - int.LeadingZeroCount(int.Max(extent.Width, extent.Height) - 1))).Rev().Map(static power => 1 << power).Add(1);
}
