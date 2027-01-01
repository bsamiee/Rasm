using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Text;
using Rasm.Typography;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

[Register]
internal sealed class AppKitTextInput : NSObject, INSTextInputClient {
    internal static HashMap<nint, InputEvent> Commands { get; } = HashMap<nint, InputEvent>(
        (Selector.GetHandle("copy:"), new InputEvent.Perform(InputAction.Copy)),
        (Selector.GetHandle("cut:"), new InputEvent.Perform(InputAction.Cut)),
        (Selector.GetHandle("paste:"), new InputEvent.Perform(InputAction.Paste)),
        (Selector.GetHandle("delete:"), new InputEvent.Perform(InputAction.Delete)),
        (Selector.GetHandle("selectAll:"), new InputEvent.Perform(InputAction.SelectAll)),
        (Selector.GetHandle("undo:"), new InputEvent.TextInput.Undo()),
        (Selector.GetHandle("redo:"), new InputEvent.TextInput.Redo()));

    private Option<(NSView Pane, Func<InputEvent, bool> Sent, Func<NSEvent, bool> Struck)> _held;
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

    internal bool Followed(NSTextInputContext context, TextSession next) {
        if (Session.ValueUnsafe() is not { } prior || prior.Field != next.Field || prior.Rules.Secret != next.Rules.Secret || prior.ReadOnly != next.ReadOnly) return false;
        bool selected = prior.Selection != next.Selection;
        Session = next;
        if (!_settled && prior.IsComposing && !next.IsComposing) context.DiscardMarkedText();
        if (selected || prior.Frame != next.Frame || prior.Geometry != next.Geometry) context.InvalidateCharacterCoordinates();
        if (selected) context.TextInputClientDidUpdateSelection();
        return true;
    }

    internal void Detached() => (_held, Session, _settled) = (None, None, false);

    // --- [RANGES]

    public NSRange SelectedRange => Session.Map(static held => AppKitInput.CocoaRange(held.Selection.Range)).IfNone(default(NSRange));
    public NSRange MarkedRange => Session.Bind(static held => held.Selection.Marked).Map(AppKitInput.CocoaRange).IfNone(new NSRange(NSRange.NotFound, 0));
    public bool HasMarkedText => Session.Exists(static held => held.Selection.HasMarkedText);

    [Export("unionRectInVisibleSelectedRange")]
    public CGRect UnionRectInVisibleSelectedRange
        => (from session in Session
            from held in _held
            let range = session.Selection.Range
            let visible = held.Pane.VisibleRect().Skia
            let rects = session.Geometry.Map(geo => geo.SelectionRects(range.Start, range.End)).IfNone([session.Frame])
                .Map(rect => SKRect.Intersect(rect, visible)).Filter(static rect => !rect.IsEmpty)
            from first in rects.Head
            from screened in held.Pane.Screened(rects.Tail.Fold(first, SKRect.Union))
            select screened).IfNone(CGRect.Empty);

    [Export("documentVisibleRect")]
    public CGRect DocumentVisibleRect
        => _held.Bind(static held => held.Pane.Screened(held.Pane.VisibleRect().Skia)).IfNone(CGRect.Empty);

    public NSAttributedString? GetAttributedSubstring(NSRange proposedRange, out NSRange actualRange) {
        Option<(NSRange Range, string Text)> content =
            from held in Session
            where !held.Rules.Secret
            from span in proposedRange.Within(held.Selection.Text)
            select (AppKitInput.CocoaRange(span), held.Selection.Text[span.Start..span.End]);
        actualRange = content.Map(static held => held.Range).IfNone(new NSRange(NSRange.NotFound, 0));
        return content.Match<NSAttributedString?>(Some: static held => new NSAttributedString(held.Text), None: static () => null);
    }

    public CGRect GetFirstRect(NSRange characterRange, out NSRange actualRange) {
        Option<(NSRange Range, CGRect Rect)> placed =
            from session in Session
            from span in characterRange.Within(session.Selection.Text)
            let end = session.Geometry.Filter(_ => span.Start < span.End).Map(geo => geo.LineRange(span.Start).End).Filter(last => last > span.Start).Fold(span.End, int.Min)
            from screened in _held.Bind(held => held.Pane.Screened(session.FirstLine(span.Start, end)))
            select (Range: AppKitInput.CocoaRange((span.Start, end)), Rect: screened);
        actualRange = placed.Map(static held => held.Range).IfNone(new NSRange(NSRange.NotFound, 0));
        return placed.Map(static held => held.Rect).IfNone(CGRect.Empty);
    }

    private Option<(TextGeometry Geometry, SKPoint Local, int Index)> CharacterAt(CGPoint point)
        => from session in Session
           where !session.Rules.Secret
           from geo in session.Geometry
           from local in _held.Bind(held => held.Pane.Located(point))
           from index in geo.CharacterAt(local)
           select (geo, local, index);

    public nuint GetCharacterIndex(CGPoint point) => CharacterAt(point).Map(static hit => (nuint)hit.Index).IfNone((nuint)NSRange.NotFound);

    [Export("baselineDeltaForCharacterAtIndex:")]
    public NFloat GetBaselineDelta(nuint charIndex)
        => (from session in Session
            from geo in session.Geometry
            let offset = (int)nuint.Min(charIndex, (nuint)session.Selection.Length)
            let caret = geo.CaretAt(offset, session.AffinityAt(offset))
            select (NFloat)float.Max(0f, caret.Primary.Bottom - caret.Baseline)).IfNone((NFloat)0);

    [Export("fractionOfDistanceThroughGlyphForPoint:")]
    public NFloat GetFractionOfDistanceThroughGlyph(CGPoint point)
        => CharacterAt(point).Map(static hit => {
            SKRect glyph = hit.Geometry.CharacterBounds(hit.Index);
            float distance = hit.Geometry.CaretAt(hit.Index).IsRtl ? glyph.Right - hit.Local.X : hit.Local.X - glyph.Left;
            return (NFloat)(glyph.Width > 0f ? float.Clamp(distance / glyph.Width, 0f, 1f)
                : hit.Geometry.CaretAt(hit.Local).Exists(caret => caret.Offset > hit.Index) ? 1f : 0f);
        }).IfNone((NFloat)0);

    [Export("drawsVerticallyForCharacterAtIndex:")]
    public bool DrawsVertically(nuint charIndex) => false;

    // --- [EDITS]

    public void InsertText(NSObject text, NSRange replacementRange)
        => (from session in Session
            where !session.ReadOnly
            from written in Written(text)
            select session.Stamp(new InputEvent.Inserted(written) {
                Replaced = replacementRange.Within(session.Selection.Text),
                Unmark = session.IsComposing,
                Modifiers = NSEvent.CurrentModifierFlags.KeyModifiers,
            })).Iter(Settled);

    public void SetMarkedText(NSObject text, NSRange selectedRange, NSRange replacementRange)
        => (from session in Session
            where !session.ReadOnly && !session.Rules.Secret
            from written in Written(text)
            let selected = selectedRange.Within(written).IfNone((written.Length, written.Length))
            select session.Stamp(new InputEvent.Composed(new TextSelection(written, selected.Start, selected.End) {
                Clauses = Clauses(text, written, selected),
                Affinity = selected.End == written.Length && written.Length > 0 ? CaretAffinity.Trailing : CaretAffinity.Leading,
            }) {
                Replaced = replacementRange.Within(session.Selection.Text),
                Modifiers = NSEvent.CurrentModifierFlags.KeyModifiers,
            })).Iter(input => ignore(Sent(input)));

    public void UnmarkText()
        => Session.Filter(static held => !held.ReadOnly && held.IsComposing)
            .Map(static session => session.Stamp(new InputEvent.Inserted("") { Unmark = true })).Iter(Settled);

    [Export("doCommandBySelector:")]
    public void Commanded(Selector selector)
        => ignore(Commands.Find(selector.Handle).Match(Some: command => command is InputEvent.TextInput edit ? Revision(Session, edit).Exists(Sent) : Sent(command),
            None: () => Session.Exists(session => DispatchedSelector(session, selector.Name))) || _held.Exists(static held =>
            NSApplication.SharedApplication.CurrentEvent is { Type: NSEventType.KeyDown } pressed && held.Struck(pressed)));

    internal static Option<InputEvent.TextInput> Revision(Option<TextSession> session, InputEvent.TextInput edit)
        => session.Filter(held => !held.ReadOnly && ((edit is InputEvent.TextInput.Undo && held.CanUndo) || (edit is InputEvent.TextInput.Redo && held.CanRedo)))
            .Map(held => held.Stamp(edit));

    private void Settled(InputEvent input) {
        bool prior = _settled;
        _settled = true;
        try {
            _ = Sent(input);
        } finally {
            _settled = prior;
        }
    }

    private bool DispatchedSelector(TextSession session, string selector) {
        const string Modify = "AndModifySelection:";
        bool extends = selector.EndsWith(Modify, StringComparison.Ordinal);
        TextSelection selection = session.Selection;
        int caret = selection.Focus;

        bool Edit(InputEvent.TextInput command) => Sent(session.Stamp(command));
        bool Move(CaretDirection direction, TextGranularity by = TextGranularity.Character) => Edit(new InputEvent.TextInput.Move(direction, by, extends));
        bool Delete(CaretDirection direction, TextGranularity by = TextGranularity.Character) => Edit(new InputEvent.TextInput.Delete(direction, by));
        bool Select((int Start, int End) span) => Edit(new InputEvent.TextInput.Select(selection.WithRange(span.Start, span.End, CaretAffinity.Trailing)));

        (int Start, int End) Paragraph() => TextBoundaries.ParagraphAt(selection.Text, caret);

        bool Edge(CaretDirection direction) {
            if (session.Rules.Lines <= 1) return Move(direction, TextGranularity.Line);
            (int start, int end) = Paragraph();
            int edge = direction is CaretDirection.Backward ? start : end;
            return Edit(new InputEvent.TextInput.Select(selection.WithRange(extends ? selection.Anchor : edge, edge)));
        }

        bool Deleted(CaretDirection direction) {
            (int first, int last) = selection.Caret.Map(at => {
                (int start, int end) = TextBoundaries.ParagraphAt(selection.Text, at);
                return direction is CaretDirection.Backward ? (start, int.Min(at, end))
                    : at < end ? (at, end) : (end, end + StringInfo.GetNextTextElementLength(selection.Text, end));
            }).IfNone(selection.Range);
            return last > first && Edit(new InputEvent.Inserted("") { Replaced = Some((first, last)) });
        }

        return selector is [.., ':'] && selector.AsSpan()[..^(extends ? Modify.Length : 1)] switch {
            "moveLeft" => Move(CaretDirection.Left),
            "moveRight" => Move(CaretDirection.Right),
            "moveBackward" => Move(CaretDirection.Backward),
            "moveForward" => Move(CaretDirection.Forward),
            "moveUp" => Move(CaretDirection.Up),
            "moveDown" when !extends && session.Rules.Lines <= 1 => Sent(new InputEvent.Pressed(ConsoleKey.DownArrow)),
            "moveDown" => Move(CaretDirection.Down),
            "moveWordLeft" => Move(CaretDirection.Left, TextGranularity.Word),
            "moveWordRight" => Move(CaretDirection.Right, TextGranularity.Word),
            "moveWordBackward" => Move(CaretDirection.Backward, TextGranularity.Word),
            "moveWordForward" => Move(CaretDirection.Forward, TextGranularity.Word),
            "moveToLeftEndOfLine" => Move(CaretDirection.Left, TextGranularity.Line),
            "moveToRightEndOfLine" => Move(CaretDirection.Right, TextGranularity.Line),
            "moveToBeginningOfLine" => Move(CaretDirection.Backward, TextGranularity.Line),
            "moveToEndOfLine" => Move(CaretDirection.Forward, TextGranularity.Line),
            "moveParagraphBackward" => Move(CaretDirection.Backward, TextGranularity.Paragraph),
            "moveParagraphForward" => Move(CaretDirection.Forward, TextGranularity.Paragraph),
            "moveToBeginningOfDocument" => Move(CaretDirection.Backward, TextGranularity.Document),
            "moveToEndOfDocument" => Move(CaretDirection.Forward, TextGranularity.Document),
            "moveToBeginningOfParagraph" => Edge(CaretDirection.Backward),
            "moveToEndOfParagraph" => Edge(CaretDirection.Forward),
            "pageUp" or "scrollPageUp" => Move(CaretDirection.Up, TextGranularity.Page),
            "pageDown" or "scrollPageDown" => Move(CaretDirection.Down, TextGranularity.Page),
            _ when extends => false,
            "insertTab" => Sent(new InputEvent.Perform(InputAction.Next)),
            "insertBacktab" => Sent(new InputEvent.Perform(InputAction.Previous)),
            "cancelOperation" when session.IsComposing => Edit(new InputEvent.TextInput.CancelComposition()),
            "cancelOperation" => Sent(new InputEvent.Perform(InputAction.Cancel)),
            "selectParagraph" => Select(Paragraph()),
            "selectLine" => Select(session.Geometry.Map(geometry => geometry.LineRange(caret, selection.Affinity)).IfNone(Paragraph)),
            "selectWord" => Select(session.Geometry.Map(geometry => geometry.WordRange(caret)).IfNone(() => TextBoundaries.Around(TextBoundaries.Words(selection.Text), caret))),
            _ when session.ReadOnly => false,
            "deleteBackward" or "deleteBackwardByDecomposingPreviousCharacter" => Delete(CaretDirection.Backward),
            "deleteForward" => Delete(CaretDirection.Forward),
            "deleteWordBackward" => Delete(CaretDirection.Backward, TextGranularity.Word),
            "deleteWordForward" => Delete(CaretDirection.Forward, TextGranularity.Word),
            "deleteToBeginningOfLine" => Delete(CaretDirection.Backward, TextGranularity.Line),
            "deleteToEndOfLine" => Delete(CaretDirection.Forward, TextGranularity.Line),
            "deleteToBeginningOfParagraph" => Deleted(CaretDirection.Backward),
            "deleteToEndOfParagraph" => Deleted(CaretDirection.Forward),
            "insertTabIgnoringFieldEditor" => Edit(new InputEvent.Inserted("\t")),
            "insertLineBreak" or "insertNewlineIgnoringFieldEditor" when session.Rules.Lines > 1 => Edit(new InputEvent.Inserted("\n")),
            "insertNewline" or "insertParagraphSeparator" or "insertLineBreak" or "insertNewlineIgnoringFieldEditor" => Sent(new InputEvent.Perform(InputAction.Confirm)),
            _ => false,
        };
    }

    private static Seq<ImeClause> Clauses(NSObject text, string written, (int Start, int End) selected) {
        if (text is not NSAttributedString attributed) return [];
        int length = written.Length;
        return toSeq(LanguageExt.List.unfold(0, start => {
            if (start >= length) return None;
            NSDictionary attrs = attributed.GetAttributes(start, out NSRange range, new NSRange(start, length - start));
            int end = range.Within(written).Map(static run => run.End).IfNone(start);
            NSUnderlineStyle underline = attrs.ObjectForKey(NSStringAttributeKey.UnderlineStyle) is NSNumber style ? (NSUnderlineStyle)style.Int64Value : NSUnderlineStyle.None;
            bool marked = attrs.ObjectForKey(NSStringAttributeKey.MarkedClauseSegment) is not null;
            bool overlaps = selected.Start < selected.End ? start < selected.End && end > selected.Start
                : selected.Start >= start && (selected.Start < end || end == length);
            ImeClauseRole role = underline.HasFlag(NSUnderlineStyle.Thick) || (marked && overlaps) ? ImeClauseRole.TargetConverted
                : marked || underline.HasFlag(NSUnderlineStyle.Single) ? ImeClauseRole.Converted : ImeClauseRole.Input;
            return end > start ? Some((new ImeClause(start, end, role), end)) : None;
        })).Strict();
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
    public static Unit Announced(this NSView pane, string words, LiveRegion live) {
        using NSString text = new(words);
        NSNumber priority = NSNumber.FromInt64((long)live.Map(polite: NSAccessibilityPriorityLevel.Medium, assertive: NSAccessibilityPriorityLevel.High));
        using NSDictionary details = NSDictionary.FromObjectsAndKeys([text, priority],
            [NSAccessibilityNotificationUserInfoKeys.AnnouncementKey, NSAccessibilityNotificationUserInfoKeys.PriorityKey]);
        NSAccessibility.PostNotification(Optional<NSObject>(pane.Window).IfNone(pane), NSView.AnnouncementRequestedNotification, details);
        return unit;
    }

    internal static NSRange CocoaRange((int Start, int End) span) => new(span.Start, span.End - span.Start);

    internal static Option<(int Start, int End)> Within(this NSRange range, string text) {
        if (range.Location < 0 || range.Location > text.Length || range.Length < 0) return None;
        int start = (int)range.Location;
        return Some(TextSelection.ClampRange(text, start, start + (int)nint.Min(range.Length, text.Length - start)));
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

    // --- [EVENTS]

    extension(NSEventModifierMask flags) {
        public KeyModifiers KeyModifiers => MacKeys.Modifiers((ulong)flags);
    }

    extension(NSEvent theEvent) {
        public Option<(KeyEquivalent Key, KeyModifiers Modifiers)> Stroke
            => MacKeys.Stroke(theEvent.KeyCode, (ulong)theEvent.ModifierFlags, theEvent.CharactersIgnoringModifiers, held => theEvent.GetCharacters((NSEventModifierFlags)held));

        internal Option<KeyModifiers> Tabbed
            => theEvent.Type is NSEventType.KeyDown
                ? theEvent.Stroke.Filter(static struck => struck.Key is ConsoleKey.Tab).Map(static struck => struck.Modifiers & KeyModifiers.Shift) : None;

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
        internal bool Erasing => theEvent.IsEnteringProximity && theEvent.PointingDeviceType is NSPointingDeviceType.Eraser;
    }
}
