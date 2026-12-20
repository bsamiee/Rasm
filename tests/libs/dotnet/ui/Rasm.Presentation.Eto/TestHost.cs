using CoreFoundation;
using Eto;
using Eto.Forms;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Presentation.Eto.Tests.TestHost))]

namespace Rasm.Presentation.Eto.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class TestHost : IDisposable {

    // --- [WINDOWS]

    internal sealed class Window : NSWindow {
        internal Window(CGRect frame) : base(frame, NSWindowStyle.Borderless, NSBackingStore.Buffered, deferCreation: false) => ReleaseWhenClosed(value: false);

        protected override void Dispose(bool disposing) {
            if (disposing && Handle != IntPtr.Zero) Close();
            base.Dispose(disposing);
        }
    }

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

    internal static NSGlassEffectContainerView Overlay(NSWindow window)
        => Assert.Single(Assert.IsType<NSView>(window.ContentView, exactMatch: false).Subviews
            .SelectMany(static child => child.Subviews).OfType<NSGlassEffectContainerView>());

    // --- [LIFETIME]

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

    public void Dispose() => DispatchQueue.MainQueue.DispatchSync(() => _application?.Dispose());
}
