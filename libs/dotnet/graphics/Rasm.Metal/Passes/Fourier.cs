using System.Numerics;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record PointSpreadProduct(PixelExtent Input, PixelExtent Spread, WrapMode Border)
    : GraphPass(new TensorImage(Input).Cons(Fourier.Layout(Spread).Blocks), [new(Input)]) {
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

file sealed record PupilEnergy(int Grid)
    : GraphPass([new(PixelExtent.Validated(Grid, Grid).ThrowIfFail(), 1)], [new(PixelExtent.Validated(Grid / 2 + 1, Grid).ThrowIfFail(), 1)]) {
    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) => [graph.RealPart(graph.AbsoluteSquare(graph.Spectrum(feeds[0]), name: null), name: null)];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fourier {

    // --- [LAYOUT]

    internal static TensorImage Layout(PixelExtent spread) {
        int across = (spread.Width + TexturePool.MaximumExtent - 1) / TexturePool.MaximumExtent;
        int down = (spread.Height + TexturePool.MaximumExtent - 1) / TexturePool.MaximumExtent;
        return new TensorImage(PixelExtent.Validated((spread.Width + across - 1) / across, (spread.Height + down - 1) / down).ThrowIfFail(), 4 * across * down);
    }

    extension(TensorImage layout) {
        internal Seq<TensorImage> Blocks => toSeq(Enumerable.Repeat(layout with { Channels = 4 }, layout.Channels / 4));
    }

    private static readonly Fin<PixelTable> s_quadrature = PixelTable.Row([.. Iris.Quadrature.Select(static node => new Vector4(node, 0f, 0f, 0f))]);

    // --- [CONVOLUTION]

    internal static IO<Unit> Convolved(CommandScope scope, MPSImage input, MPSImage spread, PixelPass.Convolved pass, MPSImage destination)
        => (from extent in input.Colored
            from blocks in spread.Colored
            let logical = pass.Spread is PixelPass.Generated generated ? generated.Extent : blocks
            from layers in Slices(scope, spread)
            from product in scope.Execute(new PointSpreadProduct(extent, logical, pass.Border), input.Cons(layers), [destination])
            select product).Bracket();

    internal static IO<Unit> Optical(
        CommandScope scope, (PixelPass.Generated Spread, PixelExtent Size, WrapMode Border) optical, MPSImage source, MPSImage destination)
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
        => Blocked(
            scope, veiled.Extent, destination,
            block => Parameters.Of(new Spread_veiling_parameters { degrees_per_pixel = (float)veiled.Function.DegreesPerPixel, block = block })
                .Called(KernelPrograms.Named(typeof(ProceduralField.Spread), typeof(PointSpread.Veiling))), [])
            .Bracket();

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

    internal static IO<Unit> Diffracted(CommandScope scope, (PointSpread.Diffraction Function, PixelExtent Extent) diffracted, MPSImage destination)
        => IO.lift(StandardObserver.Matching(diffracted.Function.Working)).Bind(rows => {
            (PointSpread.Diffraction diffraction, PixelExtent extent) = (diffracted.Function, diffracted.Extent);
            Vector3 total = rows.Fold(Vector3.Zero, static (sum, row) => sum + row.Matching);
            double scale = 1.22d * diffraction.Pupil.Circumradius / diffraction.Airy;
            ImmutableArray<Vector4> lines = diffraction.SpectralSpread is 0f
                ? [new Vector4(Vector3.One, (float)scale)]
                : [.. rows.Map(row => new Vector4(row.Matching / total, (float)(scale / double.Lerp(1d, row.Wavelength / 550d, diffraction.SpectralSpread))))];
            double reach = lines.Max(static line => line.W) * (int.Max(extent.Width, extent.Height) - 1) / 2d;
            int rawSide = (2 * Length((int.Max(extent.Width, extent.Height) + 1) / 2)) switch {
                var framed when framed <= TexturePool.MaximumExtent => framed,
                _ => 2 * Length((int)double.Min(double.Ceiling(reach) + 2d, int.MaxValue / 4)),
            };
            int side = extent.ShortSide >= 256 ? int.Min(rawSide, 512) : rawSide;
            Fin<PixelTable> matching = PixelTable.Validated(lines, lines.Length);
            Parameters Lines(Spread_block block) => Parameters.Of(bind => new Diffraction_lines { block = block, matching = bind(matching) });
            return (
                from grid in IO.lift(PixelExtent.Validated(side, side))
                from half in IO.lift(PixelExtent.Validated(side / 2 + 1, side))
                from strip in IO.lift(PixelExtent.Validated(lines.Length, Layout(extent).Extent.Height))
                from row in IO.lift(PixelExtent.Validated(lines.Length, 1))
                from pupil in scope.Scratch(grid, 1)
                from energy in scope.Scratch(half, 1)
                from swept in scope.Scratch(strip, 1)
                from sums in scope.Scratch(row, 1)
                from opened in scope.Dispatch(
                    Parameters.Of(bind => new Diffraction_iris_parameters {
                        iris = diffraction.Pupil.Parameters(), rule = bind(s_quadrature),
                    }).Called(KernelPrograms.Named(diffraction, diffraction.Pupil)),
                    pupil, [])
                from transformed in scope.Execute(new PupilEnergy(side), [pupil], [energy])
                from drawn in scope.Dispatch(
                    Lines(new Spread_block { width = extent.Width, height = extent.Height }).Called(KernelPrograms.Named(default(Diffraction_lines))) with {
                        WorkUnits = (long)extent.Width * ((extent.Height + strip.Height - 1) / strip.Height),
                    },
                    swept, [energy])
                from summed in scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageReduceColumnSum(d), swept, sums)
                from spread in Blocked(scope, extent, destination, block => Lines(block).Called(KernelPrograms.Named(diffraction)) with { WorkUnits = lines.Length }, [energy, sums])
                select spread).Bracket();
        });

    private static IO<Unit> Blocked(CommandScope scope, PixelExtent spread, MPSImage destination, Func<Spread_block, KernelDispatch> dispatch, Seq<MPSImage> inputs) {
        TensorImage layout = Layout(spread);
        int across = (spread.Width + layout.Extent.Width - 1) / layout.Extent.Width;
        return from blocks in Slices(scope, destination)
               from held in IO.lift(Fault.Unless(blocks.Count == layout.Channels / 4, MetalReason.Mismatch, (blocks.Count, layout.Channels / 4)))
               from drawn in blocks.Map(static (block, index) => (Block: block, Index: index)).MapM(placed => scope.Dispatch(
                   dispatch(new Spread_block {
                       width = spread.Width, height = spread.Height,
                       left = placed.Index % across * layout.Extent.Width, top = placed.Index / across * layout.Extent.Height,
                   }),
                   placed.Block, inputs))
               select unit;
    }

    private static IO<Seq<MPSImage>> Slices(CommandScope scope, MPSImage image)
        => image.FeatureChannels is 4
            ? IO.pure(Seq(image))
            : toSeq(Range(0, (int)image.FeatureChannels / 4)).MapM(slice =>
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
