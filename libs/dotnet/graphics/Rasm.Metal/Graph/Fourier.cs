using System.Drawing;
using System.Numerics;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Encoding;
using Rasm.Metal.PerformanceShaders;

namespace Rasm.Metal.Graph;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PointSpreadProduct(PixelExtent Input, PixelExtent Spread, WrapMode Border) : GraphOperation {
    internal override Seq<TensorImage> Feeds => new TensorImage(Input, 4).Cons(Fourier.Layout(Spread).Blocks);
    internal override Seq<TensorImage> Targets => [new TensorImage(Input, 4)];

    private Margins Reach => new((Spread.Width - 1) / 2, (Spread.Height - 1) / 2, Spread.Width / 2, Spread.Height / 2);

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        (Margins reach, bool open) = (Reach, Border == WrapMode.Black);
        (int width, int height) = open
            ? (Fourier.Length(Input.Width + reach.Right), Fourier.Length(Input.Height + reach.Bottom))
            : (Fourier.Length(Input.Width + Spread.Width - 1), Fourier.Length(Input.Height + Spread.Height - 1));
        MPSGraphTensor bordered = open ? feeds[0] : graph.Pad(feeds[0], Input, reach, Border);
        (int left, int top) = open ? (reach.Right, reach.Bottom) : (Spread.Width - 1, Spread.Height - 1);
        (int columns, int rows) = open ? (Input.Width, Input.Height) : (Input.Width + Spread.Width - 1, Input.Height + Spread.Height - 1);
        MPSGraphTensor whole = graph.Unfolded(feeds.Tail, Fourier.Layout(Spread), Spread);
        MPSGraphTensor kept = graph.Slice(graph.Slice(whole, 1, 0, int.Min(Spread.Height, height), name: null), 2, 0, int.Min(Spread.Width, width), name: null);
        MPSGraphTensor taps = graph.DivisionNoNaN(kept, graph.ReductionSum(whole, [1, 2], name: null), name: null);
        MPSGraphTensor light = graph.Spectrum(graph.Filled(bordered, rows, columns, height, width));
        MPSGraphTensor spread = graph.Spectrum(graph.Filled(taps, int.Min(Spread.Height, height), int.Min(Spread.Width, width), height, width));
        MPSGraphTensor product = graph.Inverse(graph.Multiplication(light, spread, name: null), width);
        return [graph.Slice(graph.Slice(product, 1, top, Input.Height, name: null), 2, left, Input.Width, name: null)];
    }
}

internal sealed record SpectralNoise(PixelExtent Extent, PixelExtent Grid) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Grid, 4), new TensorImage(PixelExtent.Validated((Grid.Width / 2) + 1, Grid.Height).ThrowIfFail(), 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor spectrum = graph.Spectrum(graph.Channel(feeds[0], 0));
        MPSGraphTensor shaped = graph.Multiplication(spectrum, graph.Cast(graph.Channel(feeds[1], 0), MPSDataType.ComplexFloat32, name: null), name: null);
        MPSGraphTensor level = graph.Slice(graph.Slice(graph.Inverse(shaped, Grid.Width), 1, 0, Extent.Height, name: null), 2, 0, Extent.Width, name: null);
        MPSGraphTensor sorted = graph.Sort(graph.Reshape(level, [count], name: null), 0, descending: false, name: null);
        MPSGraphTensor coverage = graph.Reshape(graph.Slice(graph.Slice(graph.Slice(feeds[1], 1, 0, 1, name: null), 2, 0, 1, name: null), 3, 1, 1, name: null), [1], name: null);
        MPSGraphTensor place = graph.Multiplication(
            graph.Maximum(graph.Minimum(graph.Subtraction(graph.Scalar(1d), coverage, name: null), graph.Scalar(1d), name: null), graph.Scalar(0d), name: null), graph.Scalar(count - 1), name: null);
        MPSGraphTensor below = graph.Floor(place, name: null);
        MPSGraphTensor lower = graph.Gather(sorted, graph.Cast(below, MPSDataType.Int32, name: null), 0, 0, name: null);
        MPSGraphTensor upper = graph.Gather(
            sorted, graph.Cast(graph.Minimum(graph.Addition(below, graph.Scalar(1d), name: null), graph.Scalar(count - 1), name: null), MPSDataType.Int32, name: null), 0, 0, name: null);
        MPSGraphTensor floor = graph.Addition(lower, graph.Multiplication(graph.Subtraction(upper, lower, name: null), graph.Subtraction(place, below, name: null), name: null), name: null);
        MPSGraphTensor span = graph.Subtraction(graph.Slice(sorted, 0, count - 1, 1, name: null), floor, name: null);
        MPSGraphTensor lifted = graph.Maximum(graph.Subtraction(level, floor, name: null), graph.Scalar(0d), name: null);
        return [graph.Broadcast(graph.DivisionNoNaN(lifted, span, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record PupilEnergy(int Grid) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(PixelExtent.Validated(Grid, Grid).ThrowIfFail(), 1)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated((Grid / 2) + 1, Grid).ThrowIfFail(), 1)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) => [graph.RealPart(graph.AbsoluteSquare(graph.Spectrum(feeds[0]), name: null), name: null)];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fourier {
    private const double Reference = 550d;
    private const double FirstZero = 1.22d;

    // --- [LAYOUT]

    internal static TensorImage Layout(PixelExtent spread) =>
        ((spread.Width + Textures.MaximumExtent - 1) / Textures.MaximumExtent, (spread.Height + Textures.MaximumExtent - 1) / Textures.MaximumExtent) switch {
            var (across, down) => new TensorImage(
                PixelExtent.Validated((spread.Width + across - 1) / across, (spread.Height + down - 1) / down).ThrowIfFail(), 4 * across * down),
        };

    extension(TensorImage layout) {
        internal Seq<TensorImage> Blocks => toSeq(Enumerable.Repeat(layout with { Channels = 4 }, layout.Channels / 4));
    }

    // --- [CONVOLUTION]

    internal static IO<Unit> Convolved(CommandScope scope, MPSImage input, MPSImage spread, PixelPass.Convolved pass, MPSImage destination) =>
        (from extent in input.Colored
         from blocks in spread.Colored
         let logical = pass.Spread is PixelPass.Generated generated ? generated.Extent : blocks
         from layers in spread.FeatureChannels is 4
             ? IO.pure(Seq(spread))
             : toSeq(Range(0, (int)spread.FeatureChannels / 4)).TraverseM(slice =>
                 from view in use(IO.lift(() => Optional(spread.Texture.CreateTextureView(spread.PixelFormat, MTLTextureType.k2D, new NSRange(0, 1), new NSRange(slice, 1)))
                     .ToFin(Fault.Of(MetalReason.Refused, (spread.FeatureChannels, slice)))))
                 from layer in view.Wrap()
                 select layer).As()
         from convolved in scope.Execute(new PointSpreadProduct(extent, logical, pass.Border), input.Cons(layers), [destination])
         select convolved).Bracket();

    // --- [SPECTRA]

    internal static IO<Unit> Generated(CommandScope scope, PixelPass.Generated pass, MPSImage destination) =>
        pass.Field.Switch((Scope: scope, pass.Extent, Destination: destination),
            normals: static (_, normals) => Unsupported(normals),
            tiled: static (_, tiled) => Unsupported(tiled),
            spectral: static (state, spectral) => Speckled(state.Scope, spectral, state.Extent, state.Destination),
            distance: static (_, distance) => Unsupported(distance),
            focus: static (_, focus) => Unsupported(focus),
            spread: static (state, spread) => spread.Function.Switch((state.Scope, state.Extent, state.Destination, Spread: spread),
                veiling: static (held, veiling) => Blocked(
                    held.Scope, held.Extent, held.Destination,
                    block => Parameters.Of(new SpreadVeilingParameters { DegreesPerPixel = (float)veiling.DegreesPerPixel, Block = block }).Called(Calls.Named(held.Spread, veiling)), []),
                diffraction: static (held, diffraction) => Diffracted(held.Scope, diffraction, held.Extent, held.Destination),
                bokeh: static (held, _) => Unsupported(held.Spread)),
            surface: static (_, surface) => Unsupported(surface),
            glyphs: static (_, glyphs) => Unsupported(glyphs),
            noise: static (_, noise) => Unsupported(noise),
            stMap: static (_, stMap) => Unsupported(stMap));

    private static IO<Unit> Unsupported(ProceduralField field) => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, Calls.Named(field)));

    private static IO<Unit> Speckled(CommandScope scope, ProceduralField.Spectral spectral, PixelExtent extent, MPSImage destination) =>
        (from grid in IO.lift(PixelExtent.Validated(Length(int.Max(2, extent.Width)), Length(int.Max(2, extent.Height))))
         from half in IO.lift(PixelExtent.Validated((grid.Width / 2) + 1, grid.Height))
         from draws in scope.Scratch(grid)
         from gains in scope.Scratch(half)
         from normals in IO.lift(Calls.Generated(new ProceduralField.Normals(spectral.Seed, None)).ToFin(Fault.Of(ImagingReason.Unsupported, Calls.Named(spectral))))
         from drawn in scope.Dispatch(normals, draws, [])
         from shaped in scope.Dispatch(
             new SpectralGain { Width = grid.Width, Height = grid.Height, Exponent = (float)spectral.Exponent, Scale = (float)spectral.Scale, Coverage = (float)spectral.Density }, gains, [])
         from speckled in scope.Execute(new SpectralNoise(extent, grid), [draws, gains], [destination])
         select speckled).Bracket();

    private static IO<Unit> Diffracted(CommandScope scope, PointSpread.Diffraction diffraction, PixelExtent extent, MPSImage destination) {
        Arr<(float Wavelength, Vector3 Matching)> rows = StandardObserver.Matching(diffraction.Working);
        Vector3 total = rows.Fold(Vector3.Zero, static (sum, row) => sum + row.Matching);
        double reach = Reference * FirstZero * diffraction.Pupil.Circumradius / diffraction.Airy / rows.Fold(double.PositiveInfinity, static (least, row) => double.Min(least, row.Wavelength))
            * (int.Max(extent.Width, extent.Height) - 1) / 2d;
        int side = (2 * Length((int.Max(extent.Width, extent.Height) + 1) / 2)) switch {
            var framed when framed <= Textures.MaximumExtent => framed,
            _ => 2 * Length((int)double.Min(double.Ceiling(reach) + 2d, int.MaxValue / 4)),
        };
        Parameters Lines(SpreadBlock block) =>
            Parameters.Of(bind => new DiffractionLines {
                Airy = (float)diffraction.Airy, Circumradius = (float)diffraction.Pupil.Circumradius, Grid = side, Block = block,
                Matching = bind(new Table.Texels([.. rows.Map(row => new Vector4(row.Matching / total, row.Wavelength))], rows.Count)),
            });
        return (
            from grid in IO.lift(PixelExtent.Validated(side, side))
            from half in IO.lift(PixelExtent.Validated((side / 2) + 1, side))
            from strip in IO.lift(PixelExtent.Validated(rows.Count, Layout(extent).Extent.Height))
            from row in IO.lift(PixelExtent.Validated(rows.Count, 1))
            from pupil in scope.Scratch(grid, 1)
            from energy in scope.Scratch(half, 1)
            from swept in scope.Scratch(strip, 1)
            from sums in scope.Scratch(row, 1)
            from opened in scope.Dispatch(
                Parameters.Of(bind => new DiffractionIrisParameters {
                    Iris = diffraction.Pupil.Parameters, Side = side, Rule = bind(new Table.Texels([.. Iris.Quadrature.Select(static node => new Vector4(node, 0f, 0f))], Iris.Quadrature.Length)),
                }).Called(Calls.Named(diffraction, diffraction.Pupil)),
                pupil, [])
            from transformed in scope.Execute(new PupilEnergy(side), [pupil], [energy])
            from drawn in scope.Dispatch(
                Lines(new SpreadBlock { Width = extent.Width, Height = extent.Height }).Called(Calls.Named(default(DiffractionLines))) with {
                    Taps = (long)extent.Width * ((extent.Height + strip.Height - 1) / strip.Height),
                },
                swept, [energy])
            from summed in scope.Encode(new MPSImageReduceColumnSum(scope.Encoder.Device), swept, sums)
            from spread in Blocked(scope, extent, destination, block => Lines(block).Called(Calls.Named(diffraction)) with { Taps = rows.Count }, [energy, sums])
            select spread).Bracket();
    }

    private static IO<Unit> Blocked(CommandScope scope, PixelExtent spread, MPSImage destination, Func<SpreadBlock, Call> call, Seq<MPSImage> inputs) {
        TensorImage layout = Layout(spread);
        int across = (spread.Width + layout.Extent.Width - 1) / layout.Extent.Width;
        SpreadBlock Placed(int index) =>
            new() { Width = spread.Width, Height = spread.Height, Left = index % across * layout.Extent.Width, Top = index / across * layout.Extent.Height };
        return layout.Channels is 4
            ? scope.Dispatch(call(Placed(0)), destination, inputs)
            : toSeq(Range(0, layout.Channels / 4)).TraverseM(index =>
                (from block in scope.Scratch(layout.Extent)
                 from drawn in scope.Dispatch(call(Placed(index)), block, inputs)
                 from placed in scope.Copy(block, destination, new Rectangle(Point.Empty, new Size(layout.Extent.Width, layout.Extent.Height)), Point.Empty, index)
                 select placed).Bracket()).As().Map(static _ => unit);
    }

    internal static int Length(int required) =>
        Enumerable.InfiniteSequence(required, 1).First(static length => Seq(2, 3, 5).Fold(length, static (rest, prime) => {
            while (rest % prime is 0)
                rest /= prime;
            return rest;
        }) is 1);

    // --- [TENSORS]

    extension(MPSGraph graph) {
        internal MPSGraphTensor Spectrum(MPSGraphTensor real) {
            using MPSGraphFftDescriptor descriptor = new() { Inverse = false, ScalingMode = MPSGraphFftScalingMode.None };
            return graph.RealToHermiteanFft(real, [1, 2], descriptor, name: null);
        }

        internal MPSGraphTensor Inverse(MPSGraphTensor spectrum, int width) {
            using MPSGraphFftDescriptor descriptor = new() { Inverse = true, ScalingMode = MPSGraphFftScalingMode.Size, RoundToOddHermitean = int.IsOddInteger(width) };
            return graph.HermiteanToRealFft(spectrum, [1, 2], descriptor, name: null);
        }

        internal MPSGraphTensor Filled(MPSGraphTensor image, int rows, int columns, int height, int width) =>
            graph.Pad(image, MPSGraphPaddingMode.Constant, [0, 0, 0, 0], [0, height - rows, width - columns, 0], 0d, name: null);

        internal MPSGraphTensor Unfolded(Seq<MPSGraphTensor> blocks, TensorImage layout, PixelExtent spread) =>
            ((spread.Width + layout.Extent.Width - 1) / layout.Extent.Width) switch {
                var across => graph.Slice(
                    graph.Slice(
                        graph.ConcatTensors([.. toSeq(blocks.Chunk(across)).Map(row => graph.ConcatTensors(row, 2, name: null))], 1, name: null),
                        1, 0, spread.Height, name: null),
                    2, 0, spread.Width, name: null),
            };
    }
}
