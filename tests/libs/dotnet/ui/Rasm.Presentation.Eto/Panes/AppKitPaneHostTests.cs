using System.Globalization;
using Eto.Forms;
using ObjCRuntime;
using Rasm.Testing;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Eto.Panes;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Presentation.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AppKitPaneHostTests {

    // --- [KEYBOARD]

    [Fact]
    public Task AShortcutForTheOverlayLeavesTheNativeTextEditorAlone()
        => Application.Instance.InvokeAsync(static () => {
            using TestHost.Window window = new(new CGRect(25, 40, 400, 300));
            using NSTextView editor = new(new CGRect(20, 20, 180, 40));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            Key region = new Key.Ordinal(2u);
            NSView covered = Assert.IsType<NSView>(window.ContentView, exactMatch: false);
            covered.AddSubview(editor);
            host.Cover(Some<NSWindow>(window), HashMap((region, covered))).Run();
            host.Apply([new PaneChange.Opened(pane, PanePlane.Above)]).Run();
            NSView overlay = Assert.IsType<NSView>(TestHost.Overlay(window).Superview, exactMatch: false);
            Atom<Seq<HostSignal.Received>> presses = Atom(Seq<HostSignal.Received>());
            host.Listen(signal => signal is HostSignal.Received { Event: InputEvent.Pressed } received
                ? presses.SwapIO(prior => prior.Add(received)).Map(static _ => true)
                : IO.pure(value: false)).Run();
            using NSEvent command = NSEvent.KeyEvent(NSEventType.KeyDown, CGPoint.Empty, NSEventModifierMask.CommandKeyMask, 0d, window.WindowNumber,
                context: null, "z", "z", isARepeat: false, 6);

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
    public Task AChordAtTheOverlayOfAnotherWindowIsNotSentToTheFocusedPane()
        => Application.Instance.InvokeAsync(static () => {
            using TestHost.Window main = new(new CGRect(0, 0, 400, 300));
            using TestHost.Window another = new(new CGRect(600, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            host.Cover(Some<NSWindow>(main), HashMap<Key, NSView>(
                (new Key.Ordinal(2u), Assert.IsType<NSView>(main.ContentView, exactMatch: false)),
                (new Key.Ordinal(3u), Assert.IsType<NSView>(another.ContentView, exactMatch: false)))).Run();
            host.Apply([new PaneChange.Opened(pane, PanePlane.Above), new PaneChange.Focused(Some(pane))]).Run();
            Atom<Seq<HostSignal.Received>> received = Atom(Seq<HostSignal.Received>());
            host.Listen(signal => signal is HostSignal.Received { Event: InputEvent.Pressed } pressed
                ? received.SwapIO(prior => prior.Add(pressed)).Map(static _ => true)
                : IO.pure(value: false)).Run();
            using NSEvent elsewhere = NSEvent.KeyEvent(NSEventType.KeyDown, CGPoint.Empty, NSEventModifierMask.CommandKeyMask, 0d, another.WindowNumber,
                context: null, "z", "z", isARepeat: false, 6);
            using NSEvent here = NSEvent.KeyEvent(NSEventType.KeyDown, CGPoint.Empty, NSEventModifierMask.CommandKeyMask, 0d, main.WindowNumber,
                context: null, "z", "z", isARepeat: false, 6);

            Assert.False(Assert.IsType<NSView>(TestHost.Overlay(another).Superview, exactMatch: false).PerformKeyEquivalent(elsewhere));
            Assert.True(Assert.IsType<NSView>(TestHost.Overlay(main).Superview, exactMatch: false).PerformKeyEquivalent(here));

            Assert.Equal(pane, Assert.Single(received.Value).Pane);
        });

    // --- [DOCKING]

    [Fact]
    public Task RedockingKeepsTheSameNativePaneAndDetachesTheAbandonedOverlay()
        => Application.Instance.InvokeAsync(static () => {
            using TestHost.Window main = new(new CGRect(0, 0, 400, 300));
            using TestHost.Window floating = new(new CGRect(600, 0, 300, 200));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key region = new Key.Ordinal(2u);
            Key pane = new Key.Ordinal(3u);
            NSView docked = Assert.IsType<NSView>(main.ContentView, exactMatch: false);
            NSView torn = Assert.IsType<NSView>(floating.ContentView, exactMatch: false);
            host.Cover(Some<NSWindow>(main), HashMap((new Key.Ordinal(1u), docked), (region, torn))).Run();
            SKRect apart = SKRect.Create(620f, 120f, 80f, 40f);
            host.Apply([new PaneChange.Opened(pane, PanePlane.Above), new PaneChange.Moved(pane, Some(region), apart, apart, 1f)]).Run();

            NSView view = Assert.Single(Assert.IsType<NSView>(TestHost.Overlay(floating).ContentView, exactMatch: false).Subviews);
            Assert.Same(floating, view.Window);
            host.Cover(Some<NSWindow>(main), HashMap((region, docked))).Run();
            SKRect home = SKRect.Create(30f, 20f, 80f, 40f);
            host.Apply([new PaneChange.Moved(pane, Some(region), home, home, 1f)]).Run();

            Assert.Empty(torn.Subviews);
            Assert.Same(main, view.Window);
            Assert.Equal(new CGRect(home.Left, home.Top, home.Width, home.Height),
                Assert.IsType<NSView>(TestHost.Overlay(main).Superview, exactMatch: false).ConvertRectFromView(view.Frame, view.Superview));
        });

    // --- [ACCESSIBILITY]

    [Fact]
    public Task UpdatingAnAccessibilityNodeKeepsTheNativeActionOnTheSameElement()
        => Application.Instance.InvokeAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            Key button = new Key.Ordinal(2u);
            host.Cover(Some<NSWindow>(window), HashMap<Key, NSView>((new Key.Ordinal(3u), Assert.IsType<NSView>(window.ContentView, exactMatch: false)))).Run();
            AccessibilityNode first = new(button, AccessRole.Button, Accessible.Derived with { Label = "Start" }, [Act.Press], Presentation.Styling.Phase.Of([]),
                SKRect.Create(12f, 18f, 64f, 24f), []);
            host.Apply([
                new PaneChange.Opened(pane, PanePlane.Above),
                new PaneChange.Spoken(pane, AccessibilityTree.Empty with { Roots = [first] }, []),
            ]).Run();
            NSView surface = Assert.Single(Assert.IsType<NSView>(TestHost.Overlay(window).ContentView, exactMatch: false).Subviews);
            NSAccessibilityElement focused = Assert.IsType<NSAccessibilityElement>(
                Assert.Single(surface.AccessibilityChildren ?? []), exactMatch: false);
            Atom<Seq<HostSignal.Received>> performed = Atom(Seq<HostSignal.Received>());
            host.Listen(signal => signal is HostSignal.Received received
                ? performed.SwapIO(prior => prior.Add(received)).Map(static _ => true)
                : IO.pure(value: false)).Run();

            AccessibilityNode next = first with { Spoken = first.Spoken with { Label = "Resume" } };
            host.Apply([new PaneChange.Spoken(pane, AccessibilityTree.Empty with { Roots = [next] }, [])]).Run();
            NSAccessibilityElement current = Assert.IsType<NSAccessibilityElement>(
                Assert.Single(surface.AccessibilityChildren ?? []), exactMatch: false);

            Assert.Same(focused, current);
            Assert.Equal("Resume", current.AccessibilityLabel);
            Assert.Equal(Assert.IsType<NSWindow>(surface.Window, exactMatch: false).ConvertRectToScreen(surface.ConvertRectToView(
                new CGRect(next.Frame.Left, next.Frame.Top, next.Frame.Width, next.Frame.Height), aView: null)), current.AccessibilityFrame);
            Assert.True(current.IsAccessibilitySelectorAllowed(new Selector("accessibilityPerformPress")));
            Assert.False(current.IsAccessibilitySelectorAllowed(new Selector("accessibilityPerformIncrement")));
            Assert.False(current.AccessibilityPerformIncrement());
            Assert.True(current.AccessibilityPerformPress());
            Assert.Equal(new HostSignal.Received(pane, new InputEvent.Perform(Act.Press, new Target.Element(button))), Assert.Single(performed.Value));
        });

    [Fact]
    public Task ACaptionNodeTitlesTheElementItLabelsAndListsItAsTitled()
        => Application.Instance.InvokeAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            Key caption = new Key.Ordinal(2u);
            host.Cover(Some<NSWindow>(window), HashMap<Key, NSView>((new Key.Ordinal(3u), Assert.IsType<NSView>(window.ContentView, exactMatch: false)))).Run();
            AccessibilityNode label = new(caption, AccessRole.Text, Accessible.Derived with { Value = Some<AccessValue>(new AccessValue.Text("Width")) }, [],
                Presentation.Styling.Phase.Of([]), SKRect.Create(12f, 18f, 64f, 20f), []);
            AccessibilityNode field = new(new Key.Ordinal(4u), AccessRole.TextBox, Accessible.Derived with { LabelledBy = caption }, [],
                Presentation.Styling.Phase.Of([]), SKRect.Create(84f, 18f, 120f, 20f), []);

            host.Apply([
                new PaneChange.Opened(pane, PanePlane.Above),
                new PaneChange.Spoken(pane, AccessibilityTree.Empty with { Roots = [label, field] }, []),
            ]).Run();

            (NSAccessibilityElement Caption, NSAccessibilityElement Field) spoken
                = Assert.Single(Assert.IsType<NSView>(TestHost.Overlay(window).ContentView, exactMatch: false).Subviews).AccessibilityChildren switch {
                    [NSAccessibilityElement titling, NSAccessibilityElement titled] => (titling, titled),
                    var other => throw FailException.ForFailure(
                        string.Create(CultureInfo.InvariantCulture, $"expected the caption and its field as two elements, got {other?.Length ?? 0}")),
                };
            Assert.Same(spoken.Caption, spoken.Field.AccessibilityTitleUIElement);
            Assert.Same(spoken.Field, Assert.Single(spoken.Caption.AccessibilityServesAsTitleForUIElements ?? []));
        });

    // --- [PLACEMENT]

    [Fact]
    public Task AFramedPlaneIsRefusedWithoutOpeningAnAppKitPane()
        => Application.Instance.InvokeAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key pane = new Key.Ordinal(1u);
            host.Cover(Some<NSWindow>(window), HashMap<Key, NSView>((new Key.Ordinal(2u), Assert.IsType<NSView>(window.ContentView, exactMatch: false)))).Run();

            Expect.FailedReason(host.Apply([new PaneChange.Opened(pane, PanePlane.Framed)]).RunSafe(), PresentationReason.Refused);
            Expect.FailedReason(host.Apply([new PaneChange.Closed(pane)]).RunSafe(), PresentationReason.Missing);
            Assert.Empty(Assert.IsType<NSView>(TestHost.Overlay(window).ContentView, exactMatch: false).Subviews);
        });
}
