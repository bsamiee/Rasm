namespace Rasm.Metal.Tests.Reconstruction;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class DenoisingHost : IDisposable {
    public MetalRenderer Renderer { get; } = use(MetalRenderer.Default).Bind(static renderer => renderer.With(OpenImageDenoise.Open)).Bracket().Run();

    public void Dispose() {
        using NSAutoreleasePool pool = new();
        Renderer.Dispose();
    }
}
