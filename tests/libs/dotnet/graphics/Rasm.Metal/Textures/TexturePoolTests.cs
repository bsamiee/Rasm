using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Textures;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TexturePoolTests(TestHost host) {

    // --- [LEASES]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void LeasingRefusesEitherAxisBeyondTheTextureLimitOfTheGpu(bool tall) {
        using TexturePool pool = new(host.Device);
        PixelExtent wide = PixelExtent.Validated(pool.LargestSide + 1, 2).ThrowIfFail();
        TextureShape shape = new(tall ? wide.Transposed : wide, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);

        Expect.FailedReason(pool.Leased(shape), MetalReason.Oversize);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void LeasingAcceptsEitherAxisAtTheTextureLimitOfTheGpu(bool tall) {
        using TexturePool pool = new(host.Device);
        PixelExtent wide = PixelExtent.Validated(pool.LargestSide, 2).ThrowIfFail();
        TextureShape shape = new(tall ? wide.Transposed : wide, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);

        using TextureLease lease = pool.Leased(shape).ThrowIfFail();

        Assert.Equal(((nuint)shape.Extent.Width, (nuint)shape.Extent.Height), (lease.Texture.Width, lease.Texture.Height));
    }

    [Fact]
    public void ThePoolCannotRecycleATextureUntilItsFinalRetainedReaderReleasesIt() {
        using TexturePool pool = new(host.Device);
        TextureShape shape = new(PixelExtent.Validated(5, 3).ThrowIfFail(), MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);
        using TextureLease owner = pool.Leased(shape).ThrowIfFail();
        using TextureLease first = owner.Retain().ToSeq().Single();
        using TextureLease last = owner.Retain().ToSeq().Single();
        ObjCRuntime.NativeHandle original = owner.Texture.Handle;
        owner.Dispose();
        first.Dispose();
        owner.Dispose();

        using TextureLease another = pool.Leased(shape).ThrowIfFail();

        Assert.NotEqual(original, another.Texture.Handle);
        last.Dispose();
        Assert.True(owner.Retain().IsNone);
        using TextureLease returned = pool.Leased(shape).ThrowIfFail();
        using TextureLease simultaneous = pool.Leased(shape).ThrowIfFail();
        Assert.Equal(original, returned.Texture.Handle);
        Assert.NotEqual(original, simultaneous.Texture.Handle);
    }

    [Fact]
    public async Task TwoSimultaneousLeasesOfOneShapeHoldIndependentPixels() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] a = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X, sample.Y, 0.25f, 1f));
        Vector4[] b = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.Y + 1f, sample.X + 2f, 0.5f, 1f));
        using TexturePool pool = new(host.Device);
        PixelFrame first = TextureSamples.Frame(a, extent);
        PixelFrame second = TextureSamples.Frame(b, extent);
        TextureLease returned = pool.Leased(first).ThrowIfFail();
        ObjCRuntime.NativeHandle spare = returned.Texture.Handle;
        returned.Dispose();

        Fin<TextureLease>[] active = await Fixtures.TogetherAsync(
            () => Task.FromResult(pool.Leased(first)),
            () => Task.FromResult(pool.Leased(second)));
        try {
            TextureLease[] leases = [.. active.Select(static result => result.ThrowIfFail())];
            _ = Assert.Single(leases, lease => lease.Texture.Handle == spare);
            Assert.Equal(a, TextureSamples.Read(leases[0].Texture));
            Assert.Equal(b, TextureSamples.Read(leases[1].Texture));
        } finally {
            toSeq(active).Iter(static result => result.IfSucc(static lease => lease.Dispose()));
        }
    }

    [Fact]
    public void ALeaseItsCommandsStillUseStaysOutOfThePoolUntilTheyEnd() {
        using TexturePool pool = new(host.Device);
        TextureShape shape = new(PixelExtent.Validated(5, 3).ThrowIfFail(), MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);
        using IMTLSharedEvent gate = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        using IMTLCommandQueue queue = Assert.IsType<IMTLCommandQueue>(host.Device.CreateCommandQueue(), exactMatch: false);
        using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(queue.CommandBuffer(), exactMatch: false);
        commands.EncodeWait(gate, 1);
        TextureLease used = pool.Leased(shape).ThrowIfFail();
        ObjCRuntime.NativeHandle original = used.UsedBy(new GpuCommands(commands)).Handle;
        used.Dispose();
        commands.Commit();

        using TextureLease meanwhile = pool.Leased(shape).ThrowIfFail();
        gate.SignaledValue = 1;
        commands.WaitUntilCompleted();
        using TextureLease afterwards = pool.Leased(shape).ThrowIfFail();

        Assert.NotEqual(original, meanwhile.Texture.Handle);
        Assert.Equal(original, afterwards.Texture.Handle);
    }

    [Fact]
    public void ADetachedLeaseIsNeverLeasedAgain() {
        using TexturePool pool = new(host.Device);
        TextureShape shape = new(PixelExtent.Validated(5, 3).ThrowIfFail(), MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);
        TextureLease unseen = pool.Leased(shape).ThrowIfFail();
        using IMTLCommandQueue queue = Assert.IsType<IMTLCommandQueue>(host.Device.CreateCommandQueue(), exactMatch: false);
        using IMTLCommandBuffer retaining = Assert.IsType<IMTLCommandBuffer>(queue.CommandBuffer(), exactMatch: false);
        using IMTLBlitCommandEncoder blit = Assert.IsType<IMTLBlitCommandEncoder>(retaining.BlitCommandEncoder, exactMatch: false);
        ObjCRuntime.NativeHandle original = unseen.Detached().Handle;
        blit.OptimizeContentsForGpuAccess(unseen.Texture);
        blit.EndEncoding();
        unseen.Dispose();

        using TextureLease next = pool.Leased(shape).ThrowIfFail();

        Assert.NotEqual(original, next.Texture.Handle);
    }

    [Fact]
    public void ALeaseOverTheBudgetIsRefusedUntilTheBudgetHoldsIt() {
        using TexturePool pool = new(host.Device);
        TextureShape shape = new(PixelExtent.Validated(64, 64).ThrowIfFail(), MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);
        using TextureLease held = pool.Leased(shape).ThrowIfFail();
        long whole = pool.Budget;

        pool.Budget = 0L;

        Assert.Equal(0L, pool.Available);
        Expect.FailedReason(pool.Leased(shape), MetalReason.OutOfMemory);
        Expect.FailedReason(pool.Leased(4_096), MetalReason.OutOfMemory);
        pool.Budget = whole;
        using TextureLease granted = pool.Leased(shape).ThrowIfFail();
        Assert.NotEqual(held.Texture.Handle, granted.Texture.Handle);
    }

    [Fact]
    public unsafe void ANativeLibraryIsToldHowMuchItMayAllocate() {
        using TexturePool pool = new(host.Device);
        (nint function, nint context) = pool.NativeRoom;
        ulong Asked(ulong bytes) => ((delegate* unmanaged[Cdecl]<void*, ulong, ulong>)function)((void*)context, bytes);

        Assert.InRange(Asked(1), 1ul, (ulong)pool.Budget);
        pool.Budget = 0L;
        Assert.Equal(0ul, Asked(1));
    }

    // --- [ROWS]

    [Fact]
    public void AMappedShapeCanBeLongerThanAnArray() {
        using TexturePool pool = new(host.Device);
        PixelExtent extent = PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent).ThrowIfFail();

        Assert.Equal(1L << 32, pool.MappedBytes(new TextureShape(extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead)).ThrowIfFail());
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void PaddedRowsFillATextureFromTheEdgeTheyStartAt(bool bottomUp) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] stored = PixelSamples.Create(5, extent.Height, static sample => new Vector4(sample.X, sample.Y, 0.5f, 1f));
        using TexturePool pool = new(host.Device);

        using TextureLease lease = pool.Leased(new TextureShape(extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead),
            new ReadOnlySpan2D<Vector4>(stored, 0, extent.Height, extent.Width, 2), bottomUp).ThrowIfFail();

        Assert.Equal(PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(sample.X, bottomUp ? 1 - sample.Y : sample.Y, 0.5f, 1f)), TextureSamples.Read(lease.Texture));
    }

    [Fact]
    public void ARowOfAnotherWidthIsRefused() {
        using TexturePool pool = new(host.Device);
        TextureShape shape = new(PixelExtent.Validated(3, 2).ThrowIfFail(), MTLPixelFormat.RGBA8Unorm, MTLTextureUsage.ShaderRead);

        Expect.FailedReason(pool.Leased(shape, new ReadOnlySpan2D<byte>(new byte[22], 2, 11)), ImagingReason.Range);
    }

    [Fact]
    public void ABufferHoldsTheValuesItWasFilledFromAndIsLeasedAgain() {
        using TexturePool pool = new(host.Device);
        float[] values = [0.5f, -2f, 8f];
        BufferLease filled = pool.Leased<float>(values).ThrowIfFail();
        ObjCRuntime.NativeHandle original = filled.Buffer.Handle;
        float[] read = new float[values.Length];
        Marshal.Copy(filled.Buffer.Contents, read, 0, read.Length);
        filled.Dispose();

        using BufferLease again = pool.Leased<float>([1f, 2f, 3f]).ThrowIfFail();

        Assert.Equal(values, read);
        Assert.Equal((nuint)(values.Length * sizeof(float)), again.Length);
        Assert.Equal(original, again.Buffer.Handle);
    }

    // --- [UPLOADS]

    [Fact]
    public void AFilledTextureTellsItsPixelsApartByColorsAndByHowTheyWereWritten() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        PixelContent.Colors colors = new(AlphaConvention.Associated, Some(linear));
        PixelFrame frame = TextureSamples.Frame(new Vector4[] { new(0.25f, 0f, 0f, 0.5f), new(1f) }, extent, colors);
        PixelFrame equal = TextureSamples.Frame(new Vector4[] { new(0.25f, 0f, 0f, 0.5f), new(1f) }, extent, colors);
        PixelFrame other = TextureSamples.Frame(new Vector4[] { new(0.5f, 0f, 0f, 0.5f), new(1f) }, extent, colors);
        using TexturePool pool = new(host.Device);

        using TextureLease first = pool.Leased(frame).ThrowIfFail();
        using TextureLease second = pool.Leased(equal).ThrowIfFail();
        using TextureLease third = pool.Leased(other).ThrowIfFail();
        using TextureLease straight = pool.Leased(frame, linear).ThrowIfFail();
        using TextureLease written = pool.Leased(first.Shape).ThrowIfFail();

        Assert.Equal(first.Digest, second.Digest);
        Assert.NotEqual(first.Digest, third.Digest);
        Assert.NotEqual(first.Digest, straight.Digest);
        Assert.True(written.Digest.IsNone);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void UploadingAWholeFrameOnlyPremultipliesStraightColors(bool straight) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = [new(4f, -0.5f, 0.25f, 0.5f), new(-0.125f, 2f, 0.5f, 0f), new(0f, 0.25f, 2f, 1f),
            new(0.5f, 2f, 1f, 0.25f), new(1f, 0.5f, -1f, 0.125f), new(1f, 0f, 0.5f, 0.75f)];
        Vector4[] associated = [new(2f, -0.25f, 0.125f, 0.5f), Vector4.Zero, new(0f, 0.25f, 2f, 1f),
            new(0.125f, 0.5f, 0.25f, 0.25f), new(0.125f, 0.0625f, -0.125f, 0.125f), new(0.75f, 0f, 0.375f, 0.75f)];
        using IMTLTexture texture = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, Vector4.One));
        PixelFrame frame = TextureSamples.Frame(source, extent, new PixelContent.Colors(straight ? AlphaConvention.Straight : AlphaConvention.Associated));

        _ = TexturePool.Written(texture, frame).ThrowIfFail();

        Assert.Equal(straight ? associated : source, TextureSamples.Read(texture));
    }

    [Theory]
    [InlineData(0, 0)]
    [InlineData(1, 1)]
    [InlineData(-2, -1)]
    [InlineData(4, 3)]
    [InlineData(-3, 0)]
    [InlineData(0, 4)]
    [InlineData(int.MinValue, 0)]
    [InlineData(0, int.MaxValue)]
    public void UploadingAWindowClearsTheOldCanvasAndUsesTheVisibleSourceTexels(int x, int y) {
        PixelExtent canvas = PixelExtent.Validated(5, 4).ThrowIfFail();
        PixelExtent crop = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Straight);
        Vector4[] source = PixelSamples.Create(crop.Width, crop.Height, static sample => new Vector4(sample.X + 1f, sample.Y + 1f, 0.5f, 0.25f));
        Vector4[] prior = PixelSamples.Create(canvas.Width, canvas.Height, Vector4.One);
        using IMTLTexture texture = TextureSamples.Texture(host.Device, canvas, prior);

        PixelFrame frame = new(new Point(x, y), crop, canvas, colors, PixelSamples.Fill(source));
        Vector4[] expected = PixelSamples.Create(canvas.Width, canvas.Height, sample => {
            (long u, long v) = ((long)sample.X - x, (long)sample.Y - y);
            return u >= 0 && u < crop.Width && v >= 0 && v < crop.Height
                ? new Vector4((u + 1) * 0.25f, (v + 1) * 0.25f, 0.125f, 0.25f)
                : Vector4.Zero;
        });

        _ = TexturePool.Written(texture, frame).ThrowIfFail();

        Assert.Equal(expected, TextureSamples.Read(texture));
    }
}
