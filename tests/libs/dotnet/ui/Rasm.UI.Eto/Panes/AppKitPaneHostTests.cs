using Eto.Forms;
using Rasm.Testing;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

public sealed class AppKitPaneHostTests {
    [Fact]
    public Task AShortcutForTheOverlayLeavesTheNativeTextEditorAlone()
        => Application.Instance.InvokeAsync(static () => {
            using NSWindow window = CoveredWindow(new CGRect(25, 40, 400, 300));
            using NSTextView editor = new(new CGRect(20, 20, 180, 40));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            Key region = new Key.Ordinal(2u);
            NSView covered = window.ContentView!;
            covered.AddSubview(editor);
            host.Cover(Some(window), HashMap<Key, NSView>((region, covered))).Run();
            host.Apply([new PaneChange.Opened(pane, PanePlane.Above)]).Run();
            NSView overlay = Overlay(window);
            Atom<Seq<HostSignal.Received>> presses = Atom(Seq<HostSignal.Received>());
            host.Listen(signal => signal is HostSignal.Received { Event: InputEvent.Pressed } received
                ? presses.SwapIO(prior => prior.Add(received)).Map(static _ => true)
                : IO.pure(false)).Run();
            using NSEvent command = NSEvent.KeyEvent(NSEventType.KeyDown, CGPoint.Empty, NSEventModifierMask.CommandKeyMask, 0d, window.WindowNumber,
                null, "z", "z", false, 6);

            Assert.True(overlay.PerformKeyEquivalent(command));
            HostSignal.Received expected = new(pane, new InputEvent.Pressed('z') { Modifiers = KeyModifiers.Primary });
            Assert.Equal(expected, Assert.Single(presses.Value));
            Assert.True(window.MakeFirstResponder(editor));
            Assert.Same(editor, window.FirstResponder);

            ignore(overlay.PerformKeyEquivalent(command));

            Assert.Equal(expected, Assert.Single(presses.Value));
            Assert.Same(editor, window.FirstResponder);
        });

    [Fact]
    public Task AnOverlayInAnotherWindowDoesNotSendAKeyToTheActivePane()
        => Application.Instance.InvokeAsync(static () => {
            using NSWindow main = CoveredWindow(new CGRect(0, 0, 400, 300));
            using NSWindow another = CoveredWindow(new CGRect(600, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            host.Cover(Some(main), HashMap<Key, NSView>(
                (new Key.Ordinal(2u), main.ContentView!),
                (new Key.Ordinal(3u), another.ContentView!))).Run();
            host.Apply([new PaneChange.Opened(pane, PanePlane.Above)]).Run();
            Atom<Seq<HostSignal.Received>> received = Atom(Seq<HostSignal.Received>());
            host.Listen(signal => signal is HostSignal.Received { Event: InputEvent.Pressed } pressed
                ? received.SwapIO(prior => prior.Add(pressed)).Map(static _ => true)
                : IO.pure(false)).Run();
            using NSEvent command = NSEvent.KeyEvent(NSEventType.KeyDown, CGPoint.Empty, NSEventModifierMask.CommandKeyMask, 0d, another.WindowNumber,
                null, "z", "z", false, 6);

            ignore(Overlay(another).PerformKeyEquivalent(command));

            Assert.Empty(received.Value);
        });

    [Fact]
    public Task RedockingKeepsTheSameNativePaneAndDetachesTheAbandonedOverlay()
        => Application.Instance.InvokeAsync(static () => {
            using NSWindow main = CoveredWindow(new CGRect(0, 0, 400, 300));
            using NSWindow floating = CoveredWindow(new CGRect(600, 0, 300, 200));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key region = new Key.Ordinal(2u);
            Key pane = new Key.Ordinal(3u);
            NSView docked = main.ContentView!;
            NSView torn = floating.ContentView!;
            host.Cover(Some(main), HashMap<Key, NSView>((new Key.Ordinal(1u), docked), (region, torn))).Run();
            SKRect apart = SKRect.Create(620f, 120f, 80f, 40f);
            host.Apply([new PaneChange.Opened(pane, PanePlane.Above), new PaneChange.Moved(pane, Some(region), apart, apart, 1f)]).Run();

            AppKitPaneView view = Assert.Single(Overlay(floating).Content.Subviews.OfType<AppKitPaneView>());
            Assert.Same(floating, view.Window);
            host.Cover(Some(main), HashMap<Key, NSView>((region, docked))).Run();
            SKRect home = SKRect.Create(30f, 20f, 80f, 40f);
            host.Apply([new PaneChange.Moved(pane, Some(region), home, home, 1f)]).Run();

            Assert.Empty(torn.Subviews.OfType<AppKitHostView>());
            Assert.Same(main, view.Window);
            Assert.Equal(new CGRect(home.Left, home.Top, home.Width, home.Height), Overlay(main).ConvertRectFromView(view.Frame, view.Superview));
        });

    [Fact]
    public Task UpdatingAnAccessibilityNodeKeepsTheNativeActionOnTheSameElement()
        => Application.Instance.InvokeAsync(static () => {
            using NSWindow window = CoveredWindow(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            Key button = new Key.Ordinal(2u);
            host.Cover(Some(window), HashMap<Key, NSView>((new Key.Ordinal(3u), window.ContentView!))).Run();
            AccessibilityNode first = new(button, AccessRole.Button, Accessible.Derived with { Label = "Start" }, [Act.Press], Phase.Of([]),
                SKRect.Create(12f, 18f, 64f, 24f), []);
            host.Apply([
                new PaneChange.Opened(pane, PanePlane.Above),
                new PaneChange.Spoken(pane, AccessibilityTree.Empty with { Roots = [first] }, []),
            ]).Run();
            NSView surface = Assert.Single(Overlay(window).Content.Subviews.OfType<AppKitPaneView>());
            NSAccessibilityElement focused = Assert.IsAssignableFrom<NSAccessibilityElement>(Assert.Single(surface.AccessibilityChildren!));
            Atom<Seq<HostSignal.Received>> performed = Atom(Seq<HostSignal.Received>());
            host.Listen(signal => signal is HostSignal.Received received
                ? performed.SwapIO(prior => prior.Add(received)).Map(static _ => true)
                : IO.pure(false)).Run();

            AccessibilityNode next = first with { Spoken = first.Spoken with { Label = "Resume" } };
            host.Apply([new PaneChange.Spoken(pane, AccessibilityTree.Empty with { Roots = [next] }, [])]).Run();
            NSAccessibilityElement current = Assert.IsAssignableFrom<NSAccessibilityElement>(Assert.Single(surface.AccessibilityChildren!));

            Assert.Same(focused, current);
            Assert.Equal("Resume", current.AccessibilityLabel);
            Assert.True(current.AccessibilityPerformPress());
            Assert.Equal(new HostSignal.Received(pane, new InputEvent.Perform(Act.Press, new Target.Element(button))), Assert.Single(performed.Value));
        });

    [Fact]
    public Task AFramedPlaneIsRefusedWithoutOpeningAnAppKitPane()
        => Application.Instance.InvokeAsync(static () => {
            using NSWindow window = CoveredWindow(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            host.Cover(Some(window), HashMap<Key, NSView>((new Key.Ordinal(2u), window.ContentView!))).Run();

            Expect.FailedReason(host.Apply([new PaneChange.Opened(pane, PanePlane.Framed)]).RunSafe(), UIReason.Refused);
            Expect.FailedReason(host.Apply([new PaneChange.Closed(pane)]).RunSafe(), UIReason.Missing);
            Assert.Empty(Overlay(window).Content.Subviews);
        });

    [Fact]
    public Task FocusingAnUnopenedAppKitPaneReportsTheMissingPane()
        => Application.Instance.InvokeAsync(static () => {
            using AppKitPaneHost host = new(TimeProvider.System);
            Key missing = new Key.Ordinal(7u);

            Assert.Equal(missing, Expect.FailedReason(host.Apply([new PaneChange.Focused(Some(missing))]).RunSafe(), UIReason.Missing).Subject);
        });

    private static NSWindow CoveredWindow(CGRect frame) {
        NSWindow window = new(frame, NSWindowStyle.Borderless, NSBackingStore.Buffered, deferCreation: false);
        window.ReleaseWhenClosed(value: false);
        return window;
    }

    private static AppKitHostView Overlay(NSWindow window) => Assert.Single(window.ContentView!.Subviews.OfType<AppKitHostView>());
}
