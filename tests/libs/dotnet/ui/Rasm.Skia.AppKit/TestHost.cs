using Rasm.Editing;
using Rasm.Skia.Hosting;
using SkiaSharp;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Skia.AppKit.Tests.TestHost))]

namespace Rasm.Skia.AppKit.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class TestHost : IAsyncLifetime {
    internal sealed class Window : NSWindow {
        internal Window(CGRect frame) : base(frame, NSWindowStyle.Borderless, NSBackingStore.Buffered, deferCreation: false) => ReleaseWhenClosed(value: false);

        internal NSView Content => Assert.IsType<NSView>(ContentView, exactMatch: false);
        internal NSView Overlay => Assert.IsType<NSView>(Merged.Superview, exactMatch: false);
        internal NSView[] Panes => Assert.IsType<NSView>(Merged.ContentView, exactMatch: false).Subviews;
        private NSGlassEffectContainerView Merged => Assert.Single(Content.Subviews.SelectMany(static child => child.Subviews).OfType<NSGlassEffectContainerView>());

        internal NSView Pane {
            get {
                NSView pane = Assert.Single(Panes);
                Assert.Same(this, pane.Window);
                return pane;
            }
        }

        internal NSAccessibilityElement Element => Assert.IsType<NSAccessibilityElement>(Assert.Single(Pane.AccessibilityChildren ?? []), exactMatch: false);
        internal CGRect OnScreen(SKRect frame) => ConvertRectToScreen(Pane.ConvertRectToView(new CGRect(frame.Left, frame.Top, frame.Width, frame.Height), aView: null));
        internal CoveredView Covered(uint key) => new(new Key.Ordinal(key), Content.Handle);

        protected override void Dispose(bool disposing) {
            if (disposing && Handle != IntPtr.Zero) Close();
            base.Dispose(disposing);
        }
    }

    public ValueTask InitializeAsync() => new(RunAsync(static () => {
        NSApplication.Init();
        NSApplication.SharedApplication.ActivationPolicy = NSApplicationActivationPolicy.Prohibited;
    }));

    internal static Task RunAsync(Action work) => AppKitPaneHost.Main.RunAsync(() => ValueTask.FromResult(fun(work)())).AsTask();

    internal static Task CoverAsync(CGRect frame, uint key, Action<Window, AppKitPaneHost> work)
        => RunAsync(() => {
            using Window window = new(frame);
            using AppKitPaneHost host = new(TimeProvider.System);
            host.Cover([window.Covered(key)]).Run();
            work(window, host);
        });

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}
