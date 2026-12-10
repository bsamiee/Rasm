using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MetalTexturePair : IDisposable {
    public MetalTexturePair(IMTLDevice device, PixelExtent extent, ReadOnlySpan<Vector4> pixels) {
        Extent = extent;
        Read = MetalFixtures.CreateTexture(device, extent, pixels);
        Write = MetalFixtures.CreateTexture(device, extent, new Vector4[extent.Width * extent.Height]);
        Textures = new FrameTextures(Read, Write, []);
    }

    public PixelExtent Extent { get; }
    public IMTLTexture Read { get; }
    public IMTLTexture Write { get; }
    public FrameTextures Textures { get; }

    public ulong SampleOutputDigest() => MetalFixtures.SampleCornerDigest(Write, Extent);

    public void Dispose() {
        Write.Dispose();
        Read.Dispose();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MetalFixtures {
    public static PixelExtent FullHd { get; } = PixelExtent.Validated(1_920, 1_080).ThrowIfFail();
    public static PixelExtent UltraHd { get; } = PixelExtent.Validated(3_840, 2_160).ThrowIfFail();

    public static IMTLDevice RequireDevice() =>
        Optional(MTLDevice.SystemDefault).ToFin(Error.New("Apple Silicon Metal device is unavailable.")).ThrowIfFail();

    public static IMTLTexture CreateTexture(IMTLDevice device, PixelExtent extent, ReadOnlySpan<Vector4> pixels) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite;
        IMTLTexture texture = Optional(device.CreateTexture(descriptor)).ToFin(Error.New("Metal refused texture allocation.")).ThrowIfFail();
        unsafe {
            fixed (Vector4* start = pixels)
                texture.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, (nint)start, (nuint)(extent.Width * sizeof(Vector4)));
        }
        return texture;
    }

    public static ulong SampleCornerDigest(IMTLTexture texture, PixelExtent extent) {
        int sampleWidth = int.Min(64, extent.Width);
        int sampleHeight = int.Min(16, extent.Height);
        Vector4[] patch = new Vector4[sampleWidth * sampleHeight];
        unsafe {
            fixed (Vector4* start = patch)
                texture.GetBytes((nint)start, (nuint)(sampleWidth * sizeof(Vector4)), MTLRegion.Create2D(0, 0, sampleWidth, sampleHeight), 0);
        }
        return DigestValidator.HashVectors(patch);
    }

    public static PixelPass.Data DataPass(ReadOnlySpan<Vector4> pixels, PixelExtent extent) {
        Vector4[] copy = pixels.ToArray();
        return new PixelPass.Data(new ImageSource.Frame(new PixelFrame(Point.Empty, extent, extent, block => copy.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))));
    }

    public static void ExecuteAndWait(PassEncoder encoder, PixelPass pass, FrameTextures frame) {
        using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
        command.Commit();
        command.WaitUntilCompleted();
        DigestValidator.Require("Metal.CommandBufferStatus", command.Status is MTLCommandBufferStatus.Completed);
    }
}
