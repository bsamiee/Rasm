using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Pixels;

[assembly: DoNotParallelize]

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed partial class MetalTests {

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
        FrameTextures frame = new(input, output, FrozenDictionary<GuideRole, IMTLTexture>.Empty);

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

    internal static void AssertOpaqueFrame(Vector4[] expected, PixelFrame frame, PixelExtent extent) {
        Assert.AreEqual(extent, frame.Extent);
        Assert.AreSequenceEqual(expected.Select(static pixel => pixel with { W = 1f }), MemoryMarshal.Cast<float, Vector4>(frame.Block).ToArray());
    }

    // --- [PIXELS]

    internal static Vector4[] Samples(PixelExtent extent, float scale)
        => [.. Enumerable.Range(0, extent.Width * extent.Height)
            .Select(index => new Vector4(scale * (1 << (index % 5)), index % extent.Width * 0.25f, index / extent.Width * 0.5f, 0.25f))];

    internal static PixelPass.Data Data(Vector4[] pixels, PixelExtent extent)
        => new(new ImageSource.Frame(new PixelFrame(default, extent, extent, block => pixels.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))));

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
