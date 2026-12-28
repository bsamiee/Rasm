using CoreFoundation;
using Eto;
using Eto.Forms;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Skia.Eto.Tests.TestHost))]

namespace Rasm.Skia.Eto.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {
    private Application? _application;

    public TestHost()
        => DispatchQueue.MainQueue.DispatchSync(() => {
            NSApplication.SharedApplication.ActivationPolicy = NSApplicationActivationPolicy.Prohibited;
            Application application = new(Platforms.macOS);
            application.Platform.WidgetCreated += static (_, created) => ignore(created.Instance switch {
                Form { ControlObject: NSWindow window } form => Quieted(form, window),
                _ => unit,
            });
            application.Attach().Run();
            _application = application;
        });

    private static Unit Quieted(Form form, NSWindow window) {
        form.CanFocus = false;
        form.Topmost = false;
        window.IgnoresMouseEvents = true;
        form.LoadComplete += (_, _) => {
            window.StyleMask = window is NSPanel ? window.StyleMask | NSWindowStyle.NonactivatingPanel : window.StyleMask;
            window.Level = NSWindowLevel.Normal - 1;
        };
        return unit;
    }

    public void Dispose() => DispatchQueue.MainQueue.DispatchSync(() => _application?.Dispose());
}
