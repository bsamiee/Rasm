using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Metal.Denoising.Tests.TestHost))]

namespace Rasm.Metal.Denoising.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {
    public MetalRenderer Renderer { get; } = use(MetalRenderer.Default).Bind(static renderer => renderer.With(OpenImageDenoise.Open)).Bracket().Run();

    public void Dispose() {
        using NSAutoreleasePool pool = new();
        Renderer.Dispose();
    }
}
