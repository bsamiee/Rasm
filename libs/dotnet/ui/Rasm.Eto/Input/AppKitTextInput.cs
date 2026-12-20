using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Register]
internal sealed class AppKitTextInput : NSObject, INSTextInputClient {

    // --- [STATE]

    private static readonly HashMap<string, (ConsoleKey Key, KeyModifiers Modifiers)> s_navigation =
        toHashMap(Seq<(ConsoleKey Key, KeyModifiers Modifiers, Seq<string> Selectors)>(
            (ConsoleKey.LeftArrow, KeyModifiers.None, ["moveLeft", "moveBackward"]),
            (ConsoleKey.RightArrow, KeyModifiers.None, ["moveRight", "moveForward"]),
            (ConsoleKey.UpArrow, KeyModifiers.None, ["moveUp"]),
            (ConsoleKey.DownArrow, KeyModifiers.None, ["moveDown"]),
            (ConsoleKey.LeftArrow, KeyModifiers.Option, ["moveWordLeft", "moveWordBackward"]),
            (ConsoleKey.RightArrow, KeyModifiers.Option, ["moveWordRight", "moveWordForward"]),
            (ConsoleKey.LeftArrow, KeyModifiers.Primary, ["moveToBeginningOfLine", "moveToLeftEndOfLine", "moveToBeginningOfParagraph"]),
            (ConsoleKey.RightArrow, KeyModifiers.Primary, ["moveToEndOfLine", "moveToRightEndOfLine", "moveToEndOfParagraph"]),
            (ConsoleKey.UpArrow, KeyModifiers.Primary, ["moveToBeginningOfDocument"]),
            (ConsoleKey.DownArrow, KeyModifiers.Primary, ["moveToEndOfDocument"]),
            (ConsoleKey.PageUp, KeyModifiers.None, ["pageUp"]),
            (ConsoleKey.PageDown, KeyModifiers.None, ["pageDown"]))
            .Bind(entry => entry.Selectors.Bind(name => Seq(
                ($"{name}:", (entry.Key, entry.Modifiers)),
                ($"{name}AndModifySelection:", (entry.Key, entry.Modifiers | KeyModifiers.Shift))))));

    private readonly Option<(NSView Pane, Func<InputEvent, bool> Sent, Func<NSEvent, bool> Struck)> _held;
    private bool _settled;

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

    internal Option<TextSession> Session { get; private set; }

    internal bool Followed(TextSession next) {
        bool dropped = !_settled && Session.Exists(static held => held.Selection.HasMarkedText) && !next.Selection.HasMarkedText;
        (Session, _settled) = (next, false);
        return dropped;
    }

    internal void Detached() => (Session, _settled) = (None, false);

    // --- [RANGES]

    public NSRange SelectedRange => Session.Map(static held => Ranged(held.Selection.Range)).IfNone(Ranged((0, 0)));

    public NSRange MarkedRange => Session.Bind(static held => held.Selection.Marked).Map(Ranged).IfNone(new NSRange(NSRange.NotFound, 0));

    public bool HasMarkedText => Session.Exists(static held => held.Selection.HasMarkedText);

    public NSString[] ValidAttributesForMarkedText { get; }

    public NSAttributedString? GetAttributedSubstring(NSRange proposedRange, out NSRange actualRange) {
        Option<(int Start, int End)> range = Within(proposedRange).Filter(_ => Session.ForAll(static held => !held.Rules.Secret));
        actualRange = range.Map(Ranged).IfNone(new NSRange(NSRange.NotFound, 0));
        return Session.Bind(held => range.Map(span => held.Selection.Text[span.Start..span.End]))
            .Match<NSAttributedString?>(Some: static text => new NSAttributedString(text), None: static () => null);
    }

    public CGRect GetFirstRect(NSRange characterRange, out NSRange actualRange) {
        Option<(int Start, int End)> requested = Within(characterRange);
        Option<(int Start, int End)> firstLine = from span in requested
                                                 from session in Session
                                                 let bounded = session.Geometry.Map(geo => {
                                                     (_, int lineEnd) = geo.LineRange(span.Start);
                                                     return span.End > lineEnd && lineEnd > span.Start ? (span.Start, lineEnd) : span;
                                                 }).IfNone(span)
                                                 select bounded;
        actualRange = firstLine.Map(Ranged).IfNone(new NSRange(NSRange.NotFound, 0));
        return (from span in firstLine
                from session in Session
                let rect = session.Geometry.Map(geo => geo.FirstVisualLine(span.Start, span.End)).IfNone(() => session.Bounds(span.Start, span.End))
                from screened in ToScreen(rect)
                select screened).IfNone(CGRect.Empty);
    }

    public nuint GetCharacterIndex(CGPoint point)
        => (from session in Session
            where !session.Rules.Secret
            from local in FromScreen(point)
            from index in session.Geometry.Bind(geo => geo.CharacterIndexAt(local)) || FallbackIndex(session, local)
            select (nuint)index).IfNone((nuint)NSRange.NotFound);

    [Export("baselineDeltaForCharacterAtIndex:")]
    public NFloat GetBaselineDelta(nuint charIndex)
        => (from session in Session
            from geo in session.Geometry
            let offset = int.Clamp((int)charIndex, 0, session.Selection.Length)
            let caret = geo.CaretAt(offset, session.Selection.Affinity)
            select (NFloat)float.Max(0f, caret.Primary.Bottom - caret.Baseline)).IfNone((NFloat)0);

    [Export("fractionOfDistanceThroughGlyphForPoint:")]
    public NFloat GetFractionOfDistanceThroughGlyph(CGPoint point)
        => (from session in Session
            where !session.Rules.Secret
            from geo in session.Geometry
            from local in FromScreen(point)
            let hit = geo.HitTest(local)
            where hit.IsInside
            let next = hit.Offset < session.Selection.Length ? hit.Offset + 1 : hit.Offset
            let glyph = geo.FirstVisualLine(hit.Offset, next)
            select glyph.Width > 0f
                ? (NFloat)float.Clamp((local.X - glyph.Left) / glyph.Width, 0f, 1f)
                : (NFloat)(hit.Trailing ? 1f : 0f)).IfNone((NFloat)0);

    [Export("drawsVerticallyForCharacterAtIndex:")]
    public bool DrawsVertically(nuint charIndex) => false;

    [Export("unionRectInVisibleSelectedRange")]
    public CGRect UnionRectInVisibleSelectedRange
        => (from session in Session
            from held in _held
            let range = session.Selection.Range
            let rects = session.Geometry.Map(geo => geo.SelectionRects(range.Start, range.End)).IfNone([session.Bounds(range.Start, range.End)])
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

    private static Option<int> FallbackIndex(TextSession session, SKPoint at) {
        string text = session.Selection.Text;
        int[] starts = StringInfo.ParseCombiningCharacters(text);
        return toSeq(starts.Index())
            .Find(item => session.Bounds(item.Item, item.Index + 1 < starts.Length ? starts[item.Index + 1] : text.Length).Contains(at))
            .Map(static item => item.Item);
    }

    private Option<(int Start, int End)> Within(NSRange range)
        => Session.Bind(held => Within(range, held.Selection.Text));

    private static Option<(int Start, int End)> Within(NSRange range, string text)
        => range.Location >= 0 && range.Location <= text.Length && range.Length >= 0
            ? Some((
                ClampUtf16(text, (int)range.Location, forward: false),
                ClampUtf16(text, (int)(range.Location + nint.Min(range.Length, text.Length - range.Location)), forward: true)))
            : None;

    private static int ClampUtf16(string text, int offset, bool forward) {
        int clamped = int.Clamp(offset, 0, text.Length);
        return clamped > 0 && clamped < text.Length && char.IsLowSurrogate(text[clamped]) && char.IsHighSurrogate(text[clamped - 1])
            ? forward ? clamped + 1 : clamped - 1
            : clamped;
    }

    private static NSRange Ranged((int Start, int End) range) => new(range.Start, range.End - range.Start);

    // --- [EDITS]

    public void InsertText(NSObject text, NSRange replacementRange) {
        _settled = true;
        ignore(from session in Session
               where !session.ReadOnly
               from written in Written(text)
               select Sent(new InputEvent.Inserted(written) {
                   Replaced = Within(replacementRange, session.Selection.Text),
                   Field = session.Field,
                   Revision = session.Revision,
                   Unmark = session.Selection.HasMarkedText,
               }));
    }

    public void SetMarkedText(NSObject text, NSRange selectedRange, NSRange replacementRange)
        => ignore(from session in Session
                  where !session.ReadOnly
                  from written in Written(text)
                  let selected = Within(selectedRange, written).IfNone((written.Length, written.Length))
                  let clauses = Clauses(text, written.Length, selected)
                  let affinity = selected.End == written.Length && written.Length > 0 ? CaretAffinity.Trailing : CaretAffinity.Leading
                  select Sent(new InputEvent.Composed(new TextSelection(written, selected.Start, selected.End) {
                      Clauses = clauses,
                      Affinity = affinity,
                  }) {
                      Replaced = Within(replacementRange, session.Selection.Text),
                      Field = session.Field,
                      Revision = session.Revision,
                      Clauses = clauses,
                      Affinity = affinity,
                  }));

    public void UnmarkText() {
        _settled = true;
        Session.Filter(static held => !held.ReadOnly && held.Selection.HasMarkedText)
            .Iter(session => ignore(Sent(new InputEvent.Inserted("") {
                Field = session.Field,
                Revision = session.Revision,
                Unmark = true,
            })));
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
            Some: command => Pressed(command.Key, command.Modifiers),
            None: () => Command(session, name, editable: !session.ReadOnly));

    private bool Pressed(ConsoleKey key, KeyModifiers modifiers = KeyModifiers.None)
        => Sent(new InputEvent.Pressed(key) { Modifiers = modifiers });

    private bool Command(TextSession session, string name, bool editable)
        => name switch {
            "scrollPageUp:" => Pressed(ConsoleKey.PageUp),
            "scrollPageDown:" => Pressed(ConsoleKey.PageDown),
            "deleteBackward:" or "deleteBackwardByDecomposingPreviousCharacter:" when editable => Pressed(ConsoleKey.Backspace),
            "deleteForward:" when editable => Pressed(ConsoleKey.Delete),
            "deleteWordBackward:" when editable => Pressed(ConsoleKey.Backspace, KeyModifiers.Option),
            "deleteWordForward:" when editable => Pressed(ConsoleKey.Delete, KeyModifiers.Option),
            "deleteToBeginningOfLine:" or "deleteToBeginningOfParagraph:" when editable => Pressed(ConsoleKey.Backspace, KeyModifiers.Primary),
            "deleteToEndOfLine:" or "deleteToEndOfParagraph:" when editable => DeleteToEndOfLine(session),
            "insertNewline:" or "insertNewlineIgnoringFieldEditor:" when editable => Pressed(ConsoleKey.Enter),
            "insertLineBreak:" when editable => session.Rules.Lines > 1
                ? Sent(new InputEvent.Inserted("\n") { Field = session.Field, Revision = session.Revision })
                : Pressed(ConsoleKey.Enter),
            "insertTab:" => Pressed(ConsoleKey.Tab),
            "insertBacktab:" => Pressed(ConsoleKey.Tab, KeyModifiers.Shift),
            "cancelOperation:" => Pressed(ConsoleKey.Escape),
            "selectAll:" => Sent(new InputEvent.Pressed('a') { Modifiers = KeyModifiers.Primary }),
            "undo:" when editable && session.CanUndo => Sent(new InputEvent.Pressed('z') { Modifiers = KeyModifiers.Primary }),
            "redo:" when editable && session.CanRedo => Sent(new InputEvent.Pressed('z') { Modifiers = KeyModifiers.Primary | KeyModifiers.Shift }),
            _ => false,
        };

    private bool DeleteToEndOfLine(TextSession session) {
        (int start, int end) = session.Selection.Range;
        int lineEnd = session.Geometry.Map(geo => geo.LineRange(end).End).IfNone(session.Selection.Length);
        int targetEnd = start < end ? end : lineEnd;
        return targetEnd > start && Sent(new InputEvent.Inserted("") {
            Replaced = Some((start, targetEnd)),
            Field = session.Field,
            Revision = session.Revision,
        });
    }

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
        => Optional(text switch {
            NSAttributedString attributed => attributed.Value,
            _ => text.ToString(),
        });

    private bool Sent(InputEvent input) => _held.Exists(held => held.Sent(input));
}
