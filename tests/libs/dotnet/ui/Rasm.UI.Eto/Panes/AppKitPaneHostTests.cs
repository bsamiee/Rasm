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

    [Fact]
    public Task KeyboardShortcutsLeaveTextEditorsAndOtherWindowsAlone()
        => Application.Instance.InvokeAsync(static () => {
            using AppKitPaneHost host = new(new FakeTimeProvider());
            using NSTextView editor = new(new CGRect(0, 0, 100, 40));
            using NSView surface = new(new CGRect(0, 0, 100, 40));
            using NSEvent down = NSEvent.KeyEvent(NSEventType.KeyDown, CGPoint.Empty, 0, 0d, 0, null, "z", "z", isARepeat: false, 6);

            Assert.False(host.InterceptsKey(new KeyGuardContext(down, Some<NSResponder>(editor), true)));
            Assert.False(host.InterceptsKey(new KeyGuardContext(down, Some<NSResponder>(surface), false)));
            Assert.True(host.InterceptsKey(new KeyGuardContext(down, Some<NSResponder>(surface), true)));
        });


    [Fact]
    public Task RedockingARegionReparentsItsPaneAndReleasesTheOldWindow()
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
                host.Cover(Some(main), HashMap<Key, NSView>((region, docked))).Run();
                host.Apply([new PaneChange.Moved(pane, Some(region), SKRect.Create(30f, 20f, 80f, 40f), SKRect.Create(30f, 20f, 80f, 40f), 1f)]).Run();

                Assert.Empty(Covers(torn));
                Assert.Single(Assert.Single(Covers(main)).Content.Subviews.OfType<AppKitPaneView>());
            } finally {
                host.Dispose();
                main.Close();
                torn.Close();
            }
        });
}
