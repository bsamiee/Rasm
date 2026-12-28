using Foundation;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record PointSpreadProduct(PixelExtent Input, PixelExtent Spread, WrapMode Border)
    : GraphPass(new TensorImage(Input).Cons(Fourier.Layout(Spread).Blocks), [new(Input)]) {
    internal override long Operations => 1L << 4;

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        bool open = Border == WrapMode.Black;
        Margins reach = new((Spread.Width - 1) / 2, (Spread.Height - 1) / 2, Spread.Width / 2, Spread.Height / 2);
        (int left, int top) = open ? (reach.Right, reach.Bottom) : (reach.Left + reach.Right, reach.Top + reach.Bottom);
        (int width, int height) = (Fourier.Length(Input.Width + left), Fourier.Length(Input.Height + top));
        (int columns, int rows) = open ? (Input.Width, Input.Height) : (Input.Width + left, Input.Height + top);
        MPSGraphTensor bordered = open ? feeds[0] : graph.Pad(feeds[0], Input, reach, Border);
        MPSGraphTensor whole = graph.Unfolded(feeds.Tail, Fourier.Layout(Spread), Spread);
        (int tapColumns, int tapRows) = (int.Min(Spread.Width, width), int.Min(Spread.Height, height));
        MPSGraphTensor kept = graph.Window(whole, 0, 0, tapColumns, tapRows);
        MPSGraphTensor taps = graph.DivisionNoNaN(kept, graph.ReductionSum(whole, [1, 2], name: null), name: null);
        MPSGraphTensor light = graph.Spectrum(graph.Filled(bordered, rows, columns, height, width));
        MPSGraphTensor spread = graph.Spectrum(graph.Filled(taps, tapRows, tapColumns, height, width));
        MPSGraphTensor product = graph.Inverse(light * spread, width);
        return [graph.Window(product, left, top, Input.Width, Input.Height)];
    }
}

file sealed record SpectralNoise(PixelExtent Extent, PixelExtent Grid)
    : GraphPass([new(Grid), new(PixelExtent.Validated(Grid.Width / 2 + 1, Grid.Height).ThrowIfFail())], [new(Extent)]) {
    internal override long Operations => 1L << 4;

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor spectrum = graph.Spectrum(graph.Channel(feeds[0], 0));
        MPSGraphTensor shaped = spectrum * graph.Cast(graph.Channel(feeds[1], 0), MPSDataType.ComplexFloat32, name: null);
        MPSGraphTensor level = graph.Window(graph.Inverse(shaped, Grid.Width), 0, 0, Extent.Width, Extent.Height);
        MPSGraphTensor sorted = graph.Sort(graph.Reshape(level, [count], name: null), 0, descending: false, name: null);
        MPSGraphTensor coverage = graph.Reshape(graph.Channel(graph.Window(feeds[1], 0, 0, 1, 1), 1), [1], name: null);
        MPSGraphTensor place = graph.Maximum(graph.Minimum(graph.Scalar(1d) - coverage, graph.Scalar(1d), name: null), graph.Scalar(0d), name: null) * graph.Scalar(count - 1);
        MPSGraphTensor below = graph.Floor(place, name: null);
        MPSGraphTensor last = graph.Int(count - 1);
        MPSGraphTensor index = graph.Minimum(graph.Cast(below, MPSDataType.Int32, name: null), last, name: null);
        MPSGraphTensor lowSample = graph.Pick(sorted, index);
        MPSGraphTensor upper = graph.Pick(sorted, graph.Minimum(index + graph.Int(1), last, name: null));
        MPSGraphTensor floor = lowSample + (upper - lowSample) * (place - below);
        MPSGraphTensor span = graph.Slice(sorted, 0, count - 1, 1, name: null) - floor;
        MPSGraphTensor lifted = graph.Maximum(level - floor, graph.Scalar(0d), name: null);
        return [graph.Broadcast(graph.DivisionNoNaN(lifted, span, name: null), Targets[0].Shape, name: null)];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fourier {
    private const long SpreadWork = 64L;

    // --- [LAYOUT]

    internal static TensorImage Layout(PixelExtent spread) {
        int across = (spread.Width + TexturePool.MaximumExtent - 1) / TexturePool.MaximumExtent;
        int down = (spread.Height + TexturePool.MaximumExtent - 1) / TexturePool.MaximumExtent;
        return new TensorImage(PixelExtent.Validated((spread.Width + across - 1) / across, (spread.Height + down - 1) / down).ThrowIfFail(), 4 * across * down);
    }

    extension(TensorImage layout) {
        internal Seq<TensorImage> Blocks => toSeq(Enumerable.Repeat(layout with { Channels = 4 }, layout.Channels / 4));
    }

    // --- [CONVOLUTION]

    internal static IO<Unit> Convolved(CommandScope scope, MPSImage input, MPSImage spread, Picture.Convolved pass, MPSImage destination)
        => (from extent in input.Colored
            from blocks in spread.Colored
            let logical = pass.Spread is Picture.Generated generated ? generated.Extent : blocks
            from layers in Slices(scope, spread)
            from product in scope.Execute(new PointSpreadProduct(extent, logical, pass.Border), input.Cons(layers), [destination])
            select product).Bracket();

    internal static IO<Unit> Optical(
        CommandScope scope, (Picture.Generated Spread, PixelExtent Size, WrapMode Border) optical, MPSImage source, MPSImage destination)
        => (from spread in scope.Image(optical.Spread)
            let size = optical.Size
            let kernel = optical.Spread.Extent
            from coarse in Resampling.Bilinear(scope, source, size)
            from blurred in scope.Scratch(size)
            from convolved in scope.Execute(new PointSpreadProduct(size, kernel, optical.Border), [coarse, spread], [blurred])
            from stats in scope.Scratch(Statistics.Bounds)
            from averaged in scope.Encode(MPSImageEdgeMode.Zero, static device => new MPSImageStatisticsMeanAndVariance(device), spread, stats)
            from resolved in scope.Dispatch("spread_resolve", destination, [source, coarse, blurred, spread, stats])
            select resolved).Bracket();

    // --- [SPECTRA]

    internal static IO<Unit> Veiled(CommandScope scope, (PointSpread.Veiling Function, PixelExtent Extent) veiled, MPSImage destination)
        => Blocked(scope, veiled.Extent, destination, block => KernelPrograms.Kernel(new Eye_spread { block = block, degrees_per_pixel = (float)veiled.Function.DegreesPerPixel }))
            .Bracket();

    internal static IO<Unit> Diffracted(CommandScope scope, (PointSpread.Diffraction Function, PixelExtent Extent) diffracted, MPSImage destination)
        => Blocked(scope, diffracted.Extent, destination, block => KernelPrograms.Kernel(new Diffraction_spread {
            block = block, iris = diffracted.Function.Pupil.Parameters(), radius = (float)diffracted.Function.Airy, dispersion = diffracted.Function.SpectralSpread,
            gamut = diffracted.Function.Working.Parameters(),
        }, taps: SpreadWork)).Bracket();

    internal static IO<Unit> Speckled(CommandScope scope, (ProceduralField.Spectral Field, PixelExtent Extent) speckled, MPSImage destination)
        => (from grid in IO.lift(PixelExtent.Validated(Length(int.Max(2, speckled.Extent.Width)), Length(int.Max(2, speckled.Extent.Height))))
            from half in IO.lift(PixelExtent.Validated(grid.Width / 2 + 1, grid.Height))
            from draws in scope.Scratch(grid)
            from gains in scope.Scratch(half)
            from drawn in scope.Dispatch(ProceduralKernels.NormalDispatch(new ProceduralField.Normals(speckled.Field.Seed, None)), draws, [])
            from shaped in scope.Dispatch(
                new Spectral_gain {
                    width = grid.Width, exponent = (float)speckled.Field.Exponent, knee = 1f / (float)speckled.Field.Scale, coverage = (float)speckled.Field.Density,
                }, gains, [])
            from ranked in scope.Execute(new SpectralNoise(speckled.Extent, grid), [draws, gains], [destination])
            select ranked).Bracket();

    private static IO<Unit> Blocked(CommandScope scope, PixelExtent spread, MPSImage destination, Func<Spread_block, KernelDispatch> dispatch) {
        TensorImage layout = Layout(spread);
        int across = (spread.Width + layout.Extent.Width - 1) / layout.Extent.Width;
        return from blocks in Slices(scope, destination)
               from held in IO.lift(Fault.Unless(blocks.Count == layout.Channels / 4, MetalReason.Mismatch, (blocks.Count, layout.Channels / 4)))
               from drawn in blocks.Map(static (block, index) => (Block: block, Index: index)).MapM(placed => scope.Dispatch(
                   dispatch(new Spread_block {
                       width = spread.Width, height = spread.Height,
                       left = placed.Index % across * layout.Extent.Width, top = placed.Index / across * layout.Extent.Height,
                   }),
                   placed.Block, []))
               select unit;
    }

    internal static IO<Seq<MPSImage>> Slices(CommandScope scope, MPSImage image)
        => image.FeatureChannels is 4
            ? IO.pure(Seq(image))
            : Range(0, (int)image.FeatureChannels / 4).MapM(slice =>
                use(IO.lift(() => Optional(image.Texture.CreateTextureView(image.PixelFormat, MTLTextureType.k2D, new NSRange(0, 1), new NSRange(slice, 1)))
                    .ToFin(Fault.Of(MetalReason.Refused, (image.FeatureChannels, slice)))))
                   .Bind(scope.Wrap));

    internal static int Length(int required) => Enumerable.InfiniteSequence(int.Max(1, required), 1).First(IsSmooth);

    private static bool IsSmooth(int length)
        => length switch {
            1 => true,
            _ when int.IsEvenInteger(length) => IsSmooth(length / 2),
            _ when length % 3 is 0 => IsSmooth(length / 3),
            _ when length % 5 is 0 => IsSmooth(length / 5),
            _ => false,
        };

    // --- [TENSORS]

    extension(MPSGraph graph) {
        internal MPSGraphTensor Window(MPSGraphTensor image, int x, int y, int width, int height)
            => graph.Slice(graph.Slice(image, 1, y, height, name: null), 2, x, width, name: null);

        internal MPSGraphTensor Spectrum(MPSGraphTensor real) {
            using MPSGraphFftDescriptor descriptor = new() { Inverse = false, ScalingMode = MPSGraphFftScalingMode.None };
            return graph.RealToHermiteanFft(real, [1, 2], descriptor, name: null);
        }

        internal MPSGraphTensor Inverse(MPSGraphTensor spectrum, int width) {
            using MPSGraphFftDescriptor descriptor = new() { Inverse = true, ScalingMode = MPSGraphFftScalingMode.Size, RoundToOddHermitean = int.IsOddInteger(width) };
            return graph.HermiteanToRealFft(spectrum, [1, 2], descriptor, name: null);
        }

        internal MPSGraphTensor Filled(MPSGraphTensor image, int rows, int columns, int height, int width)
            => graph.Pad(image, MPSGraphPaddingMode.Constant, [0, 0, 0, 0], [0, height - rows, width - columns, 0], 0d, name: null);

        internal MPSGraphTensor Unfolded(Seq<MPSGraphTensor> blocks, TensorImage layout, PixelExtent spread) {
            int across = (spread.Width + layout.Extent.Width - 1) / layout.Extent.Width;
            MPSGraphTensor unfolded = graph.ConcatTensors([.. toSeq(blocks.Chunk(across)).Map(row => graph.ConcatTensors(row, 2, name: null))], 1, name: null);
            return graph.Window(unfolded, 0, 0, spread.Width, spread.Height);
        }
    }
}
