using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

[assembly: DoNotParallelize]

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class PassEncoderTests {

    // --- [DISPATCH]

    [TestMethod]
    public void EncodesAndSynchronizesEveryPixelInTheCallerTexture() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        using PassEncoder encoder = PassEncoder.For(device).Run();
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        float[] radiance = [0.25f, 0.5f, 1f, 2f, 4f];
        float[] reciprocals = [4f, 2f, 1f, 0.5f, 0.25f];
        Vector4[] source = [.. Enumerable.Range(0, extent.Width * extent.Height).Select(index => new Vector4(radiance[index % radiance.Length], 0f, 2f, 0.25f))];
        Vector4[] expected = [.. source.Select((_, index) => new Vector4(new Vector3(reciprocals[index % reciprocals.Length]), 1f))];
        using IMTLTexture input = Texture(device, extent, source);
        using IMTLTexture output = Texture(device, extent, new Vector4[source.Length]);
        FrameTextures frame = new(input, output, []);

        PixelPass pass = new PixelPass.Positional(new PixelPass.Frame(), new PositionalOperation.Reciprocal());
        using (MPSCommandBuffer command = encoder.Encode(pass, frame).Run()) {
            command.Commit();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
        }

        Assert.AreSequenceEqual(expected, Read(output, extent));
    }

    // --- [LIFETIME]

    [TestMethod]
    public void ReadbacksRetainTheirPixelsAfterOtherDispatchesAndEncoderDisposal() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(13, 5).ThrowIfFail();
        Vector4[] original = Samples(extent, 2f);
        Vector4[] changed = Samples(extent, 3f);
        PixelPass pass = Data(original, extent).Opaque;
        PixelFrame first;
        PixelFrame second;
        PixelFrame repeated;
        using (PassEncoder encoder = PassEncoder.For(device).Run()) {
            first = PassEncoder.Rendered(pass, extent).Run();
            second = PassEncoder.Rendered(Data(changed, extent).Opaque, extent).Run();
            repeated = PassEncoder.Rendered(pass, extent).Run();
        }

        AssertOpaqueFrame(original, first, extent);
        AssertOpaqueFrame(changed, second, extent);
        AssertOpaqueFrame(original, repeated, extent);
    }

    [TestMethod]
    public void DisposedEncoderIsReplacedAndCanBeUsedAgain() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        using PassEncoder first = PassEncoder.For(device).Run();
        Assert.AreSame(first, PassEncoder.For(device).Run());
        first.Dispose();

        using PassEncoder replacement = PassEncoder.For(device).Run();
        Assert.AreNotSame(first, replacement);
        first.Dispose();
        Assert.AreSame(replacement, PassEncoder.For(device).Run());

        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        PixelFrame rendered = PassEncoder.Rendered(Data(source, extent).Opaque, extent).Run();
        AssertOpaqueFrame(source, rendered, extent);
    }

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
            FrameTextures frame = new(input, output, []);

            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
            command.Commit();
            encoder.Dispose();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
            Vector4 center = Read(output, extent)[extent.Height / 2 * extent.Width + extent.Width / 2];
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
            FrameTextures frame = new(input, output, []);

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

    // --- [FAILURES]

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

    // --- [BAKING]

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

    // --- [PIPELINES]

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
            FrameTextures frame = new(input, output, []);
            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
            command.Commit();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
            Vector4 pixel = Read(output, extent)[0];
            Assert.IsTrue(Vector3.AllWhereAllBitsSet(Vector3.IsFinite(pixel.AsVector3())));
        });
    }

    // --- [ASSERTIONS]

    internal static void AssertOpaqueFrame(Vector4[] expected, PixelFrame frame, PixelExtent extent) {
        Assert.AreEqual(extent, frame.Extent);
        Assert.AreSequenceEqual(expected.Select(static pixel => pixel with { W = 1f }), MemoryMarshal.Cast<float, Vector4>(frame.Block).ToArray());
    }

    internal static void AssertFailedReason<T, TReason>(Fin<T> result, TReason expected) where TReason : IFaultReason {
        Assert.IsTrue(result.IsFail, $"Expected failure with {expected}, got {result}");
        Error error = result.Match(Succ: static _ => Error.Empty, Fail: identity);
        Assert.IsTrue(error.Filter<Fault<TReason>>().Head is Fault<TReason> fault && fault.Reason == Some(expected), $"Expected reason {expected}, got {error}");
    }

    // --- [PIXELS]

    internal static Vector4[] Samples(PixelExtent extent, float scale)
        => [.. Enumerable.Range(0, extent.Width * extent.Height)
            .Select(index => new Vector4(scale * (1 << (index % 5)), index % extent.Width * 0.25f, index / extent.Width * 0.5f, 0.25f))];

    internal static PixelPass Data(Vector4[] pixels, PixelExtent extent)
        => PixelPass.Of(new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Associated), block => pixels.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block))));

    internal static IMTLTexture Texture(IMTLDevice device, PixelExtent extent, ReadOnlySpan<Vector4> pixels) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite;
        IMTLTexture? texture = device.CreateTexture(descriptor);
        Assert.IsNotNull(texture);
        fixed (Vector4* start = pixels)
            texture.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, (nint)start, (nuint)(extent.Width * sizeof(Vector4)));
        return texture;
    }

    internal static Vector4[] Read(IMTLTexture texture, PixelExtent extent) {
        Vector4[] pixels = new Vector4[extent.Width * extent.Height];
        fixed (Vector4* start = pixels)
            texture.GetBytes((nint)start, (nuint)(extent.Width * sizeof(Vector4)), MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0);
        return pixels;
    }
}
