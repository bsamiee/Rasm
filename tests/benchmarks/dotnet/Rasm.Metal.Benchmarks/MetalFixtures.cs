using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Resolution {
    FullHd = 0,
    UltraHd = 1,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MetalPassFixture : IDisposable {
    private readonly ulong _expected;

    internal MetalPassFixture(PixelExtent extent, PixelPass pass, uint seed)
        : this(extent, extent, pass, ProceduralFixtures.CreateHdrPlate(extent.Width, extent.Height, seed)) { }

    internal MetalPassFixture(PixelExtent extent, PixelExtent target, PixelPass pass, ReadOnlySpan<Vector4> pixels) {
        Device = MetalFixtures.RequireDevice();
        Encoder = PassEncoder.For(Device).Run();
        Pass = pass;
        Frame = new(MetalFixtures.CreateTexture(Device, extent, pixels), MetalFixtures.CreateTexture(Device, target), []);
        OutputExtent = target;
        Run();
        _expected = MetalFixtures.FrameDigest(Frame.Write, OutputExtent);
        DigestValidator.Require("Metal.Pass.Changed", extent != target || _expected != DigestValidator.HashSpan<Vector4>(pixels));
    }

    internal IMTLDevice Device { get; }
    internal PassEncoder Encoder { get; }
    internal PixelPass Pass { get; }
    internal FrameTextures Frame { get; }
    internal PixelExtent OutputExtent { get; }

    internal MTLCommandBufferStatus Run() => MetalFixtures.ExecuteAndWait(Encoder, Pass, Frame);

    internal void Verify() =>
        DigestValidator.RequireEqual("Metal.Pass.Repeat", _expected, MetalFixtures.FrameDigest(Frame.Write, OutputExtent));

    public void Dispose() {
        Frame.Write.Dispose();
        Frame.Read.Dispose();
    }
}

public abstract class MetalFixtureBenchmarks : IDisposable {
    private MetalPassFixture? _fixture;

    private protected MetalPassFixture Fixture => ProceduralFixtures.Required(_fixture);

    private protected void Prepare(MetalPassFixture fixture) => _fixture = fixture;

    private protected void VerifyAndDispose(Action? verify = null) {
        try {
            Fixture.Verify();
            verify?.Invoke();
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _fixture?.Dispose();
        _fixture = null;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MetalFixtures {
    internal static PixelExtent FullHd { get; } = PixelExtent.Validated(1_920, 1_080).ThrowIfFail();
    internal static PixelExtent UltraHd { get; } = PixelExtent.Validated(3_840, 2_160).ThrowIfFail();

    internal static PixelExtent Extent(Resolution resolution) => resolution switch {
        Resolution.FullHd => FullHd,
        Resolution.UltraHd => UltraHd,

    };

    internal static IMTLDevice RequireDevice() =>
        Optional(MTLDevice.SystemDefault).ToFin(Error.New("Apple Silicon Metal device is unavailable.")).ThrowIfFail();

    internal static IMTLTexture CreateTexture(IMTLDevice device, PixelExtent extent) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;
        return Optional(device.CreateTexture(descriptor)).ToFin(Error.New("Metal refused texture allocation.")).ThrowIfFail();
    }

    internal static IMTLTexture CreateTexture(IMTLDevice device, PixelExtent extent, ReadOnlySpan<Vector4> pixels) {
        IMTLTexture texture = CreateTexture(device, extent);
        Write(texture, MTLRegion.Create2D(0, 0, extent.Width, extent.Height), pixels);
        return texture;
    }

    private static void Write(IMTLTexture texture, MTLRegion region, ReadOnlySpan<Vector4> pixels) {
        fixed (Vector4* start = pixels)
            texture.ReplaceRegion(region, 0, (nint)start, (nuint)region.Size.Width * (nuint)sizeof(Vector4));
    }

    internal static Vector4[] Read(IMTLTexture texture, MTLRegion region) {
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>((int)(region.Size.Width * region.Size.Height));
        fixed (Vector4* start = pixels)
            texture.GetBytes((nint)start, (nuint)region.Size.Width * (nuint)sizeof(Vector4), region, 0);
        return pixels;
    }

    internal static Vector4[] Read(IMTLTexture texture, PixelExtent extent) =>
        Read(texture, MTLRegion.Create2D(0, 0, extent.Width, extent.Height));

    internal static ulong FrameDigest(IMTLTexture texture, PixelExtent extent) =>
        FrameDigest(Read(texture, extent));

    internal static ulong FrameDigest(ReadOnlySpan<Vector4> pixels) {
        Vector4 min = Vector4.One * float.PositiveInfinity;
        Vector4 max = Vector4.One * float.NegativeInfinity;
        foreach (Vector4 pixel in pixels) {
            DigestValidator.Require("Metal.Output.Finite", Vector4.AllWhereAllBitsSet(Vector4.IsFinite(pixel)));
            min = Vector4.Min(min, pixel);
            max = Vector4.Max(max, pixel);
        }
        DigestValidator.Require("Metal.Output.NonUniform", max.X > min.X || max.Y > min.Y || max.Z > min.Z);
        return DigestValidator.HashSpan<Vector4>(pixels);
    }

    internal static PixelPass.Data DataPass(Vector4[] pixels, PixelExtent extent) =>
        new(new ImageSource.Frame(new PixelFrame(Point.Empty, extent, extent, block => pixels.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))));

    internal static MTLCommandBufferStatus ExecuteAndWait(PassEncoder encoder, PixelPass pass, FrameTextures frame) {
        using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
        command.Commit();
        command.WaitUntilCompleted();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return command.Status is MTLCommandBufferStatus.Completed ? command.Status : throw new InvalidOperationException($"Metal command buffer failed: {command.Status}: {command.Error}");
    }
}
