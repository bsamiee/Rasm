using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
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
    public void AcesViewTransformPreservesNeutralMonotonicityAndRoundTripsInverse(double peakNits) {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        float[] exposures = [0f, 0.01f, 0.05f, 0.18f, 0.5f, 1.5f, 4f, 16f];
        Vector4[] source = [.. exposures.Select(static e => new Vector4(e, e, e, 1f))];
        DisplayDevice device = new(new ColorEncoding(Gamut.Rec2020, new Transfer.Linear()), Luminance.FromNits(peakNits), Gamut.Rec2020);
        ViewTransform aces = ViewTransform.Aces(device).ThrowIfFail();
        ColorEncoding acescg = new(Gamut.Acescg, new Transfer.Linear());
        ColorEncoding rec2020 = new(Gamut.Rec2020, new Transfer.Linear());
        ColorTransform forward = aces.Formed(acescg, rec2020);
        ColorTransform inverse = forward.Inverse().ThrowIfFail();

        PixelFrame rendered = PassEncoder.Rendered(new PixelPass.Point(Data(source, extent).Opaque, forward), extent).Run();
        Vector4[] pixels = MemoryMarshal.Cast<float, Vector4>(rendered.Block).ToArray();
        Assert.AreEqual(0f, pixels[0].X, 1e-4f);
        toSeq(pixels).Iter(static pixel => {
            Assert.IsTrue(float.IsFinite(pixel.X) && float.IsFinite(pixel.Y) && float.IsFinite(pixel.Z));
            Assert.AreEqual(pixel.X, pixel.Y, 2e-3f);
            Assert.AreEqual(pixel.X, pixel.Z, 2e-3f);
            Assert.AreEqual(1f, pixel.W, 1e-4f);
        });
        toSeq(pixels.Zip(pixels.Skip(1))).Iter(static pair => Assert.IsGreaterThan(pair.First.X, pair.Second.X));

        PixelFrame inverted = PassEncoder.Rendered(new PixelPass.Point(Data(pixels, extent).Opaque, inverse), extent).Run();
        Vector4[] recovered = MemoryMarshal.Cast<float, Vector4>(inverted.Block).ToArray();
        Assert.AreSequenceEqual(exposures[1..6], recovered[1..6].Select(static pixel => pixel.X), EqualityComparer<float>.Create(static (expected, actual) => expected.Equals(actual) || float.Abs(expected - actual) <= 0.02f * float.Max(1f, expected)));
    }

    // --- [LIFETIME]

    [TestMethod]
    public void DisposingEncoderWhileCommittedCommandBuffersAreInFlightSucceeds() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(512, 512).ThrowIfFail();
        Vector4[] source = [.. Enumerable.Repeat(new Vector4(0.5f, 0.25f, 0.75f, 1f), extent.Width * extent.Height)];
        PixelPass pass = new PixelPass.Filtered(Data(source, extent).Opaque, new ImageFilter.Gaussian(4d, WrapMode.Clamp));

        toSeq(Range(0, 6)).Iter(_ => {
            using PassEncoder encoder = PassEncoder.For(device).Run();
            using IMTLTexture input = Texture(device, extent, source);
            using IMTLTexture output = Texture(device, extent, new Vector4[source.Length]);
            FrameTextures frame = new(input, output, FrozenDictionary<GuideRole, IMTLTexture>.Empty);

            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
            command.Commit();
            encoder.Dispose();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
            Vector4 center = Read(output, extent)[(extent.Height / 2 * extent.Width) + (extent.Width / 2)];
            Assert.AreEqual(0.5f, center.X, 1e-3f);
            Assert.AreEqual(0.25f, center.Y, 1e-3f);
            Assert.AreEqual(0.75f, center.Z, 1e-3f);
        });
    }

    [TestMethod]
    public void DisposingUncommittedFramesPreservesCallerPixelsAndReleasesHeaps() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(256, 256).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        PixelPass[] passes = [
            new PixelPass.Filtered(Data(source, extent).Opaque, new ImageFilter.Gaussian(8d, WrapMode.Clamp)),
            new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false)),
        ];
        Vector4[] sentinel = [.. Enumerable.Repeat(-Vector4.One, source.Length)];

        toSeq(Range(0, 10)).Iter(_ => {
            using PassEncoder encoder = PassEncoder.For(device).Run();
            using IMTLTexture input = Texture(device, extent, source);
            using IMTLTexture output = Texture(device, extent, sentinel);
            FrameTextures frame = new(input, output, FrozenDictionary<GuideRole, IMTLTexture>.Empty);

            toSeq(passes).Iter(pass => {
                using (MPSCommandBuffer command = encoder.Encode(pass, frame).Run()) {
                    Assert.AreEqual(MTLCommandBufferStatus.NotEnqueued, command.Status);
                    Assert.AreSequenceEqual(sentinel, Read(output, extent));
                }

                Assert.AreSequenceEqual(sentinel, Read(output, extent));
            });
        });

        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();

        PixelFrame after = PassEncoder.Rendered(Data(source, extent).Opaque, extent).Run();
        AssertOpaqueFrame(source, after, extent);
    }

    [TestMethod]
    public void MidEncodeFilterFailureReportsExactFaultAndDoesNotCorruptSubsequentWork() {
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        Vector4[] source = [.. Enumerable.Repeat(new Vector4(0.5f, 0.25f, 0.75f, 1f), 16)];
        PixelPass input = Data(source, extent).Opaque;
        PixelPass intermediate = new PixelPass.Filtered(input, new ImageFilter.Gaussian(1.5d, WrapMode.Clamp));
        PixelPass broken = new PixelPass.Filtered(intermediate, new ImageFilter.KuwaharaQuadrants(20_000d));

        AssertFailedReason(PassEncoder.Rendered(broken, extent).RunSafe(), MetalReason.Oversize);

        PixelFrame laplacian = PassEncoder.Rendered(new PixelPass.Filtered(input, new ImageFilter.Laplacian()), extent).Run();
        Assert.AreEqual(extent, laplacian.Extent);
        foreach (Vector4 pixel in MemoryMarshal.Cast<float, Vector4>(laplacian.Block))
            Assert.AreEqual(0f, pixel.X, 1e-4f);

        Scope.Histogram histogram = Scope.Histogram.Validated(4, 2, Gamut.StandardRgb).ThrowIfFail();
        MeasuredValue.Counts counts = Assert.IsInstanceOfType<MeasuredValue.Counts>(PassEncoder.Measure(input, new Measurement.Scope(histogram)).Run());
        Assert.AreSequenceEqual([0f, 0f, 16f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f], counts.Planes[0].Span.GetRowSpan(0).ToArray());
    }

    [TestMethod]
    public void BakeRejectsInvalidDimensionsAndProducesAccurateShaped3DLut() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        ColorTransform passthrough = ColorTransform.Of([]);
        LutSpace unitSpace = new(linear, passthrough, passthrough);

        AssertFailedReason(PassEncoder.Bake(unitSpace, 2049, static pass => pass, Gamut.StandardRgb, linear).RunSafe(), MetalReason.Oversize);
        AssertFailedReason(PassEncoder.Bake(unitSpace, 1 << 21, static pass => pass, Gamut.StandardRgb, linear).RunSafe(), MetalReason.Oversize);
        AssertFailedReason(PassEncoder.Bake(unitSpace, 1, static pass => pass, Gamut.StandardRgb, linear).RunSafe(), ImagingReason.Range);

        ColorTransform baked = PassEncoder.Bake(unitSpace, 5, static pass => new PixelPass.Point(pass, new ColorTransform.Affine(Matrix4x4.CreateScale(0.5f, 0.25f, 0.75f))), Gamut.StandardRgb, linear).Run();
        ColorTransform.Cube cube = Assert.IsInstanceOfType<ColorTransform.Cube>(baked);
        Assert.AreEqual(5, cube.Lattice.Size);
        Assert.AreEqual(0.5f, cube.Lattice.Data[^3], 1e-3f);
        Assert.AreEqual(0.25f, cube.Lattice.Data[^2], 1e-3f);
        Assert.AreEqual(0.75f, cube.Lattice.Data[^1], 1e-3f);

        ColorTransform shaped = PassEncoder.Bake(LutSpace.Filmic, 4, static pass => pass, Gamut.StandardRgb, linear).Run();
        Assert.HasCount(2, shaped.Steps);
        Assert.IsInstanceOfType<ColorTransform.ChannelCurve>(shaped.Steps[0]);
        Assert.IsInstanceOfType<ColorTransform.Cube>(shaped.Steps[1]);
    }

    [TestMethod]
    public void ParallelStitchedPipelineCacheMissesDoNotRaceOnEmptyMetalArrays() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        Vector4[] source = [.. Enumerable.Repeat(new Vector4(0.5f, 0.5f, 0.5f, 1f), 16)];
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

        _ = Parallel.For(1, 49, index => {
            Seq<ColorTransform> steps = toSeq(Enumerable.Range(0, basis.Length).Where(bit => (index & (1 << bit)) is not 0).Select(bit => basis[bit]));
            PixelPass pass = new PixelPass.Point(new PixelPass.Frame(), ColorTransform.Of(steps));
            using IMTLTexture output = Texture(device, extent, new Vector4[source.Length]);
            FrameTextures frame = new(input, output, FrozenDictionary<GuideRole, IMTLTexture>.Empty);
            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
            command.Commit();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
            Vector4 pixel = Read(output, extent)[0];
            Assert.IsTrue(float.IsFinite(pixel.X) && float.IsFinite(pixel.Y) && float.IsFinite(pixel.Z));
        });
    }

    internal static void AssertFailedReason<T, TReason>(Fin<T> result, TReason expected) where TReason : IFaultReason {
        Assert.IsTrue(result.IsFail, $"Expected failure with {expected}, got {result}");
        Error error = result.Match(Succ: static _ => Error.Empty, Fail: identity);
        Assert.IsTrue(error.Filter<Fault<TReason>>().Head is Fault<TReason> fault && fault.Reason == Some(expected), $"Expected reason {expected}, got {error}");
    }
}
