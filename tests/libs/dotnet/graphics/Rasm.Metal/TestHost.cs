using Metal;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Metal.Tests.TestHost))]

namespace Rasm.Metal.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {
    public void Dispose() {
        using NSAutoreleasePool pool = new();
        Optional(MTLDevice.SystemDefault).IfSome(PassEncoder.DisposeCached);
    }
}
