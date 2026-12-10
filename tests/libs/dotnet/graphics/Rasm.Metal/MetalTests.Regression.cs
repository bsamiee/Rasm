using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using UnitsNet;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed partial class MetalTests {

    // --- [ACES]

    [TestMethod]
    [DataRow(100d)]
    [DataRow(1000d)]
    [DataRow(10_000d)]
    public void AcesViewTransformRendersFinitePixelsAcrossPeakLuminances(double peakNits) {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        Vector4[] source = [.. Enumerable.Range(0, extent.Width * extent.Height).Select(static index => new Vector4(0.18f * (index + 1), 0.1f * (index + 1), 0.05f * (index + 1), 1f))];
        DisplayDevice device = new(new ColorEncoding(Gamut.Rec2020, new Transfer.Linear()), Luminance.FromNits(peakNits), Gamut.Rec2020);
        ViewTransform aces = ViewTransform.Aces(device).ThrowIfFail();
        ColorEncoding acescg = new(Gamut.Acescg, new Transfer.Linear());
        ColorEncoding rec2020 = new(Gamut.Rec2020, new Transfer.Linear());
        PixelPass viewed = new PixelPass.Point(Data(source, extent).Opaque, aces.Formed(acescg, rec2020));

        PixelFrame rendered = PassEncoder.Rendered(viewed, extent).Run();

        Assert.AreEqual(extent, rendered.Extent);
        Vector4[] pixels = MemoryMarshal.Cast<float, Vector4>(rendered.Block).ToArray();
        foreach (Vector4 pixel in pixels) {
            Assert.IsTrue(float.IsFinite(pixel.X) && float.IsFinite(pixel.Y) && float.IsFinite(pixel.Z));
            Assert.AreEqual(1f, pixel.W, 1e-4f);
        }
        Assert.IsGreaterThan(pixels[0].X, pixels[^1].X);
    }

    // --- [LIFETIME]

    [TestMethod]
    public void DisposingEncoderWhileCommittedCommandBuffersAreInFlightSucceeds() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(1024, 1024).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        PixelPass pass = new PixelPass.Filtered(Data(source, extent).Opaque, new ImageFilter.Gaussian(8d, WrapMode.Clamp));

        for (int round = 0; round < 8; ++round) {
            using PassEncoder encoder = PassEncoder.For(device).Run();
            using IMTLTexture input = Texture(device, extent, source);
            using IMTLTexture output = Texture(device, extent, new Vector4[source.Length]);
            FrameTextures frame = new(input, output, []);

            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
            command.Commit();
            encoder.Dispose();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
        }
    }

    [TestMethod]
    public void DisposingEncodedCommandBufferWithoutCommitDoesNotFailHeapValidation() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(256, 256).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        PixelPass pass = new PixelPass.Filtered(Data(source, extent).Opaque, new ImageFilter.Gaussian(8d, WrapMode.Clamp));

        for (int round = 0; round < 10; ++round) {
            using PassEncoder encoder = PassEncoder.For(device).Run();
            using IMTLTexture input = Texture(device, extent, source);
            using IMTLTexture output = Texture(device, extent, new Vector4[source.Length]);
            FrameTextures frame = new(input, output, []);

            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
        }
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
    }

    [TestMethod]
    public void MidEncodeFilterFailureDoesNotCorruptSubsequentMeasurements() {
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        PixelPass input = Data(source, extent).Opaque;
        PixelPass intermediate = new PixelPass.Filtered(input, new ImageFilter.Gaussian(1.5d, WrapMode.Clamp));
        PixelPass broken = new PixelPass.Filtered(intermediate, new ImageFilter.KuwaharaQuadrants(20_000d));

        Fin<PixelFrame> failed = PassEncoder.Rendered(broken, extent).RunSafe();
        Assert.IsTrue(failed.IsFail);

        PixelFrame laplacian = PassEncoder.Rendered(new PixelPass.Filtered(input, new ImageFilter.Laplacian()), extent).Run();
        Assert.AreEqual(extent, laplacian.Extent);

        Scope.Histogram histogram = Scope.Histogram.Validated(4, 2, Gamut.StandardRgb).ThrowIfFail();
        MeasuredValue measured = PassEncoder.Measure(input, new Measurement.Scope(histogram)).Run();
        Assert.IsInstanceOfType<MeasuredValue.Counts>(measured);
    }

    [TestMethod]
    public void BakeWithOversizedDimensionReturnsFailureInsteadOfThrowingOverflowException() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        ColorTransform passthrough = ColorTransform.Of([]);
        LutSpace space = new(linear, passthrough, passthrough);

        Fin<ColorTransform> result = PassEncoder.Bake(space, 2049, static pass => pass, Gamut.StandardRgb, linear).RunSafe();

        Assert.IsTrue(result.IsFail);
    }

    [TestMethod]
    public void ParallelStitchedPipelineCacheMissesDoNotRaceOnEmptyMetalArrays() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        using PassEncoder encoder = PassEncoder.For(device).Run();
        using IMTLTexture input = Texture(device, extent, source);
        ColorTransform[] basis = [
            new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))),
            new ColorTransform.Affine(Matrix4x4.CreateScale(1.1f)),
            new ColorTransform.Transfer(Transfer.Gamma.Srgb),
            new ColorTransform.Transfer(Transfer.Pq.High),
            new ColorTransform.Transfer(Transfer.Hlg.High),
            new ColorTransform.NegativeDesaturation(),
            new ColorTransform.PbrNeutral(),
            new ColorTransform.Exponent(ExponentStyle.BasicFwd, Vector3.One, Vector3.Zero),
            new ColorTransform.Cdl(CdlStyle.Fwd, Vector3.One, Vector3.Zero, Vector3.One, 1f),
        ];

        _ = Parallel.For(1, 301, index => {
            Seq<ColorTransform> steps = toSeq(Enumerable.Range(0, basis.Length).Where(bit => (index & (1 << bit)) is not 0).Select(bit => basis[bit]));
            PixelPass pass = new PixelPass.Point(new PixelPass.Frame(), ColorTransform.Of(steps));
            using IMTLTexture output = Texture(device, extent, new Vector4[source.Length]);
            FrameTextures frame = new(input, output, []);
            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
            command.Commit();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
        });
    }
}
