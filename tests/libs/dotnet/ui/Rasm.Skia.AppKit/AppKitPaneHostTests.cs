using System.Globalization;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using Rasm.Testing;
using Rasm.Typography;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Skia.AppKit.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AppKitPaneHostTests {
    private static readonly Key s_pane = new Key.Ordinal(1u);
    private static readonly SKRect s_frame = SKRect.Create(20f, 24f, 100f, 60f);

    private static Atom<Seq<T>> Heard<T>(AppKitPaneHost host) where T : InputEvent {
        Atom<Seq<T>> heard = Atom(Seq<T>());
        host.Listen(signal => signal is InputEvent value && value is T input
            ? heard.SwapIO(prior => prior.Add(input)).Map(static _ => true)
            : IO.pure(value: false)).Run();
        return heard;
    }

    private static NSEvent Undo(NSWindow window)
        => NSEvent.KeyEvent(NSEventType.KeyDown, CGPoint.Empty, NSEventModifierMask.CommandKeyMask, 0d, window.WindowNumber, context: null, "z", "z", isARepeat: false, 6);

    // --- [KEYBOARD]

    [Fact]
    public Task ProtectingAnEditDisconnectsThePreviousInputMethodBeforeItsLastCallback()
        => TestHost.CoverAsync(new CGRect(25, 40, 320, 240), 3u, static (window, host) => {
            PresentedPane pane = host.Pane(s_pane, PanePlane.Above, s_frame);
            TextSelection marked = new("A🌙!", 3, 3) { Marked = Some((1, 3)) };
            TextSession editing = new(s_pane, new Key.Ordinal(2u), marked, new()) { Frame = SKRect.Create(s_frame.Size), Revision = 7 };
            Presentation shown = new([pane]) { Entering = editing };
            Atom<Seq<InputEvent.TextInput>> heard = Heard<InputEvent.TextInput>(host);
            host.Present(shown).Run();
            NSView view = window.Pane;
            AppKitTextInput prior = Assert.IsType<AppKitTextInput>(view.InputContext?.Client);
            NSRange missing = new(NSRange.NotFound, 0);
            NSRange requested = new(2, 1);
            using NSAttributedString? fragment = prior.GetAttributedSubstring(requested, out NSRange actual);
            Assert.Equal(new NSRange(1, 2), actual);
            Assert.Equal(actual, prior.MarkedRange);
            Assert.Equal("🌙", fragment?.Value);

            TextSession protectedEdit = editing with { Selection = marked.Unmarked(), Rules = new() { Secret = true }, Revision = editing.Revision + 1 };
            host.Present(shown with { Entering = protectedEdit }).Run();
            Assert.Same(view, window.Pane);
            AppKitTextInput current = Assert.IsType<AppKitTextInput>(view.InputContext?.Client);
            Assert.NotSame(prior, current);
            using NSString late = new("late");
            prior.UnmarkText();
            prior.InsertText(late, missing);
            current.SetMarkedText(late, new NSRange(0, late.Length), missing);
            Assert.Empty(heard.Value);
            Assert.All([prior, current], client => {
                Assert.False(client.HasMarkedText);
                Assert.Equal(missing, client.MarkedRange);
                using NSAttributedString? unavailable = client.GetAttributedSubstring(requested, out NSRange hidden);
                Assert.Null(unavailable);
                Assert.Equal(missing, hidden);
            });

            using NSString written = new("x");
            current.InsertText(written, missing);
            InputEvent.Inserted inserted = Assert.IsType<InputEvent.Inserted>(Assert.Single(heard.Value));
            Assert.Equal(("x", Some(s_pane), Some(editing.Field), Some(protectedEdit.Revision)), (inserted.Text, inserted.Pane, inserted.Field, inserted.Revision));
            Assert.True(inserted.Replaced.IsNone);
            Assert.False(inserted.Unmark);
        });

    [Fact]
    public Task AShortcutForTheOverlayLeavesTheNativeTextEditorAlone()
        => TestHost.RunAsync(static () => {
            using TestHost.Window window = new(new CGRect(25, 40, 400, 300));
            using NSTextView editor = new(new CGRect(20, 20, 180, 40));
            using AppKitPaneHost host = new(TimeProvider.System);
            window.Content.AddSubview(editor);
            host.Cover([window.Covered(2u)]).Run();
            host.Present(host.Pane(s_pane, PanePlane.Above, s_frame));
            Atom<Seq<InputEvent.Pressed>> presses = Heard<InputEvent.Pressed>(host);
            using NSEvent command = Undo(window);

            Assert.True(window.Overlay.PerformKeyEquivalent(command));
            InputEvent.Pressed expected = new('z') { Modifiers = KeyModifiers.Primary, Pane = s_pane };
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
            Atom<Seq<InputEvent.Pressed>> presses = Heard<InputEvent.Pressed>(host);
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
            NSView view = floating.Pane;

            host.Cover([main.Covered(2u)]).Run();
            SKRect home = SKRect.Create(30f, 20f, 80f, 40f);
            host.Present(apart with { Frame = home, Clip = home });

            Assert.Empty(floating.Content.Subviews);
            Assert.Same(view, main.Pane);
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
        => TestHost.CoverAsync(new CGRect(0, 0, 400, 300), 9u, static (window, host) => {
            PresentedPane below = host.Pane(s_pane, PanePlane.Above, s_frame);
            PresentedPane above = host.Pane(new Key.Ordinal(2u), PanePlane.Above, s_frame);
            host.Present(below, above);
            NSView[] opened = window.Panes;
            Assert.Collection(opened, pane => Assert.Same(window, pane.Window), pane => Assert.Same(window, pane.Window));

            host.Present(above, below);

            Assert.Equal(opened.Reverse(), window.Panes);
        });

    // --- [FAILURES]

    [Fact]
    public Task AFramedPlaneIsRefusedWhileTheOtherPanesAreShown()
        => TestHost.CoverAsync(new CGRect(0, 0, 320, 240), 9u, static (window, host) => {
            Expect.FailedReason(host.Present(new Presentation([
                host.Pane(s_pane, PanePlane.Framed, s_frame), host.Pane(new Key.Ordinal(2u), PanePlane.Above, s_frame),
            ])).RunSafe(), SkiaReason.Refused);

            _ = window.Pane;
        });

    // --- [ACCESSIBILITY]

    [Theory]
    [InlineData("e\u0301")]
    [InlineData("🌙")]
    public Task ProtectingTextHidesTheGraphemeUnderTheSameScreenPoint(string character)
        => TestHost.CoverAsync(new CGRect(0, 0, 320, 240), 3u, (window, host) => {
            TextSelection selection = new($"a{character}b", 1, 1 + character.Length);
            View.Text field = new(selection.Text) { Accessibility = new() { Role = AccessibilityRole.TextBox, Selection = selection } };
            PresentedPane rendered = Assert.Single(field.Renderer(host.Appearance.Run().Solved().ThrowIfFail(), s_frame.Size).ThrowIfFail().Panes);
            PresentedPane pane = rendered with { Plane = PanePlane.Above, Frame = s_frame, Clip = s_frame };
            AccessibilityNode node = Assert.Single(pane.Accessibility.Roots);
            host.Present(pane);
            NSAccessibilityElement element = window.Element;
            NSRange grapheme = new(1, character.Length);
            SKRect local = Assert.Single(node.Text().Rectangles(selection.Range));
            CGRect bounds = element.GetAccessibilityFrame(grapheme);
            CGPoint point = new(bounds.X + bounds.Width / 2, bounds.Y + bounds.Height / 2);

            Assert.Equal(window.OnScreen(local), bounds);
            Assert.Equal(bounds, element.GetAccessibilityFrame(new NSRange(2, 1)));
            Assert.Equal(grapheme, element.GetAccessibilityRange(point));
            Assert.Equal(grapheme, element.GetAccessibilityRange(2));
            Assert.Equal(character, element.GetAccessibilityString(grapheme));

            AccessibilityNode masked = node with { Properties = node.Properties with { Secret = true } };
            host.Present(pane with { Accessibility = pane.Accessibility with { Roots = [masked] } });

            Assert.Same(element, window.Element);
            Assert.Equal(default, element.GetAccessibilityRange(point));
            Assert.Equal(default, element.GetAccessibilityRange(2));
            Assert.Equal(CGRect.Empty, element.GetAccessibilityFrame(grapheme));
            Assert.Null(element.GetAccessibilityString(grapheme));
            Assert.False(element.IsAccessibilitySelectorAllowed(new Selector("accessibilityRangeForPosition:")));
        });

    [Fact]
    public Task UpdatingAnAccessibilityNodeKeepsTheNativeActionOnTheSameElement()
        => TestHost.CoverAsync(new CGRect(0, 0, 320, 240), 3u, static (window, host) => {
            Key button = new Key.Ordinal(2u);
            AccessibilityNode first = new(button, new() { Role = AccessibilityRole.Button, Label = "Start" }, [InputAction.Press], ViewPhase.Of([]), SKRect.Create(12f, 18f, 64f, 24f), []);
            PresentedPane shown = host.Pane(s_pane, PanePlane.Above, s_frame) with { Accessibility = AccessibilityTree.Empty with { Roots = [first] } };
            host.Present(shown);
            NSView surface = window.Pane;
            NSAccessibilityElement focused = window.Element;
            Atom<Seq<InputEvent>> performed = Heard<InputEvent>(host);

            AccessibilityNode next = first with { Properties = first.Properties with { Label = "Resume" } };
            host.Present(shown with { Accessibility = AccessibilityTree.Empty with { Roots = [next] } });
            NSAccessibilityElement current = window.Element;

            Assert.Same(surface, window.Pane);
            Assert.Same(focused, current);
            Assert.Equal("Resume", current.AccessibilityLabel);
            Assert.Equal(window.OnScreen(next.Frame), current.AccessibilityFrame);
            Assert.True(current.IsAccessibilitySelectorAllowed(new Selector("accessibilityPerformPress")));
            Assert.False(current.IsAccessibilitySelectorAllowed(new Selector("accessibilityPerformIncrement")));
            Assert.False(current.AccessibilityPerformIncrement());
            Assert.True(current.AccessibilityPerformPress());
            Assert.Equal(new InputEvent.Act(button, InputAction.Press) { Pane = s_pane }, Assert.Single(performed.Value));
        });

    [Fact]
    public Task ACaptionNodeTitlesTheElementItLabelsAndListsItAsTitled()
        => TestHost.CoverAsync(new CGRect(0, 0, 320, 240), 3u, static (window, host) => {
            Key caption = new Key.Ordinal(2u);
            AccessibilityNode label = new(caption, new() { Role = AccessibilityRole.Text, Value = "Width" }, [],
                ViewPhase.Of([]), SKRect.Create(12f, 18f, 64f, 20f), []);
            AccessibilityNode field = new(new Key.Ordinal(4u), new() { Role = AccessibilityRole.TextBox, LabelledBy = caption }, [],
                ViewPhase.Of([]), SKRect.Create(84f, 18f, 120f, 20f), []);

            host.Present(host.Pane(s_pane, PanePlane.Above, s_frame) with { Accessibility = AccessibilityTree.Empty with { Roots = [label, field] } });

            (NSAccessibilityElement captionElement, NSAccessibilityElement fieldElement) = window.Pane.AccessibilityChildren switch {
                [NSAccessibilityElement titling, NSAccessibilityElement titled] => (titling, titled),
                var other => throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture, $"expected the caption and its field as two elements, got {other?.Length ?? 0}")),
            };
            Assert.Same(captionElement, fieldElement.AccessibilityTitleUIElement);
            Assert.Same(fieldElement, Assert.Single(captionElement.AccessibilityServesAsTitleForUIElements ?? []));
        });
}
