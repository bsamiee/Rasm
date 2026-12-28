using System.Numerics;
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
        toHashMap(Seq<(string Name, ConsoleKey Ltr, ConsoleKey Rtl, KeyModifiers Modifiers)>(
            ("moveLeft", ConsoleKey.LeftArrow, ConsoleKey.LeftArrow, KeyModifiers.None),
            ("moveRight", ConsoleKey.RightArrow, ConsoleKey.RightArrow, KeyModifiers.None),
            ("moveBackward", ConsoleKey.LeftArrow, ConsoleKey.RightArrow, KeyModifiers.None),
            ("moveForward", ConsoleKey.RightArrow, ConsoleKey.LeftArrow, KeyModifiers.None),
            ("moveUp", ConsoleKey.UpArrow, ConsoleKey.UpArrow, KeyModifiers.None),
            ("moveDown", ConsoleKey.DownArrow, ConsoleKey.DownArrow, KeyModifiers.None),
            ("moveWordLeft", ConsoleKey.LeftArrow, ConsoleKey.LeftArrow, KeyModifiers.Option),
            ("moveWordRight", ConsoleKey.RightArrow, ConsoleKey.RightArrow, KeyModifiers.Option),
            ("moveWordBackward", ConsoleKey.LeftArrow, ConsoleKey.RightArrow, KeyModifiers.Option),
            ("moveWordForward", ConsoleKey.RightArrow, ConsoleKey.LeftArrow, KeyModifiers.Option),
            ("moveToLeftEndOfLine", ConsoleKey.LeftArrow, ConsoleKey.LeftArrow, KeyModifiers.Primary),
            ("moveToRightEndOfLine", ConsoleKey.RightArrow, ConsoleKey.RightArrow, KeyModifiers.Primary),
            ("moveToBeginningOfLine", ConsoleKey.Home, ConsoleKey.Home, KeyModifiers.None),
            ("moveToEndOfLine", ConsoleKey.End, ConsoleKey.End, KeyModifiers.None),
            ("moveParagraphBackward", ConsoleKey.UpArrow, ConsoleKey.UpArrow, KeyModifiers.Option),
            ("moveParagraphForward", ConsoleKey.DownArrow, ConsoleKey.DownArrow, KeyModifiers.Option),
            ("moveToBeginningOfDocument", ConsoleKey.UpArrow, ConsoleKey.UpArrow, KeyModifiers.Primary),
            ("moveToEndOfDocument", ConsoleKey.DownArrow, ConsoleKey.DownArrow, KeyModifiers.Primary),
            ("pageUp", ConsoleKey.PageUp, ConsoleKey.PageUp, KeyModifiers.None),
            ("pageDown", ConsoleKey.PageDown, ConsoleKey.PageDown, KeyModifiers.None))
            .Bind(static entry => Seq(
                ($"{entry.Name}:", (entry.Ltr, entry.Rtl, entry.Modifiers)),
                ($"{entry.Name}AndModifySelection:", (entry.Ltr, entry.Rtl, entry.Modifiers | KeyModifiers.Shift)))));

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

    public NSRange SelectedRange => Session.Map(static held => AppKitInput.CocoaRange(held.Selection.Range)).IfNone(default(NSRange));

    public NSRange MarkedRange => Session.Bind(static held => held.Selection.Marked).Map(AppKitInput.CocoaRange).IfNone(new NSRange(NSRange.NotFound, 0));

    public bool HasMarkedText => Session.Exists(static held => held.Selection.HasMarkedText);

    public NSAttributedString? GetAttributedSubstring(NSRange proposedRange, out NSRange actualRange) {
        Option<(NSRange Range, string Text)> content =
            from held in Session
            where !held.Rules.Secret
            from span in Within(proposedRange, held.Selection.Text)
            select (AppKitInput.CocoaRange(span), held.Selection.Text[span.Start..span.End]);
        actualRange = content.Map(static held => held.Range).IfNone(new NSRange(NSRange.NotFound, 0));
        return content.Match<NSAttributedString?>(Some: static held => new NSAttributedString(held.Text), None: static () => null);
    }

    public CGRect GetFirstRect(NSRange characterRange, out NSRange actualRange) {
        Option<(NSRange Range, CGRect Rect)> placed =
            from session in Session
            from span in Within(characterRange, session.Selection.Text)
            let end = session.Geometry.Map(geo => geo.LineRange(span.Start, session.AffinityAt(span.Start)).End).Filter(last => last > span.Start).Fold(span.End, int.Min)
            from screened in _held.Bind(held => held.Pane.Screened(session.FirstLine(span.Start, end)))
            select (Range: AppKitInput.CocoaRange((span.Start, end)), Rect: screened);
        actualRange = placed.Map(static held => held.Range).IfNone(new NSRange(NSRange.NotFound, 0));
        return placed.Map(static held => held.Rect).IfNone(CGRect.Empty);
    }

    public nuint GetCharacterIndex(CGPoint point)
        => (from session in Session
            where !session.Rules.Secret
            from local in _held.Bind(held => held.Pane.Located(point))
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
            from local in _held.Bind(held => held.Pane.Located(point))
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
            let clipped = SKRect.Intersect(combined, held.Pane.VisibleRect().Skia)
            where !clipped.IsEmpty
            from screened in held.Pane.Screened(clipped)
            select screened).IfNone(CGRect.Empty);

    [Export("documentVisibleRect")]
    public CGRect DocumentVisibleRect
        => _held.Bind(static held => held.Pane.Screened(held.Pane.VisibleRect().Skia)).IfNone(CGRect.Empty);

    private static Option<(int Start, int End)> Within(NSRange range, string text)
        => range.Location >= 0 && range.Location <= text.Length && range.Length >= 0
            ? Some(TextSelection.ClampRange(text, (int)range.Location, (int)(range.Location + nint.Min(range.Length, text.Length - range.Location))))
            : None;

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
            Some: command => Pressed(command.Ltr != command.Rtl && session.Geometry.Exists(geo => geo.CaretAt(session.Selection.Focus, session.Selection.Affinity).IsRtl)
                ? command.Rtl : command.Ltr, command.Modifiers),
            None: () => Command(session, name));

    private bool Pressed(ConsoleKey key, KeyModifiers modifiers = KeyModifiers.None)
        => Sent(new InputEvent.Pressed(key) { Modifiers = modifiers });

    private bool Command(TextSession session, string name) {
        int caret = session.Selection.Focus;
        bool editable = !session.ReadOnly;
        (int Start, int End) Paragraph() => TextBoundaries.ParagraphAt(session.Selection.Text, caret);
        return name switch {
            "scrollPageUp:" => Pressed(ConsoleKey.PageUp),
            "scrollPageDown:" => Pressed(ConsoleKey.PageDown),
            "moveToBeginningOfParagraph:" => Moved(session, Paragraph().Start, ConsoleKey.Home),
            "moveToBeginningOfParagraphAndModifySelection:" => Moved(session, Paragraph().Start, ConsoleKey.Home, extends: true),
            "moveToEndOfParagraph:" => Moved(session, Paragraph().End, ConsoleKey.End),
            "moveToEndOfParagraphAndModifySelection:" => Moved(session, Paragraph().End, ConsoleKey.End, extends: true),
            "deleteBackward:" or "deleteBackwardByDecomposingPreviousCharacter:" when editable => Pressed(ConsoleKey.Backspace),
            "deleteForward:" when editable => Pressed(ConsoleKey.Delete),
            "deleteWordBackward:" when editable => Pressed(ConsoleKey.Backspace, KeyModifiers.Option),
            "deleteWordForward:" when editable => Pressed(ConsoleKey.Delete, KeyModifiers.Option),
            "deleteToBeginningOfLine:" when editable => Pressed(ConsoleKey.Backspace, KeyModifiers.Primary),
            "deleteToBeginningOfParagraph:" when editable => Deleted(session, (Paragraph().Start, caret)),
            "deleteToEndOfLine:" when editable => Deleted(session, (caret, session.Geometry.Map(geo => geo.LineRange(caret, session.AffinityAt(caret)).End).IfNone(() => Paragraph().End))),
            "deleteToEndOfParagraph:" when editable => Deleted(session, (caret, int.Max(Paragraph().End, int.Min(caret + 1, session.Selection.Length)))),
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
        Seq<ImeClause> collected = [];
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
            collected = collected.Add(new ImeClause(start, end, role));
        });
        return collected.Strict();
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
    internal static NSRange CocoaRange((int Start, int End) span) => new(span.Start, span.End - span.Start);

    extension(NSEventModifierMask flags) {
        public KeyModifiers KeyModifiers => MacKeys.Modifiers((ulong)flags);
    }

    // --- [PLACEMENT]

    extension(CGPoint point) {
        internal SKPoint Skia => new((float)point.X, (float)point.Y);
    }

    extension(CGRect rect) {
        internal SKRect Skia => SKRect.Create((float)rect.X, (float)rect.Y, (float)rect.Width, (float)rect.Height);
    }

    extension(SKRect rect) {
        internal CGRect Native => new(rect.Left, rect.Top, rect.Width, rect.Height);
    }

    extension(NSView view) {
        internal Option<CGRect> Screened(SKRect local) => Optional(view.Window).Map(window => window.ConvertRectToScreen(view.ConvertRectToView(local.Native, aView: null)));

        internal Option<SKPoint> Located(CGPoint screen) => Optional(view.Window).Map(window => view.ConvertPointFromView(window.ConvertPointFromScreen(screen), aView: null).Skia);
    }

    extension(NSEvent theEvent) {

        // --- [KEYS]

        public Option<(KeyEquivalent Key, KeyModifiers Modifiers)> Stroke
            => MacKeys.Stroke(theEvent.KeyCode, (ulong)theEvent.ModifierFlags, theEvent.CharactersIgnoringModifiers, held => theEvent.GetCharacters((NSEventModifierFlags)held));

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
