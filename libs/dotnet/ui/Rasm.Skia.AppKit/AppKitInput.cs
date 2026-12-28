using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Typography;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

[Register]
internal sealed class AppKitTextInput : NSObject, INSTextInputClient {
    private static readonly HashMap<string, (ConsoleKey Ltr, ConsoleKey Rtl, KeyModifiers Modifiers)> s_navigation =
        toHashMap(Seq<(ConsoleKey Ltr, ConsoleKey Rtl, KeyModifiers Modifiers, Seq<string> Selectors)>(
            (ConsoleKey.LeftArrow, ConsoleKey.LeftArrow, KeyModifiers.None, ["moveLeft"]),
            (ConsoleKey.RightArrow, ConsoleKey.RightArrow, KeyModifiers.None, ["moveRight"]),
            (ConsoleKey.LeftArrow, ConsoleKey.RightArrow, KeyModifiers.None, ["moveBackward"]),
            (ConsoleKey.RightArrow, ConsoleKey.LeftArrow, KeyModifiers.None, ["moveForward"]),
            (ConsoleKey.UpArrow, ConsoleKey.UpArrow, KeyModifiers.None, ["moveUp"]),
            (ConsoleKey.DownArrow, ConsoleKey.DownArrow, KeyModifiers.None, ["moveDown"]),
            (ConsoleKey.LeftArrow, ConsoleKey.LeftArrow, KeyModifiers.Option, ["moveWordLeft"]),
            (ConsoleKey.RightArrow, ConsoleKey.RightArrow, KeyModifiers.Option, ["moveWordRight"]),
            (ConsoleKey.LeftArrow, ConsoleKey.RightArrow, KeyModifiers.Option, ["moveWordBackward"]),
            (ConsoleKey.RightArrow, ConsoleKey.LeftArrow, KeyModifiers.Option, ["moveWordForward"]),
            (ConsoleKey.LeftArrow, ConsoleKey.LeftArrow, KeyModifiers.Primary, ["moveToLeftEndOfLine"]),
            (ConsoleKey.RightArrow, ConsoleKey.RightArrow, KeyModifiers.Primary, ["moveToRightEndOfLine"]),
            (ConsoleKey.Home, ConsoleKey.Home, KeyModifiers.None, ["moveToBeginningOfLine"]),
            (ConsoleKey.End, ConsoleKey.End, KeyModifiers.None, ["moveToEndOfLine"]),
            (ConsoleKey.UpArrow, ConsoleKey.UpArrow, KeyModifiers.Option, ["moveParagraphBackward"]),
            (ConsoleKey.DownArrow, ConsoleKey.DownArrow, KeyModifiers.Option, ["moveParagraphForward"]),
            (ConsoleKey.UpArrow, ConsoleKey.UpArrow, KeyModifiers.Primary, ["moveToBeginningOfDocument"]),
            (ConsoleKey.DownArrow, ConsoleKey.DownArrow, KeyModifiers.Primary, ["moveToEndOfDocument"]),
            (ConsoleKey.PageUp, ConsoleKey.PageUp, KeyModifiers.None, ["pageUp"]),
            (ConsoleKey.PageDown, ConsoleKey.PageDown, KeyModifiers.None, ["pageDown"]))
            .Bind(entry => entry.Selectors.Bind(name => Seq(
                ($"{name}:", (entry.Ltr, entry.Rtl, entry.Modifiers)),
                ($"{name}AndModifySelection:", (entry.Ltr, entry.Rtl, entry.Modifiers | KeyModifiers.Shift))))));

    private readonly Option<(NSView Pane, Func<InputEvent, bool> Sent, Func<NSEvent, bool> Struck)> _held;
    private bool _settled;

    internal Option<TextSession> Session { get; private set; }

    public NSString[] ValidAttributesForMarkedText { get; }

    internal AppKitTextInput(NSView pane, TextSession session, Func<InputEvent, bool> sent, Func<NSEvent, bool> struck) {
        (_held, Session) = ((pane, sent, struck), session);
        ValidAttributesForMarkedText = [
            NSStringAttributeKey.MarkedClauseSegment,
            NSStringAttributeKey.UnderlineStyle,
            NSStringAttributeKey.UnderlineColor,
            NSStringAttributeKey.BackgroundColor,
        ];
    }

    internal AppKitTextInput(NativeHandle handle) : base(handle) => ValidAttributesForMarkedText = [];

    internal bool Followed(TextSession next) {
        bool dropped = !_settled && Session.Exists(static held => held.IsComposing) && !next.IsComposing;
        Session = next;
        return dropped;
    }

    internal void Detached() => (Session, _settled) = (None, false);

    // --- [RANGES]

    public NSRange SelectedRange => Session.Map(static held => Ranged(held.Selection.Range)).IfNone(Ranged((0, 0)));

    public NSRange MarkedRange => Session.Bind(static held => held.Selection.Marked).Map(Ranged).IfNone(new NSRange(NSRange.NotFound, 0));

    public bool HasMarkedText => Session.Exists(static held => held.Selection.HasMarkedText);

    public NSAttributedString? GetAttributedSubstring(NSRange proposedRange, out NSRange actualRange) {
        Option<(NSRange Range, string Text)> content =
            from held in Session
            where !held.Rules.Secret
            from span in Within(proposedRange, held.Selection.Text)
            select (Ranged(span), held.Selection.Text[span.Start..span.End]);
        actualRange = content.Map(static held => held.Range).IfNone(new NSRange(NSRange.NotFound, 0));
        return content.Match<NSAttributedString?>(Some: static held => new NSAttributedString(held.Text), None: static () => null);
    }

    public CGRect GetFirstRect(NSRange characterRange, out NSRange actualRange) {
        Option<(NSRange Range, CGRect Rect)> placed =
            from session in Session
            from span in Within(characterRange, session.Selection.Text)
            let end = session.Geometry.Map(geo => geo.LineRange(span.Start, session.AffinityAt(span.Start)).End).Filter(last => last > span.Start).Fold(span.End, int.Min)
            from screened in ToScreen(session.FirstLine(span.Start, end))
            select (Range: Ranged((span.Start, end)), Rect: screened);
        actualRange = placed.Map(static held => held.Range).IfNone(new NSRange(NSRange.NotFound, 0));
        return placed.Map(static held => held.Rect).IfNone(CGRect.Empty);
    }

    public nuint GetCharacterIndex(CGPoint point)
        => (from session in Session
            where !session.Rules.Secret
            from local in FromScreen(point)
            from index in session.Geometry.Bind(geo => geo.CharacterAt(local))
            select (nuint)index).IfNone((nuint)NSRange.NotFound);

    [Export("baselineDeltaForCharacterAtIndex:")]
    public NFloat GetBaselineDelta(nuint charIndex)
        => (from session in Session
            from geo in session.Geometry
            let offset = (int)nuint.Min(charIndex, (nuint)session.Selection.Length)
            let caret = geo.CaretAt(offset, session.Selection.Affinity)
            select (NFloat)float.Max(0f, caret.Primary.Bottom - caret.Baseline)).IfNone((NFloat)0);

    [Export("fractionOfDistanceThroughGlyphForPoint:")]
    public NFloat GetFractionOfDistanceThroughGlyph(CGPoint point)
        => (from session in Session
            where !session.Rules.Secret
            from geo in session.Geometry
            from local in FromScreen(point)
            from character in geo.CharacterAt(local)
            let glyph = geo.CharacterBounds(character)
            select glyph.Width > 0f
                ? (NFloat)float.Clamp((local.X - glyph.Left) / glyph.Width, 0f, 1f)
                : (NFloat)(geo.CaretAt(local).Exists(caret => caret.Offset > character) ? 1f : 0f)).IfNone((NFloat)0);

    [Export("drawsVerticallyForCharacterAtIndex:")]
    public bool DrawsVertically(nuint charIndex) => false;

    [Export("unionRectInVisibleSelectedRange")]
    public CGRect UnionRectInVisibleSelectedRange
        => (from session in Session
            from held in _held
            let range = session.Selection.Range
            let rects = session.Geometry.Map(geo => geo.SelectionRects(range.Start, range.End)).IfNone([session.Frame])
            from combined in rects.Head.Map(first => rects.Tail.Fold(first, SKRect.Union))
            let visible = held.Pane.VisibleRect()
            let clipped = SKRect.Intersect(combined, SKRect.Create((float)visible.X, (float)visible.Y, (float)visible.Width, (float)visible.Height))
            where !clipped.IsEmpty
            from screened in ToScreen(clipped)
            select screened).IfNone(CGRect.Empty);

    [Export("documentVisibleRect")]
    public CGRect DocumentVisibleRect
        => (from held in _held
            let visible = held.Pane.VisibleRect()
            from screened in ToScreen(SKRect.Create((float)visible.X, (float)visible.Y, (float)visible.Width, (float)visible.Height))
            select screened).IfNone(CGRect.Empty);

    private Option<CGRect> ToScreen(SKRect paneRect)
        => from held in _held
           from window in Optional(held.Pane.Window)
           select window.ConvertRectToScreen(held.Pane.ConvertRectToView(new CGRect(paneRect.Left, paneRect.Top, paneRect.Width, paneRect.Height), aView: null));

    private Option<SKPoint> FromScreen(CGPoint screenPoint)
        => from held in _held
           from window in Optional(held.Pane.Window)
           let local = held.Pane.ConvertPointFromView(window.ConvertPointFromScreen(screenPoint), aView: null)
           select new SKPoint((float)local.X, (float)local.Y);

    private static Option<(int Start, int End)> Within(NSRange range, string text)
        => range.Location >= 0 && range.Location <= text.Length && range.Length >= 0
            ? Some(TextSelection.ClampRange(text, (int)range.Location, (int)(range.Location + nint.Min(range.Length, text.Length - range.Location))))
            : None;

    private static NSRange Ranged((int Start, int End) range) => new(range.Start, range.End - range.Start);

    // --- [EDITS]

    public void InsertText(NSObject text, NSRange replacementRange)
        => (from session in Session
            where !session.ReadOnly
            from written in Written(text)
            select session.Stamp(new InputEvent.Inserted(written) {
                Replaced = Within(replacementRange, session.Selection.Text),
                Unmark = session.IsComposing,
                Modifiers = NSEvent.CurrentModifierFlags.KeyModifiers,
            })).Iter(Settled);

    public void SetMarkedText(NSObject text, NSRange selectedRange, NSRange replacementRange)
        => ignore(from session in Session
                  where !session.ReadOnly && !session.Rules.Secret
                  from written in Written(text)
                  let selected = Within(selectedRange, written).IfNone((written.Length, written.Length))
                  let clauses = Clauses(text, written.Length, selected)
                  let affinity = selected.End == written.Length && written.Length > 0 ? CaretAffinity.Trailing : CaretAffinity.Leading
                  select Sent(session.Stamp(new InputEvent.Composed(new TextSelection(written, selected.Start, selected.End) {
                      Clauses = clauses,
                      Affinity = affinity,
                  }) {
                      Replaced = Within(replacementRange, session.Selection.Text),
                      Modifiers = NSEvent.CurrentModifierFlags.KeyModifiers,
                  })));

    public void UnmarkText()
        => Session.Filter(static held => !held.ReadOnly && held.IsComposing)
            .Map(static session => session.Stamp(new InputEvent.Inserted("") { Unmark = true })).Iter(Settled);

    private void Settled(InputEvent input) {
        _settled = true;
        try {
            _ = Sent(input);
        } finally {
            _settled = false;
        }
    }

    [Export("doCommandBySelector:")]
    public void Commanded(Selector selector) {
        bool handled = Session.Exists(session => DispatchedSelector(session, selector.Name));
        if (!handled) {
            _held.Iter(static held => Optional(NSApplication.SharedApplication.CurrentEvent)
                .Filter(static pressed => pressed.Type is NSEventType.KeyDown)
                .Iter(pressed => ignore(held.Struck(pressed))));
        }
    }

    private bool DispatchedSelector(TextSession session, string name)
        => s_navigation.Find(name).Match(
            Some: command => Pressed(session.Geometry.Exists(geo => geo.CaretAt(session.Selection.Focus, session.Selection.Affinity).IsRtl)
                ? command.Rtl : command.Ltr, command.Modifiers),
            None: () => Command(session, name, editable: !session.ReadOnly));

    private bool Pressed(ConsoleKey key, KeyModifiers modifiers = KeyModifiers.None)
        => Sent(new InputEvent.Pressed(key) { Modifiers = modifiers });

    private bool Command(TextSession session, string name, bool editable) {
        int caret = session.Selection.Focus;
        (int first, int last) = TextBoundaries.ParagraphAt(session.Selection.Text, caret);
        return name switch {
            "scrollPageUp:" => Pressed(ConsoleKey.PageUp),
            "scrollPageDown:" => Pressed(ConsoleKey.PageDown),
            "moveToBeginningOfParagraph:" => Moved(session, first, ConsoleKey.Home),
            "moveToBeginningOfParagraphAndModifySelection:" => Moved(session, first, ConsoleKey.Home, extends: true),
            "moveToEndOfParagraph:" => Moved(session, last, ConsoleKey.End),
            "moveToEndOfParagraphAndModifySelection:" => Moved(session, last, ConsoleKey.End, extends: true),
            "deleteBackward:" or "deleteBackwardByDecomposingPreviousCharacter:" when editable => Pressed(ConsoleKey.Backspace),
            "deleteForward:" when editable => Pressed(ConsoleKey.Delete),
            "deleteWordBackward:" when editable => Pressed(ConsoleKey.Backspace, KeyModifiers.Option),
            "deleteWordForward:" when editable => Pressed(ConsoleKey.Delete, KeyModifiers.Option),
            "deleteToBeginningOfLine:" when editable => Pressed(ConsoleKey.Backspace, KeyModifiers.Primary),
            "deleteToBeginningOfParagraph:" when editable => Deleted(session, (first, caret)),
            "deleteToEndOfLine:" when editable => Deleted(session, (caret, session.Geometry.Map(geo => geo.LineRange(caret, session.AffinityAt(caret)).End).IfNone(last))),
            "deleteToEndOfParagraph:" when editable => Deleted(session, (caret, int.Max(last, int.Min(caret + 1, session.Selection.Length)))),
            "insertNewline:" when editable => Pressed(ConsoleKey.Enter),
            "insertLineBreak:" or "insertNewlineIgnoringFieldEditor:" when editable => session.Rules.Lines > 1
                ? Sent(session.Stamp(new InputEvent.Inserted("\n")))
                : Pressed(ConsoleKey.Enter),
            "insertTab:" => Pressed(ConsoleKey.Tab),
            "insertBacktab:" => Pressed(ConsoleKey.Tab, KeyModifiers.Shift),
            "cancelOperation:" => Pressed(ConsoleKey.Escape),
            "selectAll:" => Sent(new InputEvent.Pressed('a') { Modifiers = KeyModifiers.Primary }),
            "undo:" when editable && session.CanUndo => Sent(new InputEvent.Pressed('z') { Modifiers = KeyModifiers.Primary }),
            "redo:" when editable && session.CanRedo => Sent(new InputEvent.Pressed('z') { Modifiers = KeyModifiers.Primary | KeyModifiers.Shift }),
            _ => false,
        };
    }

    private bool Moved(TextSession session, int to, ConsoleKey line, bool extends = false)
        => session.Rules.Lines > 1
            ? Sent(new InputEvent.Act(session.Field, session.Selection.WithRange(extends ? session.Selection.Anchor : to, to)))
            : Pressed(line, extends ? KeyModifiers.Shift : KeyModifiers.None);

    private bool Deleted(TextSession session, (int Start, int End) reach)
        => (session.Selection.HasSelection ? session.Selection.Range : reach) is var (start, end) && end > start
            && Sent(session.Stamp(new InputEvent.Inserted("") { Replaced = Some((start, end)) }));

    private static Seq<ImeClause> Clauses(NSObject text, int length, (int Start, int End) selected) {
        if (length is 0 || text is not NSAttributedString attributed) return [];
        StrongBox<Seq<ImeClause>> collected = new(Seq<ImeClause>());
        attributed.EnumerateAttributes(new NSRange(0, length), NSAttributedStringEnumeration.None, (attrs, range, ref _) => {
            int start = int.Clamp((int)range.Location, 0, length);
            int end = int.Clamp((int)(range.Location + range.Length), start, length);
            if (end <= start) return;
            long underline = attrs.ObjectForKey(NSStringAttributeKey.UnderlineStyle) is NSNumber style ? style.Int64Value : 0L;
            bool hasClause = attrs.ObjectForKey(NSStringAttributeKey.MarkedClauseSegment) is not null;
            bool overlapsSelection = selected.Start < selected.End
                ? start < selected.End && end > selected.Start
                : selected.Start >= start && selected.Start <= end;
            ImeClauseRole role = (underline & (long)NSUnderlineStyle.Thick) is (long)NSUnderlineStyle.Thick
                ? ImeClauseRole.TargetConverted
                : hasClause
                    ? overlapsSelection ? ImeClauseRole.TargetConverted : ImeClauseRole.Converted
                    : (underline & (long)NSUnderlineStyle.Single) is (long)NSUnderlineStyle.Single
                        ? ImeClauseRole.Converted
                        : ImeClauseRole.Input;
            collected.Value = collected.Value.Add(new ImeClause(start, end, role));
        });
        return collected.Value.Strict();
    }

    private static Option<string> Written(NSObject text)
        => text switch {
            NSAttributedString attributed => Optional(attributed.Value),
            NSString written => Optional(written.ToString()),
            _ => None,
        };

    private bool Sent(InputEvent input) => _held.Exists(held => held.Sent(input));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AppKitInput {
    private static KeyEquivalent Named(char struck)
        => (NSFunctionKey)struck switch {
            NSFunctionKey.UpArrow => ConsoleKey.UpArrow,
            NSFunctionKey.DownArrow => ConsoleKey.DownArrow,
            NSFunctionKey.LeftArrow => ConsoleKey.LeftArrow,
            NSFunctionKey.RightArrow => ConsoleKey.RightArrow,
            >= NSFunctionKey.F1 and <= NSFunctionKey.F24 and var key => ConsoleKey.F1 + (key - NSFunctionKey.F1),
            NSFunctionKey.Insert => ConsoleKey.Insert,
            NSFunctionKey.Delete => ConsoleKey.Delete,
            NSFunctionKey.Home => ConsoleKey.Home,
            NSFunctionKey.End => ConsoleKey.End,
            NSFunctionKey.PageUp => ConsoleKey.PageUp,
            NSFunctionKey.PageDown => ConsoleKey.PageDown,
            NSFunctionKey.Menu => ConsoleKey.Applications,
            _ => new KeyEquivalent(struck).Canonical,
        };

    extension(NSEventModifierMask flags) {
        public KeyModifiers KeyModifiers
            => Seq((Mask: NSEventModifierMask.ShiftKeyMask, Flag: KeyModifiers.Shift), (Mask: NSEventModifierMask.ControlKeyMask, Flag: KeyModifiers.Control),
                    (Mask: NSEventModifierMask.AlternateKeyMask, Flag: KeyModifiers.Option), (Mask: NSEventModifierMask.CommandKeyMask, Flag: KeyModifiers.Primary))
                .Filter(row => flags.HasFlag(row.Mask)).Fold(KeyModifiers.None, static (held, row) => held | row.Flag);
    }

    extension(NSEvent theEvent) {

        // --- [KEYS]

        public Option<(KeyEquivalent Key, KeyModifiers Modifiers)> Stroke
            => (theEvent.Keypad || toSeq((theEvent.ModifierFlags.HasFlag(NSEventModifierMask.CommandKeyMask)
                    ? theEvent.GetCharacters(NSEventModifierFlags.Command | (NSEventModifierFlags)(theEvent.ModifierFlags & NSEventModifierMask.ShiftKeyMask))
                    : theEvent.CharactersIgnoringModifiers) ?? "").Head.Map(Named))
                .Map(key => (key, theEvent.ModifierFlags.KeyModifiers));

        internal Option<KeyEquivalent> Keypad
            => theEvent.KeyCode switch {
                0x41 => Some<KeyEquivalent>(ConsoleKey.Decimal),
                0x43 => Some<KeyEquivalent>(ConsoleKey.Multiply),
                0x45 => Some<KeyEquivalent>(ConsoleKey.Add),
                0x4B => Some<KeyEquivalent>(ConsoleKey.Divide),
                0x4E => Some<KeyEquivalent>(ConsoleKey.Subtract),
                >= 0x52 and <= 0x59 and var code => Some<KeyEquivalent>(ConsoleKey.NumPad0 + (code - 0x52)),
                0x5B or 0x5C => Some<KeyEquivalent>(ConsoleKey.NumPad8 + (theEvent.KeyCode - 0x5B)),
                _ => None,
            };

        internal Option<KeyModifiers> Tabbed
            => theEvent.Type is NSEventType.KeyDown
                ? theEvent.Stroke.Filter(static struck => struck.Key is ConsoleKey.Tab).Map(static struck => struck.Modifiers & KeyModifiers.Shift) : None;

        // --- [POINTER]

        internal PointerButton Button
            => (theEvent.ButtonNumber, theEvent.ModifierFlags.HasFlag(NSEventModifierMask.ControlKeyMask)) switch {
                (0, false) => PointerButton.Primary,
                (0, true) or (1, _) => PointerButton.Secondary,
                _ => PointerButton.Auxiliary,
            };

        internal Touches Needed
            => theEvent.Type switch {
                NSEventType.LeftMouseDown or NSEventType.RightMouseDown or NSEventType.OtherMouseDown => theEvent.Button.Takes,
                NSEventType.ScrollWheel => Touches.Scroll,
                NSEventType.Magnify or NSEventType.SmartMagnify or NSEventType.Rotate or NSEventType.BeginGesture or NSEventType.EndGesture => Touches.Magnify,
                _ => Touches.None,
            };

        internal EditPhase GesturePhase
            => theEvent.Phase switch {
                NSEventPhase.Began or NSEventPhase.MayBegin => EditPhase.Begin,
                NSEventPhase.Ended => EditPhase.Commit,
                NSEventPhase.Cancelled => EditPhase.Cancel,
                _ => EditPhase.Step,
            };

        internal Stylus Pen(bool eraser) => new(Fraction.Clamped(theEvent.Pressure), new Vector2((float)theEvent.Tilt.X, (float)theEvent.Tilt.Y), eraser);
    }
}
