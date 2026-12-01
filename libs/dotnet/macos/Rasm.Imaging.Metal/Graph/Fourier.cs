using System.Numerics;
using System.Runtime.InteropServices;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Metal.Encoding;
using Rasm.Imaging.Metal.PerformanceShaders;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Metal.Graph;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct SpectralGain(int Width, int Height, float Exponent, float Scale);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct DiffractionLines(float Airy, float Circumradius, int Grid, int Width, int Height);

internal sealed record PointSpreadProduct(PixelExtent Input, PixelExtent Spread, WrapMode Border) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Input, 4), new TensorImage(Spread, 4)];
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
        MPSGraphTensor kept = graph.Slice(graph.Slice(feeds[1], 1, 0, int.Min(Spread.Height, height), name: null), 2, 0, int.Min(Spread.Width, width), name: null);
        MPSGraphTensor taps = graph.DivisionNoNaN(kept, graph.ReductionSum(feeds[1], [1, 2], name: null), name: null);
        MPSGraphTensor light = graph.Spectrum(graph.Filled(bordered, rows, columns, height, width));
        MPSGraphTensor spread = graph.Spectrum(graph.Filled(taps, int.Min(Spread.Height, height), int.Min(Spread.Width, width), height, width));
        MPSGraphTensor product = graph.HermiteanToRealFft(
            graph.Product(light, spread), [1, 2],
            new MPSGraphFftDescriptor { Inverse = true, ScalingMode = MPSGraphFftScalingMode.Size, RoundToOddHermitean = int.IsOddInteger(width) }, name: null);
        return [graph.Slice(graph.Slice(product, 1, top, Input.Height, name: null), 2, left, Input.Width, name: null)];
    }
}

internal sealed record SpectralNoise(PixelExtent Extent, PixelExtent Grid, double Density) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Grid, 4), new TensorImage(PixelExtent.Validated((Grid.Width / 2) + 1, Grid.Height).ThrowIfFail(), 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        (int count, double place) = (Extent.Width * Extent.Height, double.Clamp(1d - Density, 0d, 1d) * ((Extent.Width * Extent.Height) - 1));
        (int below, int above) = ((int)place, int.Min((int)place + 1, count - 1));
        MPSGraphTensor spectrum = graph.Spectrum(graph.Channel(feeds[0], 0));
        MPSGraphTensor gain = graph.Channel(feeds[1], 0);
        MPSGraphTensor shaped = graph.ComplexTensor(
            graph.Multiplication(graph.RealPart(spectrum, name: null), gain, name: null), graph.Multiplication(graph.ImaginaryPart(spectrum, name: null), gain, name: null), name: null);
        MPSGraphTensor drawn = graph.HermiteanToRealFft(
            shaped, [1, 2],
            new MPSGraphFftDescriptor { Inverse = true, ScalingMode = MPSGraphFftScalingMode.Size, RoundToOddHermitean = int.IsOddInteger(Grid.Width) }, name: null);
        MPSGraphTensor level = graph.Slice(graph.Slice(drawn, 1, 0, Extent.Height, name: null), 2, 0, Extent.Width, name: null);
        MPSGraphTensor sorted = graph.Sort(graph.Reshape(level, [count], name: null), 0, descending: false, name: null);
        MPSGraphTensor lower = graph.Slice(sorted, 0, below, 1, name: null);
        MPSGraphTensor rise = graph.Subtraction(graph.Slice(sorted, 0, above, 1, name: null), lower, name: null);
        MPSGraphTensor floor = graph.Addition(lower, graph.Multiplication(rise, graph.Scalar(place - below), name: null), name: null);
        MPSGraphTensor span = graph.Subtraction(graph.Slice(sorted, 0, count - 1, 1, name: null), floor, name: null);
        MPSGraphTensor lifted = graph.Maximum(graph.Subtraction(level, floor, name: null), graph.Scalar(0d), name: null);
        return [graph.Broadcast(graph.DivisionNoNaN(lifted, span, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record PupilEnergy(int Grid) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(PixelExtent.Validated(Grid, Grid).ThrowIfFail(), 1)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated((Grid / 2) + 1, Grid).ThrowIfFail(), 1)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor spectrum = graph.Spectrum(feeds[0]);
        return [graph.Addition(graph.Square(graph.RealPart(spectrum, name: null), name: null), graph.Square(graph.ImaginaryPart(spectrum, name: null), name: null), name: null)];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fourier {

    // --- [CONVOLUTION]

    internal static IO<Unit> Convolved(CommandScope scope, MPSImage input, MPSImage spread, WrapMode border, MPSImage destination) =>
        from extent in input.Colored
        from taps in spread.Colored
        from convolved in scope.Execute(new PointSpreadProduct(extent, taps, border), [input, spread], [destination])
        select convolved;

    // --- [SPECTRA]

    internal static IO<Unit> Generated(CommandScope scope, ProceduralField field, MPSImage destination) =>
        destination.Colored.Bind(extent =>
            field is ProceduralField.Spectral spectral ? Speckled(scope, spectral, extent, destination)
            : field is ProceduralField.Spread { Function: PointSpread.Diffraction diffraction } ? Diffracted(scope, diffraction, extent, destination)
            : IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, Calls.Named(field))));

    private static IO<Unit> Speckled(CommandScope scope, ProceduralField.Spectral spectral, PixelExtent extent, MPSImage destination) =>
        (from grid in IO.lift(PixelExtent.Validated(Length(int.Max(2, extent.Width)), Length(int.Max(2, extent.Height))))
         from half in IO.lift(PixelExtent.Validated((grid.Width / 2) + 1, grid.Height))
         from draws in scope.Scratch(grid)
         from gains in scope.Scratch(half)
         from normals in IO.lift(Calls.Generated(new ProceduralField.Normals(spectral.Seed, None)).ToFin(Fault.Of(ImagingReason.Unsupported, Calls.Named(spectral))))
         from drawn in scope.Dispatch(normals, draws, [])
         from shaped in scope.Dispatch(new SpectralGain(grid.Width, grid.Height, (float)spectral.Exponent, (float)spectral.Scale), gains, [])
         from speckled in scope.Execute(new SpectralNoise(extent, grid, spectral.Density), [draws, gains], [destination])
         select speckled).Bracket();

    private static IO<Unit> Diffracted(CommandScope scope, PointSpread.Diffraction diffraction, PixelExtent extent, MPSImage destination) {
        (Arr<(float Wavelength, Vector3 Matching)> rows, int side) = (StandardObserver.Matching(diffraction.Working), 2 * Length((int.Max(extent.Width, extent.Height) + 1) / 2));
        Vector3 total = rows.Fold(Vector3.Zero, static (sum, row) => sum + row.Matching);
        Call lines = Kernels.Of(new DiffractionLines((float)diffraction.Airy, (float)diffraction.Pupil.Circumradius, side, extent.Width, extent.Height));
        Terms terms = lines.Terms.Texture(new Table.Texels([.. rows.Map(row => new Vector4(row.Matching / total, row.Wavelength))], rows.Count));
        return (
            from grid in IO.lift(PixelExtent.Validated(side, side))
            from half in IO.lift(PixelExtent.Validated((side / 2) + 1, side))
            from strip in IO.lift(PixelExtent.Validated(rows.Count, extent.Height))
            from row in IO.lift(PixelExtent.Validated(rows.Count, 1))
            from pupil in scope.Scratch(grid, 1)
            from energy in scope.Scratch(half, 1)
            from swept in scope.Temporary(strip, 1)
            from sums in scope.Temporary(row, 1)
            from opened in scope.Dispatch(Terms.Empty.Iris(diffraction.Pupil).Signed(side).Called(Calls.Named(diffraction, diffraction.Pupil)), pupil, [])
            from transformed in scope.Execute(new PupilEnergy(side), [pupil], [energy])
            from drawn in scope.Dispatch(terms.Called(lines.Function), swept, [energy])
            from summed in scope.Encode(new MPSImageReduceColumnSum(scope.Device), swept, sums)
            from spread in scope.Dispatch(terms.Called(Calls.Named(diffraction)), destination, [energy, sums])
            select spread).Bracket();
    }

    internal static int Length(int required) =>
        Enumerable.InfiniteSequence(required, 1).First(static length => Seq(2, 3, 5).Fold(length, static (rest, prime) => {
            while (rest % prime is 0)
                rest /= prime;
            return rest;
        }) is 1);

    // --- [TENSORS]

    extension(MPSGraph graph) {
        internal MPSGraphTensor Spectrum(MPSGraphTensor real) =>
            graph.RealToHermiteanFft(real, [1, 2], new MPSGraphFftDescriptor { Inverse = false, ScalingMode = MPSGraphFftScalingMode.None }, name: null);

        internal MPSGraphTensor Product(MPSGraphTensor first, MPSGraphTensor second) {
            (MPSGraphTensor a, MPSGraphTensor b) = (graph.RealPart(first, name: null), graph.ImaginaryPart(first, name: null));
            (MPSGraphTensor c, MPSGraphTensor d) = (graph.RealPart(second, name: null), graph.ImaginaryPart(second, name: null));
            return graph.ComplexTensor(
                graph.Subtraction(graph.Multiplication(a, c, name: null), graph.Multiplication(b, d, name: null), name: null),
                graph.Addition(graph.Multiplication(a, d, name: null), graph.Multiplication(b, c, name: null), name: null), name: null);
        }

        internal MPSGraphTensor Filled(MPSGraphTensor image, int rows, int columns, int height, int width) =>
            graph.Pad(image, MPSGraphPaddingMode.Constant, [0, 0, 0, 0], [0, height - rows, width - columns, 0], 0d, name: null);
    }
}
