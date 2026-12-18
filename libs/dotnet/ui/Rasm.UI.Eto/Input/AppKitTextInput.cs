using System.Globalization;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.UI.Input;
using Rasm.UI.Typography;

namespace Rasm.UI.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Register]
internal sealed class AppKitTextInput : NSObject, INSTextInputClient {

    // --- [STATE]

    private readonly Option<(NSView Pane, Func<InputEvent, bool> Sent, Func<NSEvent, bool> Struck)> _held;
    private bool _settled;

    internal AppKitTextInput(NSView pane, TextSession session, Func<InputEvent, bool> sent, Func<NSEvent, bool> struck) => (_held, Session) = ((pane, sent, struck), session);

    internal AppKitTextInput(NativeHandle handle) : base(handle) { }

    internal Option<TextSession> Session { get; private set; }

    internal bool Followed(TextSession next) {
        bool dropped = !_settled && Session.Exists(static held => held.Selection.Marked.IsSome) && next.Selection.Marked.IsNone;
        (Session, _settled) = (next, false);
        return dropped;
    }

    internal void Detached() => Session = None;

    // --- [RANGES]

    public NSRange SelectedRange => Session.Map(static held => Ranged(held.Selection.Range)).IfNone(Ranged((0, 0)));

    public NSRange MarkedRange => Session.Bind(static held => held.Selection.Marked).Map(Ranged).IfNone(new NSRange(NSRange.NotFound, 0));

    public bool HasMarkedText => Session.Exists(static held => held.Selection.Marked.IsSome);

    public NSString[] ValidAttributesForMarkedText => [];

    public NSAttributedString? GetAttributedSubstring(NSRange proposedRange, out NSRange actualRange) {
        Option<(int Start, int End)> range = Within(proposedRange).Filter(_ => Session.ForAll(static held => !held.Rules.Secret));
        actualRange = range.Map(Ranged).IfNone(new NSRange(NSRange.NotFound, 0));
        return Session.Bind(held => range.Map(span => held.Selection.Text[span.Start..span.End]))
            .Match<NSAttributedString?>(Some: static text => new NSAttributedString(text), None: static () => null);
    }

    public CGRect GetFirstRect(NSRange characterRange, out NSRange actualRange) {
        Option<(int Start, int End)> range = Within(characterRange);
        actualRange = range.Map(Ranged).IfNone(new NSRange(NSRange.NotFound, 0));
        return (from span in range
                from session in Session
                from held in _held
                from window in Optional(held.Pane.Window)
                let at = session.Bounds(span.Start, span.End)
                select window.ConvertRectToScreen(held.Pane.ConvertRectToView(new CGRect(at.Left, at.Top, at.Width, at.Height), aView: null))).IfNone(CGRect.Empty);
    }

    public nuint GetCharacterIndex(CGPoint point)
        => (from session in Session
            where !session.Rules.Secret
            from held in _held
            from window in Optional(held.Pane.Window)
            let at = held.Pane.ConvertPointFromView(window.ConvertPointFromScreen(point), aView: null)
            let text = session.Selection.Text
            let starts = StringInfo.ParseCombiningCharacters(text)
            from item in toSeq(starts.Index()).Find(item => session.Bounds(item.Item, item.Index + 1 < starts.Length ? starts[item.Index + 1] : text.Length)
                .Contains((float)at.X, (float)at.Y))
            select (nuint)item.Item).IfNone((nuint)NSRange.NotFound);

    private Option<(int Start, int End)> Within(NSRange range)
        => Session.Bind(held => Within(range, held.Selection.Text.Length));

    private static Option<(int Start, int End)> Within(NSRange range, int length)
        => range.Location >= 0 && range.Location <= length && range.Length >= 0
            ? Some(((int)range.Location, (int)(range.Location + nint.Min(range.Length, length - range.Location))))
            : None;

    private static NSRange Ranged((int Start, int End) range) => new(range.Start, range.End - range.Start);

    // --- [EDITS]

    public void InsertText(NSObject text, NSRange replacementRange) {
        _settled = true;
        ignore(Session.Bind(_ => Written(text)).Map(written => Sent(new InputEvent.Inserted(written) {
            Replaced = Within(replacementRange),
        })));
    }

    public void SetMarkedText(NSObject text, NSRange selectedRange, NSRange replacementRange)
        => ignore(from session in Session
                  from written in Written(text)
                  let selected = Within(selectedRange, written.Length).IfNone((written.Length, written.Length))
                  select Sent(new InputEvent.Composed(new TextSelection(written, selected.Start, selected.End)) {
                      Replaced = Within(replacementRange, session.Selection.Text.Length),
                  }));

    public void UnmarkText() {
        _settled = true;
        Session.Bind(static held => held.Selection.Marked.Map(marked => held.Selection.Text[marked.Start..marked.End]))
            .Iter(marked => ignore(Sent(new InputEvent.Inserted(marked))));
    }

    [Export("doCommandBySelector:")]
    public void Commanded(Selector _)
        => _held.Iter(static held => Optional(NSApplication.SharedApplication.CurrentEvent)
            .Filter(static pressed => pressed.Type is NSEventType.KeyDown).Iter(pressed => ignore(held.Struck(pressed))));

    private static Option<string> Written(NSObject text)
        => Optional(text switch {
            NSAttributedString attributed => attributed.Value,
            _ => text.ToString(),
        });

    private bool Sent(InputEvent input) => _held.Exists(held => held.Sent(input));
}
