using CoreFoundation;
using Eto;
using Eto.Forms;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.UI.Eto.Tests.TestHost))]

namespace Rasm.UI.Eto.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {

    // --- [WINDOWS]

    internal static NSGlassEffectContainerView Overlay(NSWindow window)
        => Assert.Single(Assert.IsType<NSView>(window.ContentView, exactMatch: false).Subviews
            .SelectMany(static child => child.Subviews).OfType<NSGlassEffectContainerView>());

    // --- [LIFETIME]

    private Application? _application;

    public TestHost()
        => DispatchQueue.MainQueue.DispatchSync(() => {
            NSApplication.SharedApplication.ActivationPolicy = NSApplicationActivationPolicy.Prohibited;
            Application application = new(Platforms.macOS);
            application.Attach().Run();
            _application = application;
        });

    public void Dispose() => DispatchQueue.MainQueue.DispatchSync(() => _application?.Dispose());
}
