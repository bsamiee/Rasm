using System.Globalization;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Testing;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Skia.AppKit.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AppKitPaneHostTests {
    private static readonly Key s_pane = new Key.Ordinal(1u);
    private static readonly SKRect s_frame = SKRect.Create(20f, 24f, 100f, 60f);

    private static Atom<Seq<HostSignal.Received>> Heard(AppKitPaneHost host, Func<InputEvent, bool> of) {
        Atom<Seq<HostSignal.Received>> heard = Atom(Seq<HostSignal.Received>());
        host.Listen(signal => signal is HostSignal.Received received && of(received.Event)
            ? heard.SwapIO(prior => prior.Add(received)).Map(static _ => true)
            : IO.pure(value: false)).Run();
        return heard;
    }

    private static NSEvent Undo(NSWindow window)
        => NSEvent.KeyEvent(NSEventType.KeyDown, CGPoint.Empty, NSEventModifierMask.CommandKeyMask, 0d, window.WindowNumber, context: null, "z", "z", isARepeat: false, 6);

    // --- [KEYBOARD]

    [Fact]
    public Task AShortcutForTheOverlayLeavesTheNativeTextEditorAlone()
        => TestHost.RunAsync(static () => {
            using TestHost.Window window = new(new CGRect(25, 40, 400, 300));
            using NSTextView editor = new(new CGRect(20, 20, 180, 40));
            using AppKitPaneHost host = new(TimeProvider.System);
            window.Content.AddSubview(editor);
            host.Cover([window.Covered(2u)]).Run();
            host.Present(host.Pane(s_pane, PanePlane.Above, s_frame));
            Atom<Seq<HostSignal.Received>> presses = Heard(host, static input => input is InputEvent.Pressed);
            using NSEvent command = Undo(window);

            Assert.True(window.Overlay.PerformKeyEquivalent(command));
            HostSignal.Received expected = new(new InputEvent.Pressed('z') { Modifiers = KeyModifiers.Primary }) { Pane = s_pane };
            Assert.Equal(expected, Assert.Single(presses.Value));
            Assert.True(window.MakeFirstResponder(editor));

            ignore(window.Overlay.PerformKeyEquivalent(command));

            Assert.Equal(expected, Assert.Single(presses.Value));
            Assert.Same(editor, window.FirstResponder);
        });

    [Fact]
    public Task AChordAtTheOverlayOfAnotherWindowIsNotSentToTheFocusedPane()
        => TestHost.RunAsync(static () => {
            using TestHost.Window main = new(new CGRect(0, 0, 400, 300));
            using TestHost.Window another = new(new CGRect(600, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            host.Cover([main.Covered(2u), another.Covered(3u)]).Run();
            host.Present(new Presentation([host.Pane(s_pane, PanePlane.Above, s_frame)]) { Focused = Some(s_pane) }).Run();
            Atom<Seq<HostSignal.Received>> presses = Heard(host, static input => input is InputEvent.Pressed);
            using NSEvent elsewhere = Undo(another);
            using NSEvent here = Undo(main);

            Assert.False(another.Overlay.PerformKeyEquivalent(elsewhere));
            Assert.True(main.Overlay.PerformKeyEquivalent(here));

            Assert.Equal(Some(s_pane), Assert.Single(presses.Value).Pane);
        });

    // --- [PLACEMENT]

    [Fact]
    public Task RedockingKeepsTheSameNativePaneAndDetachesTheAbandonedOverlay()
        => TestHost.RunAsync(static () => {
            using TestHost.Window main = new(new CGRect(0, 0, 400, 300));
            using TestHost.Window floating = new(new CGRect(600, 0, 300, 200));
            using AppKitPaneHost host = new(TimeProvider.System);
            CoveredView region = floating.Covered(2u);
            PresentedPane apart = host.Pane(s_pane, PanePlane.Above, SKRect.Create(620f, 120f, 80f, 40f)) with { Region = region.Key };
            host.Cover([main.Covered(3u), region]).Run();
            host.Present(apart);
            NSView view = Assert.Single(floating.Panes);
            Assert.Same(floating, view.Window);

            host.Cover([main.Covered(2u)]).Run();
            SKRect home = SKRect.Create(30f, 20f, 80f, 40f);
            host.Present(apart with { Frame = home, Clip = home });

            Assert.Empty(floating.Content.Subviews);
            Assert.Same(view, Assert.Single(main.Panes));
            Assert.Equal(new CGRect(home.Left, home.Top, home.Width, home.Height), main.Overlay.ConvertRectFromView(view.Frame, view.Superview));
        });

    [Fact]
    public Task PartOfACoveredViewIsReadFromItsTopLeftCorner()
        => TestHost.RunAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 400, 300));
            using AppKitPaneHost host = new(TimeProvider.System);
            Assert.False(window.Content.IsFlipped);

            host.Cover([window.Covered(2u) with { Part = Some(SKRect.Create(40f, 30f, 200f, 100f)), Occupied = [SKRect.Create(50f, 45f, 20f, 10f)] }]).Run();

            Assert.Equal(new CGRect(40, 170, 200, 100), window.Overlay.Frame);
            Assert.Equal(SKRect.Create(10f, 15f, 20f, 10f), Assert.Single(Assert.Single(host.Stage.Run().Regions).Occupied));
        });

    [Fact]
    public Task PanesStackInTheOrderTheyArePresented()
        => TestHost.RunAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 400, 300));
            using AppKitPaneHost host = new(TimeProvider.System);
            host.Cover([window.Covered(9u)]).Run();
            PresentedPane below = host.Pane(s_pane, PanePlane.Above, s_frame);
            PresentedPane above = host.Pane(new Key.Ordinal(2u), PanePlane.Above, s_frame);
            host.Present(below, above);
            NSView[] opened = window.Panes;

            host.Present(above, below);

            Assert.Equal(opened.Reverse(), window.Panes);
        });

    // --- [FAILURES]

    [Fact]
    public Task AFramedPlaneIsRefusedWhileTheOtherPanesAreShown()
        => TestHost.RunAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            host.Cover([window.Covered(9u)]).Run();

            Expect.FailedReason(host.Present(new Presentation([
                host.Pane(s_pane, PanePlane.Framed, s_frame), host.Pane(new Key.Ordinal(2u), PanePlane.Above, s_frame),
            ])).RunSafe(), SkiaReason.Refused);

            _ = Assert.Single(window.Panes);
        });

    [Fact]
    public Task APaneWhoseControlFailedIsShownWholeByTheNextPresentation()
        => TestHost.RunAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 320, 240));
            using NSTextField control = new();
            Atom<bool> ready = Atom(value: false);
            using AppKitPaneHost host = new(TimeProvider.System) {
                Native = (slot, _) => IO.lift(() => Fault.Unless(ready.Value, SkiaReason.Missing, slot).Map(_ => ((NSView)control, unitIO))),
            };
            host.Cover([window.Covered(9u)]).Run();
            SKRect slot = SKRect.Create(8f, 8f, 60f, 20f);
            Presentation shown = new([host.Pane(s_pane, PanePlane.Above, s_frame) with { Controls = HashMap((s_pane, (slot, slot))) }]);
            Expect.FailedReason(host.Present(shown).RunSafe(), SkiaReason.Missing);
            Assert.Empty(window.Panes);

            ready.Swap(static _ => true);
            host.Present(shown).Run();

            Assert.True(control.IsDescendantOf(Assert.Single(window.Panes)));
        });

    // --- [ACCESSIBILITY]

    [Fact]
    public Task UpdatingAnAccessibilityNodeKeepsTheNativeActionOnTheSameElement()
        => TestHost.RunAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key button = new Key.Ordinal(2u);
            host.Cover([window.Covered(3u)]).Run();
            AccessibilityNode first = new(button, AccessRole.Button, Accessible.Derived with { Label = "Start" }, [InputAction.Press], Styling.Phase.Of([]), SKRect.Create(12f, 18f, 64f, 24f), []);
            PresentedPane shown = host.Pane(s_pane, PanePlane.Above, s_frame) with { Spoken = AccessibilityTree.Empty with { Roots = [first] } };
            host.Present(shown);
            NSView surface = Assert.Single(window.Panes);
            NSAccessibilityElement focused = Assert.IsType<NSAccessibilityElement>(Assert.Single(surface.AccessibilityChildren ?? []), exactMatch: false);
            Atom<Seq<HostSignal.Received>> performed = Heard(host, static _ => true);

            AccessibilityNode next = first with { Spoken = first.Spoken with { Label = "Resume" } };
            host.Present(shown with { Spoken = AccessibilityTree.Empty with { Roots = [next] } });
            NSAccessibilityElement current = Assert.IsType<NSAccessibilityElement>(Assert.Single(surface.AccessibilityChildren ?? []), exactMatch: false);

            Assert.Same(focused, current);
            Assert.Equal("Resume", current.AccessibilityLabel);
            Assert.Equal(Assert.IsType<NSWindow>(surface.Window, exactMatch: false).ConvertRectToScreen(surface.ConvertRectToView(
                new CGRect(next.Frame.Left, next.Frame.Top, next.Frame.Width, next.Frame.Height), aView: null)), current.AccessibilityFrame);
            Assert.True(current.IsAccessibilitySelectorAllowed(new Selector("accessibilityPerformPress")));
            Assert.False(current.IsAccessibilitySelectorAllowed(new Selector("accessibilityPerformIncrement")));
            Assert.False(current.AccessibilityPerformIncrement());
            Assert.True(current.AccessibilityPerformPress());
            Assert.Equal(new HostSignal.Received(new InputEvent.Perform(InputAction.Press, new EventTarget.Element(button))) { Pane = s_pane }, Assert.Single(performed.Value));
        });

    [Fact]
    public Task ACaptionNodeTitlesTheElementItLabelsAndListsItAsTitled()
        => TestHost.RunAsync(static () => {
            using TestHost.Window window = new(new CGRect(0, 0, 320, 240));
            using AppKitPaneHost host = new(TimeProvider.System);
            Key caption = new Key.Ordinal(2u);
            host.Cover([window.Covered(3u)]).Run();
            AccessibilityNode label = new(caption, AccessRole.Text, Accessible.Derived with { Value = Some<AccessValue>(new AccessValue.Text("Width")) }, [],
                Styling.Phase.Of([]), SKRect.Create(12f, 18f, 64f, 20f), []);
            AccessibilityNode field = new(new Key.Ordinal(4u), AccessRole.TextBox, Accessible.Derived with { LabelledBy = caption }, [],
                Styling.Phase.Of([]), SKRect.Create(84f, 18f, 120f, 20f), []);

            host.Present(host.Pane(s_pane, PanePlane.Above, s_frame) with { Spoken = AccessibilityTree.Empty with { Roots = [label, field] } });

            (NSAccessibilityElement Caption, NSAccessibilityElement Field) spoken = Assert.Single(window.Panes).AccessibilityChildren switch {
                [NSAccessibilityElement titling, NSAccessibilityElement titled] => (titling, titled),
                var other => throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture, $"expected the caption and its field as two elements, got {other?.Length ?? 0}")),
            };
            Assert.Same(spoken.Caption, spoken.Field.AccessibilityTitleUIElement);
            Assert.Same(spoken.Field, Assert.Single(spoken.Caption.AccessibilityServesAsTitleForUIElements ?? []));
        });
}
