using Metal;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Metal.Simulation.Tests.TestHost))]

namespace Rasm.Metal.Simulation.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {
    public MetalRenderer Renderer { get; } = MetalRenderer.Default.Run();

    public unsafe float[] Channel(IMTLTexture volume, int channel) {
        using NSAutoreleasePool pool = new();
        (nuint width, nuint height, nuint depth) = (volume.Width, volume.Height, volume.Depth);
        nuint row = width * 4 * (nuint)sizeof(Half);
        Assert.Equal(MTLPixelFormat.RGBA16Float, volume.PixelFormat);
        using IMTLBuffer read = Assert.IsType<IMTLBuffer>(Renderer.Device.CreateBuffer(row * height * depth, MTLResourceOptions.StorageModeShared), exactMatch: false);
        IMTLCommandBuffer command = Assert.IsType<IMTLCommandBuffer>(Renderer.Queue.CommandBuffer(), exactMatch: false);
        IMTLBlitCommandEncoder blit = command.BlitCommandEncoder;
        blit.CopyFromTexture(volume, 0, 0, default, new MTLSize((nint)width, (nint)height, (nint)depth), read, 0, row, row * height);
        blit.EndEncoding();
        command.Commit();
        command.WaitUntilCompleted();
        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        ReadOnlySpan<Half> texels = new((void*)read.Contents, checked((int)(width * height * depth * 4)));
        float[] values = new float[texels.Length / 4];
        for (int at = 0; at < values.Length; at++)
            values[at] = (float)texels[4 * at + channel];
        return values;
    }

    public void Dispose() {
        using NSAutoreleasePool pool = new();
        Renderer.Dispose();
    }
}
