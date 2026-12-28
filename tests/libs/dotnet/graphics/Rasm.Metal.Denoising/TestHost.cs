using Metal;
using Rasm.Metal.Denoising;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Metal.Denoising.Tests.TestHost))]

namespace Rasm.Metal.Denoising.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {
    private readonly MetalRenderer _shared = MetalRenderer.Default.Run();

    public MetalRenderer Renderer { get; }

    public TestHost() => Renderer = _shared.With(OpenImageDenoise.Open);

    public void Dispose() {
        using NSAutoreleasePool pool = new();
        Renderer.Dispose();
        _shared.Dispose();
    }
}
