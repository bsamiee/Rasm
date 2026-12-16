using Foundation;
using Metal;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Metal.Tests.TestHost))]

namespace Rasm.Metal.Tests;

public sealed class TestHost : IDisposable {
    public IMTLDevice Device { get; } = Assert.IsAssignableFrom<IMTLDevice>(MTLDevice.SystemDefault);

    public void Dispose() {
        using NSAutoreleasePool pool = new();
        PassEncoder.DisposeCached(Device);
    }
}
