using CoreFoundation;
using Eto;
using Eto.Forms;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.UI.Eto.Tests.TestHost))]

namespace Rasm.UI.Eto.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {
    private Application? _application;

    public TestHost() => DispatchQueue.MainQueue.DispatchSync(() => _application = Attached(new Application(Platforms.macOS)));

    public void Dispose() => DispatchQueue.MainQueue.DispatchSync(() => _application?.Dispose());

    private static Application Attached(Application application) {
        NSApplication.SharedApplication.ActivationPolicy = NSApplicationActivationPolicy.Prohibited;
        application.Attach().Run();
        return application;
    }
}
