using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AppKitPaneHostTests {

    // --- [FIXTURES]

    private static (NSWindow Window, NSView View) Windowed(CGRect frame) {
        NSWindow window = new(frame, NSWindowStyle.Borderless, NSBackingStore.Buffered, deferCreation: true);
        NSView content = new(new CGRect(CGPoint.Empty, frame.Size));
        NSView view = new(new CGRect(CGPoint.Empty, frame.Size));
        window.ReleaseWhenClosed(value: false);
        window.ContentView = content;
        content.AddSubview(view);
        return (window, view);
    }

    private static Seq<AppKitHostView> Covers(NSWindow window) => toSeq(window.ContentView?.Subviews ?? []).Choose(static view => Optional(view as AppKitHostView));

    // --- [COVERS]

    [Fact]
    public Task EachWindowTakesOneCoverAndSeatsThePanesOfItsRegions()
        => Application.Instance.InvokeAsync(static () => {
            AppKitPaneHost host = new(new FakeTimeProvider());
            (NSWindow main, NSView docked) = Windowed(new CGRect(0, 0, 400, 300));
            (NSWindow torn, NSView floating) = Windowed(new CGRect(600, 0, 300, 200));
            Key region = new Key.Ordinal(2u);
            Key.Named pane = new("tools");
            try {
                host.Cover(Some(main), HashMap<Key, NSView>((new Key.Ordinal(1u), docked), (region, floating))).Run();
                host.Apply([
                    new PaneChange.Opened(pane, PanePlane.Above),
                    new PaneChange.Moved(pane, Some(region), SKRect.Create(620f, 20f, 80f, 40f), SKRect.Create(620f, 20f, 80f, 40f), 1f),
                ]).Run();

                AppKitHostView home = Assert.Single(Covers(main));
                AppKitHostView apart = Assert.Single(Covers(torn));
                Assert.Empty(home.Content.Subviews.OfType<AppKitPaneView>());
                Assert.Single(apart.Content.Subviews.OfType<AppKitPaneView>());
            } finally {
                host.Dispose();
                main.Close();
                torn.Close();
            }
        });
}
