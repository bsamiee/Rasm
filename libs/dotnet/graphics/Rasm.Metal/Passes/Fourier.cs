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
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PointSpreadProduct(PixelExtent Input, PixelExtent Spread, WrapMode Border) : GraphPass {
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
        MPSGraphTensor kept = graph.Cut(graph.Cut(whole, 1, 0, int.Min(Spread.Height, height)), 2, 0, int.Min(Spread.Width, width));
        MPSGraphTensor taps = graph.DivNoNaN(kept, graph.Sum(whole, [1, 2]));
        MPSGraphTensor light = graph.Spectrum(graph.Filled(bordered, rows, columns, height, width));
        MPSGraphTensor spread = graph.Spectrum(graph.Filled(taps, int.Min(Spread.Height, height), int.Min(Spread.Width, width), height, width));
        MPSGraphTensor product = graph.Inverse(graph.Mul(light, spread), width);
        return [graph.Cut(graph.Cut(product, 1, top, Input.Height), 2, left, Input.Width)];
    }
}

internal sealed record SpectralNoise(PixelExtent Extent, PixelExtent Grid) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Grid, 4), new TensorImage(PixelExtent.Validated((Grid.Width / 2) + 1, Grid.Height).ThrowIfFail(), 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor spectrum = graph.Spectrum(graph.Channel(feeds[0], 0));
        MPSGraphTensor shaped = graph.Mul(spectrum, graph.As(graph.Channel(feeds[1], 0), MPSDataType.ComplexFloat32));
        MPSGraphTensor level = graph.Cut(graph.Cut(graph.Inverse(shaped, Grid.Width), 1, 0, Extent.Height), 2, 0, Extent.Width);
        MPSGraphTensor sorted = graph.Sort(graph.Shape(level, [count]), 0, descending: false, name: null);
        MPSGraphTensor coverage = graph.Shape(graph.Cut(graph.Cut(graph.Cut(feeds[1], 1, 0, 1), 2, 0, 1), 3, 1, 1), [1]);
        MPSGraphTensor place = graph.Mul(graph.Max(graph.Min(graph.Sub(graph.Scalar(1d), coverage), graph.Scalar(1d)), graph.Scalar(0d)), graph.Scalar(count - 1));
        MPSGraphTensor below = graph.Floor(place, name: null);
        MPSGraphTensor lower = graph.Pick(sorted, graph.As(below, MPSDataType.Int32));
        MPSGraphTensor upper = graph.Pick(sorted, graph.As(graph.Min(graph.Add(below, graph.Scalar(1d)), graph.Scalar(count - 1)), MPSDataType.Int32));
        MPSGraphTensor floor = graph.Add(lower, graph.Mul(graph.Sub(upper, lower), graph.Sub(place, below)));
        MPSGraphTensor span = graph.Sub(graph.Cut(sorted, 0, count - 1, 1), floor);
        MPSGraphTensor lifted = graph.Max(graph.Sub(level, floor), graph.Scalar(0d));
        return [graph.Expand(graph.DivNoNaN(lifted, span), Targets[0].Shape)];
    }
}

internal sealed record PupilEnergy(int Grid) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(PixelExtent.Validated(Grid, Grid).ThrowIfFail(), 1)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated((Grid / 2) + 1, Grid).ThrowIfFail(), 1)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) => [graph.RealPart(graph.AbsoluteSquare(graph.Spectrum(feeds[0]), name: null), name: null)];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fourier {

    // --- [LAYOUT]

    internal static TensorImage Layout(PixelExtent spread) =>
        ((spread.Width + TexturePool.MaximumExtent - 1) / TexturePool.MaximumExtent, (spread.Height + TexturePool.MaximumExtent - 1) / TexturePool.MaximumExtent) switch {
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
            fog: static (_, fog) => Unsupported(fog),
            starfield: static (_, starfield) => Unsupported(starfield),
            cellMeans: static (_, means) => Unsupported(means),
            mosaicCells: static (_, mosaic) => Unsupported(mosaic),
            mosaicSites: static (_, mosaic) => Unsupported(mosaic),
            halftone: static (_, halftone) => Unsupported(halftone),
            glyphTiles: static (_, tiles) => Unsupported(tiles),
            depthMeters: static (_, depth) => Unsupported(depth),
            unitNormals: static (_, normals) => Unsupported(normals),
            referenceScene: static (_, scene) => Unsupported(scene),
            flare: static (_, flare) => Unsupported(flare),
            rays: static (_, rays) => Unsupported(rays),
            normals: static (_, normals) => Unsupported(normals),
            tiled: static (_, tiled) => Unsupported(tiled),
            spectral: static (state, spectral) => Speckled(state.Scope, spectral, state.Extent, state.Destination),
            distance: static (_, distance) => Unsupported(distance),
            focus: static (_, focus) => Unsupported(focus),
            spread: static (state, spread) => spread.Function.Switch((state.Scope, state.Extent, state.Destination, Spread: spread),
                veiling: static (held, veiling) => Blocked(
                    held.Scope, held.Extent, held.Destination,
                    block => Parameters.Of(new Spread_veiling_parameters { degrees_per_pixel = (float)veiling.DegreesPerPixel, block = block }).Called(ShaderCalls.Named(held.Spread, veiling)), []),
                diffraction: static (held, diffraction) => Diffracted(held.Scope, diffraction, held.Extent, held.Destination),
                bokeh: static (held, _) => Unsupported(held.Spread)),
            surface: static (_, surface) => Unsupported(surface),
            glyphs: static (_, glyphs) => Unsupported(glyphs),
            noise: static (_, noise) => Unsupported(noise),
            stMap: static (_, stMap) => Unsupported(stMap),
            noiseLayer: static (_, layer) => Unsupported(layer),
            particles: static (_, particles) => Unsupported(particles),
            filmDamage: static (_, damage) => Unsupported(damage),
            flicker: static (_, flicker) => Unsupported(flicker),
            rampGradient: static (_, gradient) => Unsupported(gradient),
            stripes: static (_, stripes) => Unsupported(stripes),
            cornerColors: static (_, corners) => Unsupported(corners),
            grid: static (_, grid) => Unsupported(grid),
            shapeLayer: static (_, shape) => Unsupported(shape),
            bolt: static (_, bolt) => Unsupported(bolt),
            glitchOffsets: static (_, offsets) => Unsupported(offsets),
            glitchCorruption: static (_, corruption) => Unsupported(corruption),
            videoSync: static (_, sync) => Unsupported(sync));

    private static IO<Unit> Unsupported(ProceduralField field) => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, ShaderCalls.Named(field)));

    private static IO<Unit> Speckled(CommandScope scope, ProceduralField.Spectral spectral, PixelExtent extent, MPSImage destination) =>
        (from grid in IO.lift(PixelExtent.Validated(Length(int.Max(2, extent.Width)), Length(int.Max(2, extent.Height))))
         from half in IO.lift(PixelExtent.Validated((grid.Width / 2) + 1, grid.Height))
         from draws in scope.Scratch(grid)
         from gains in scope.Scratch(half)
         from normals in IO.lift(ShaderCalls.Generated(new PixelPass.Generated(grid, new ProceduralField.Normals(spectral.Seed, None))).ToFin(Fault.Of(ImagingReason.Unsupported, ShaderCalls.Named(spectral))))
         from drawn in scope.Dispatch(normals.Dispatch, draws, [])
         from shaped in scope.Dispatch(
             new Spectral_gain { width = grid.Width, exponent = (float)spectral.Exponent, knee = 1f / (float)spectral.Scale, coverage = (float)spectral.Density }, gains, [])
         from speckled in scope.Execute(new SpectralNoise(extent, grid), [draws, gains], [destination])
         select speckled).Bracket();

    private static IO<Unit> Diffracted(CommandScope scope, PointSpread.Diffraction diffraction, PixelExtent extent, MPSImage destination) {
        Arr<(float Wavelength, Vector3 Matching)> rows = StandardObserver.Matching(diffraction.Working);
        Vector3 total = rows.Fold(Vector3.Zero, static (sum, row) => sum + row.Matching);
        double scale = 550d * 1.22d * diffraction.Pupil.Circumradius / diffraction.Airy;
        double reach = scale / rows.Fold(double.PositiveInfinity, static (least, row) => double.Min(least, row.Wavelength)) * (int.Max(extent.Width, extent.Height) - 1) / 2d;
        int side = (2 * Length((int.Max(extent.Width, extent.Height) + 1) / 2)) switch {
            var framed when framed <= TexturePool.MaximumExtent => framed,
            _ => 2 * Length((int)double.Min(double.Ceiling(reach) + 2d, int.MaxValue / 4)),
        };
        Parameters Lines(Spread_block block) =>
            Parameters.Of(bind => new Diffraction_lines {
                block = block,
                matching = bind(new TextureBinding.Texels([.. rows.Map(row => new Vector4(row.Matching / total, (float)scale / row.Wavelength))], rows.Count)),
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
                Parameters.Of(bind => new Diffraction_iris_parameters {
                    iris = diffraction.Pupil.Parameters, rule = bind(new TextureBinding.Texels([.. Iris.Quadrature.Select(static node => new Vector4(node, 0f, 0f))], Iris.Quadrature.Length)),
                }).Called(ShaderCalls.Named(diffraction, diffraction.Pupil)),
                pupil, [])
            from transformed in scope.Execute(new PupilEnergy(side), [pupil], [energy])
            from drawn in scope.Dispatch(
                Lines(new Spread_block { width = extent.Width, height = extent.Height }).Called(ShaderCalls.Named(default(Diffraction_lines))) with {
                    WorkUnits = (long)extent.Width * ((extent.Height + strip.Height - 1) / strip.Height),
                },
                swept, [energy])
            from summed in scope.Encode(scope.Encoder.MpsKernels.Get(MPSImageEdgeMode.Zero, static d => new MPSImageReduceColumnSum(d)), swept, sums)
            from spread in Blocked(scope, extent, destination, block => Lines(block).Called(ShaderCalls.Named(diffraction)) with { WorkUnits = rows.Count }, [energy, sums])
            select spread).Bracket();
    }

    private static IO<Unit> Blocked(CommandScope scope, PixelExtent spread, MPSImage destination, Func<Spread_block, KernelDispatch> dispatch, Seq<MPSImage> inputs) {
        TensorImage layout = Layout(spread);
        int layers = layout.Channels / 4;
        int across = (spread.Width + layout.Extent.Width - 1) / layout.Extent.Width;
        Spread_block Placed(int index) =>
            new() { width = spread.Width, height = spread.Height, left = index % across * layout.Extent.Width, top = index / across * layout.Extent.Height };
        return ((int)destination.Texture.ArrayLength >= layers, layers) switch {
            (false, _) => IO.fail<Unit>(Fault.Of(MetalReason.Mismatch, (destination.Texture.ArrayLength, layers))),
            (true, 1) => scope.Dispatch(dispatch(Placed(0)), destination, inputs),
            (true, _) => toSeq(Range(0, layers)).TraverseM(index =>
                (from block in scope.Scratch(layout.Extent)
                 from drawn in scope.Dispatch(dispatch(Placed(index)), block, inputs)
                 from placed in scope.Copy(block, destination, new Rectangle(Point.Empty, new Size(layout.Extent.Width, layout.Extent.Height)), Point.Empty, index)
                 select placed).Bracket()).As().Map(static _ => unit),
        };
    }

    internal static int Length(int required) => Enumerable.InfiniteSequence(int.Max(1, required), 1).First(IsSmooth);

    private static bool IsSmooth(int length) => length switch {
        1 => true,
        _ when length % 2 is 0 => IsSmooth(length / 2),
        _ when length % 3 is 0 => IsSmooth(length / 3),
        _ when length % 5 is 0 => IsSmooth(length / 5),
        _ => false,
    };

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
                var across => graph.Cut(
                    graph.Cut(graph.Join([.. toSeq(blocks.Chunk(across)).Map(row => graph.Join(row, 2))], 1), 1, 0, spread.Height),
                    2, 0, spread.Width),
            };
    }
}
