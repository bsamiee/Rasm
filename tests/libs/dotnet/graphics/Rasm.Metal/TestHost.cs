using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Metal.Tests.TestHost))]

namespace Rasm.Metal.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {
    internal static MetalRenderer Renderer { get; } = MetalRenderer.Default.Run();

    internal IMTLDevice Device { get; } = Renderer.Device;

    internal IMTLTexture Texture(PixelExtent extent, Vector4 color = default)
        => TextureSamples.Texture(Device, extent, PixelSamples.Create(extent.Width, extent.Height, color));

    internal static IMTLCommandBuffer CommandBuffer() => Assert.IsType<IMTLCommandBuffer>(Renderer.Queue.CommandBuffer(), exactMatch: false);

    internal static IO<PixelFrame> Rendered(Picture source, EffectContext context, EffectChain chain)
        => chain.Graph(source, context, EffectFiles.Create()).Bind(graph => Renderer.Rendered(graph.Root, context.Extent));

    internal static IO<Unit> Drawn(Picture pass, FrameTextures frame)
        => use(Renderer.Submit(pass, frame)).Bind(static submission => submission.Completed).Bracket();

    internal async Task HeldAsync(IMTLTexture pending, IMTLTexture target, Func<(IMTLCommandBuffer Command, Action Release), Task> work) {
        using IMTLSharedEvent gate = Assert.IsType<IMTLSharedEvent>(Device.CreateSharedEvent(), exactMatch: false);
        using IMTLCommandBuffer command = CommandBuffer();
        command.EncodeWait(gate, 1);
        using (IMTLBlitCommandEncoder blit = Assert.IsType<IMTLBlitCommandEncoder>(command.BlitCommandEncoder, exactMatch: false)) {
            blit.Copy(pending, target);
            blit.EndEncoding();
        }

        void Release() => gate.SignaledValue = 1;
        try {
            command.Commit();
            await work((command, Release));
        } finally {
            Release();
        }
    }

    public void Dispose() {
        using NSAutoreleasePool pool = new();
        Renderer.Dispose();
    }
}
