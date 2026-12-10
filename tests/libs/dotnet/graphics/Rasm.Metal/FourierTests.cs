using System.Numerics;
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
        Assert.AreEqual(1, Fourier.Length(1));
        Assert.AreEqual(6, Fourier.Length(6));
        Assert.AreEqual(8, Fourier.Length(7));
        Assert.AreEqual(9, Fourier.Length(9));
        Assert.AreEqual(12, Fourier.Length(11));
        Assert.AreEqual(15, Fourier.Length(13));
        Assert.AreEqual(25, Fourier.Length(25));
        for (int n = 1; n <= 128; n++) {
            int length = Fourier.Length(n);
            Assert.IsGreaterThanOrEqualTo(n, length);
            int reduced = length;
            foreach (int p in new[] { 2, 3, 5 }) {
                while (reduced % p is 0)
                    reduced /= p;
            }
            Assert.AreEqual(1, reduced);
        }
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

        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++) {
                Vector4 want = expected[(y * width) + x];
                Vector4 got = actual.View.Span[y, x];
                Assert.AreEqual(want.X, got.X, 1e-3f, $"Mismatch R at ({x},{y}) for {width}x{height} {borderKey}");
                Assert.AreEqual(want.Y, got.Y, 1e-3f, $"Mismatch G at ({x},{y}) for {width}x{height} {borderKey}");
                Assert.AreEqual(want.Z, got.Z, 1e-3f, $"Mismatch B at ({x},{y}) for {width}x{height} {borderKey}");
            }
    }

    // --- [SPECTRA_AND_PSFS]

    [TestMethod]
    public void SpectralNoiseVeilingAndDiffractionSpreadProduceFiniteNormalizedOutputs() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        PixelFrame spectral = PassEncoder.Rendered(new PixelPass.Generated(extent, new ProceduralField.Spectral(2d, 1d, 0.5d, new HashSeed(7, 0, 0))), extent).Run();
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(spectral.View.Span[8, 8])));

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

    private static Vector4 ConvolvePixel(Vector4[] image, int width, int height, Vector4[] norm, int kw, int kh, WrapMode border, int x, int y) {
        (int rx, int ry, Vector4 acc) = (kw / 2, kh / 2, Vector4.Zero);
        for (int ky = 0; ky < kh; ky++)
            for (int kx = 0; kx < kw; kx++)
                acc += SampleBorder(image, width, height, x + rx - kx, y + ry - ky, border) * norm[(ky * kw) + kx];
        return acc;
    }

    private static Vector4 SampleBorder(Vector4[] image, int width, int height, int x, int y, WrapMode border) {
        if (border == WrapMode.Black)
            return x >= 0 && x < width && y >= 0 && y < height ? image[(y * width) + x] : Vector4.Zero;
        int ix = WrapCoord(x, width, border);
        int iy = WrapCoord(y, height, border);
        return image[(iy * width) + ix];
    }

    private static int WrapCoord(int coord, int size, WrapMode border) =>
        border.Map(
            black: coord,
            clamp: int.Clamp(coord, 0, size - 1),
            periodic: ((coord % size) + size) % size,
            mirror: (((coord % (2 * size)) + (2 * size)) % (2 * size)) switch { var t => int.Min(t, (2 * size) - 1 - t) });
}
