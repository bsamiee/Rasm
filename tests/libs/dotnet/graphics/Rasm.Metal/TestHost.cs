using Metal;
using Rasm.Imaging;
using Rasm.Metal.Frames;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Metal.Tests.TestHost))]

namespace Rasm.Metal.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {
    internal static MetalRenderer Renderer { get; } = MetalRenderer.Default.Run();

    public IMTLDevice Device { get; } = Renderer.Device;

    internal static IO<Unit> Drawn(Picture pass, FrameTextures frame)
        => use(Renderer.Submit(pass, frame)).Bind(static submission => submission.Completed).Bracket();

    internal static IMTLCommandBuffer Held(IMTLSharedEvent gate, IMTLTexture pending, IMTLTexture target) {
        IMTLCommandBuffer command = Assert.IsType<IMTLCommandBuffer>(Renderer.Queue.CommandBuffer(), exactMatch: false);
        command.EncodeWait(gate, 1);
        using IMTLBlitCommandEncoder blit = Assert.IsType<IMTLBlitCommandEncoder>(command.BlitCommandEncoder, exactMatch: false);
        blit.Copy(pending, target);
        blit.EndEncoding();
        command.Commit();
        return command;
    }

    public void Dispose() {
        using NSAutoreleasePool pool = new();
        Renderer.Dispose();
    }
}
