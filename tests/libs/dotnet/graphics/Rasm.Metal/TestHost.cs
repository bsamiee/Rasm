using Metal;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Metal.Tests.TestHost))]

namespace Rasm.Metal.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {
    internal static MetalRenderer Renderer => MetalRenderer.Default.Run();

    public IMTLDevice Device { get; } = Assert.IsType<IMTLDevice>(MTLDevice.SystemDefault, exactMatch: false);

    public void Dispose() {
        using NSAutoreleasePool pool = new();
        MetalRenderer.DisposeCached(Device);
    }
}
