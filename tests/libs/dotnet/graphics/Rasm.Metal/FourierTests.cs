using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class FourierTests {

    // --- [SMOOTH_LENGTHS]

    [TestMethod]
    public void FourierLengthReturnsSmallestTwoThreeFiveSmoothNumber() {
        int[] smooth = [.. (from two in Enumerable.Range(0, 8)
                            from three in Enumerable.Range(0, 6)
                            from five in Enumerable.Range(0, 4)
                            select (1 << two) * (int)Math.Pow(3, three) * (int)Math.Pow(5, five)).Order()];
        toSeq(Enumerable.Range(1, 128)).Iter(n => Assert.AreEqual(smooth.First(candidate => candidate >= n), Fourier.Length(n), $"Required length {n}"));
    }

    // --- [RFFT_CONVOLUTION]

    [TestMethod]
    [DataRow(8, 6, 3, 3, "black")]
    [DataRow(8, 6, 3, 3, "clamp")]
    [DataRow(8, 6, 3, 3, "periodic")]
    [DataRow(8, 6, 3, 3, "mirror")]
    [DataRow(7, 5, 3, 3, "black")]
    [DataRow(7, 5, 3, 3, "clamp")]
    [DataRow(13, 9, 3, 3, "periodic")]
    [DataRow(13, 9, 3, 3, "mirror")]
    public void PointSpreadProductMatchesCpuSpatialConvolutionForEvenAndOddWidthsAcrossWrapModes(int width, int height, int kernelW, int kernelH, string borderKey) {
        WrapMode border = WrapMode.Get(borderKey);
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        PixelExtent spreadExtent = PixelExtent.Validated(kernelW, kernelH).ThrowIfFail();
        Vector4[] input = [.. Enumerable.Range(0, width * height).Select(static i => new Vector4((i % 5 * 0.25f) + 0.1f, i * 3 % 7 * 0.125f, 0.5f, 1f))];
        Vector4[] kernel = [.. Enumerable.Range(0, kernelW * kernelH).Select(static i => new Vector4(1f + (i % 3), 2f + (i / 3), 1f, 1f))];

        PixelPass convolved = new PixelPass.Convolved(MetalTests.Data(input, extent).Opaque, MetalTests.Data(kernel, spreadExtent).Opaque, border);
        PixelFrame actual = PassEncoder.Rendered(convolved, extent).Run();
        Vector4[] expected = SpatialConvolveCpu(input, width, height, kernel, kernelW, kernelH, border);

        toSeq(from y in Enumerable.Range(0, height) from x in Enumerable.Range(0, width) select (x, y)).Iter(coord => {
            Vector4 want = expected[(coord.y * width) + coord.x];
            Vector4 got = actual.View.Span[coord.y, coord.x];
            Assert.AreEqual(want.X, got.X, 1e-3f, $"Mismatch R at ({coord.x},{coord.y}) for {width}x{height} {borderKey}");
            Assert.AreEqual(want.Y, got.Y, 1e-3f, $"Mismatch G at ({coord.x},{coord.y}) for {width}x{height} {borderKey}");
            Assert.AreEqual(want.Z, got.Z, 1e-3f, $"Mismatch B at ({coord.x},{coord.y}) for {width}x{height} {borderKey}");
        });
    }

    // --- [SPECTRA_AND_PSFS]

    [TestMethod]
    public void SpectralNoiseVeilingAndDiffractionSpreadProduceFiniteNormalizedOutputs() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        PixelFrame spectral = PassEncoder.Rendered(new PixelPass.Generated(extent, new ProceduralField.Spectral(2d, 1d, 0.5d, new HashSeed(7, 0, 0))), extent).Run();
        Vector4[] noise = MemoryMarshal.Cast<float, Vector4>(spectral.Block).ToArray();
        Assert.IsTrue(noise.All(static pixel => pixel.X is >= 0f and <= 1f));
        Assert.AreEqual(0f, noise.Min(static pixel => pixel.X), 1e-5f);
        Assert.AreEqual(1f, noise.Max(static pixel => pixel.X), 1e-5f);

        PixelFrame input = new(default, extent, extent, static block => block.Fill(1f));
        PixelPass veiling = new PointSpread.Veiling(0.05d).Convolved(new PixelPass.Data(new ImageSource.Frame(input)).Opaque, extent, WrapMode.Clamp).ThrowIfFail();
        PixelFrame veiled = PassEncoder.Rendered(veiling, extent).Run();
        Assert.AreEqual(1f, veiled.View.Span[8, 8].X, 5e-3f);

        Iris iris = Iris.Create(6, 0d, 0.2f, 0d, 1d);
        PixelPass diffraction = new PointSpread.Diffraction(iris, 2d, Gamut.StandardRgb).Convolved(new PixelPass.Data(new ImageSource.Frame(input)).Opaque, extent, WrapMode.Clamp).ThrowIfFail();
        PixelFrame diffracted = PassEncoder.Rendered(diffraction, extent).Run();
        Assert.AreEqual(1f, diffracted.View.Span[8, 8].X, 1e-2f);
    }

    // --- [FIXTURES]

    private static Vector4[] SpatialConvolveCpu(Vector4[] image, int width, int height, Vector4[] kernel, int kw, int kh, WrapMode border) {
        Vector4 sum = kernel.Aggregate(Vector4.Zero, static (acc, k) => acc + k);
        Vector4[] norm = [.. kernel.Select(k => new Vector4(k.X / sum.X, k.Y / sum.Y, k.Z / sum.Z, k.W / sum.W))];
        return [.. Enumerable.Range(0, width * height).Select(i => ConvolvePixel(image, width, height, norm, kw, kh, border, i % width, i / width))];
    }

    private static Vector4 ConvolvePixel(Vector4[] image, int width, int height, Vector4[] norm, int kw, int kh, WrapMode border, int x, int y)
        => (from ky in Enumerable.Range(0, kh)
            from kx in Enumerable.Range(0, kw)
            select SampleBorder(image, width, height, x + (kw / 2) - kx, y + (kh / 2) - ky, border) * norm[(ky * kw) + kx])
        .Aggregate(Vector4.Zero, static (acc, term) => acc + term);

    private static Vector4 SampleBorder(Vector4[] image, int width, int height, int x, int y, WrapMode border)
        => border == WrapMode.Black
            ? x >= 0 && x < width && y >= 0 && y < height ? image[(y * width) + x] : Vector4.Zero
            : image[(WrapCoord(y, height, border) * width) + WrapCoord(x, width, border)];

    private static int WrapCoord(int coord, int size, WrapMode border)
        => border.Map(
            black: coord,
            clamp: int.Clamp(coord, 0, size - 1),
            periodic: ((coord % size) + size) % size,
            mirror: (((coord % (2 * size)) + (2 * size)) % (2 * size)) switch { var t => int.Min(t, (2 * size) - 1 - t) });
}
