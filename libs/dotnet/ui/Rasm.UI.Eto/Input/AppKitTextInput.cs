using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.UI.Input;

namespace Rasm.UI.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Register("RasmAppKitTextInput")]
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

    // --- [RANGES]

    public NSRange SelectedRange => Session.Map(static held => Ranged(held.Selection.Range)).IfNone(Ranged((0, 0)));

    public NSRange MarkedRange => Session.Bind(static held => held.Selection.Marked).Map(Ranged).IfNone(new NSRange(NSRange.NotFound, 0));

    public bool HasMarkedText => Session.Exists(static held => held.Selection.Marked.IsSome);

    public NSString[] ValidAttributesForMarkedText => [];

    public NSAttributedString? GetAttributedSubstring(NSRange proposedRange, out NSRange actualRange) {
        actualRange = proposedRange;
        return Session.Filter(static held => !held.Rules.Secret).Map(held => {
            int start = int.Clamp((int)proposedRange.Location, 0, held.Selection.Text.Length);
            return new NSAttributedString(held.Selection.Text[start..int.Clamp(start + (int)proposedRange.Length, start, held.Selection.Text.Length)]);
        }).ValueUnsafe();
    }

    public CGRect GetFirstRect(NSRange characterRange, out NSRange actualRange) {
        actualRange = characterRange;
        return (from session in Session
                from held in _held
                from window in Optional(held.Pane.Window)
                let at = session.Bounds((int)characterRange.Location, (int)(characterRange.Location + characterRange.Length))
                select window.ConvertRectToScreen(held.Pane.ConvertRectToView(new CGRect(at.Left, at.Top, at.Width, at.Height), aView: null))).IfNone(CGRect.Empty);
    }

    public nuint GetCharacterIndex(CGPoint point) => (nuint)NSRange.NotFound;

    private static NSRange Ranged((int Start, int End) range) => new(range.Start, range.End - range.Start);

    // --- [EDITS]

    public void InsertText(NSObject text, NSRange replacementRange) {
        _settled = true;
        ignore(Written(text).Map(written => Sent(new InputEvent.Inserted(written) {
            Replaced = replacementRange.Location == NSRange.NotFound ? None : Some(((int)replacementRange.Location, (int)(replacementRange.Location + replacementRange.Length))),
        })));
    }

    public void SetMarkedText(NSObject text, NSRange selectedRange, NSRange replacementRange)
        => ignore(Written(text).Map(written => Sent(new InputEvent.Composed(written, (int)selectedRange.Location))));

    public void UnmarkText() {
        _settled = true;
        Session.Bind(static held => held.Selection.Marked.Map(marked => held.Selection.Text[marked.Start..marked.End])).Iter(marked => ignore(Sent(new InputEvent.Inserted(marked))));
    }

    [Export("doCommandBySelector:")]
    public void Commanded(Selector _)
        => _held.Iter(static held => Optional(NSApplication.SharedApplication.CurrentEvent).Filter(static pressed => pressed.Type is NSEventType.KeyDown).Iter(pressed => ignore(held.Struck(pressed))));

    private static Option<string> Written(NSObject text)
        => Optional(text switch {
            NSAttributedString attributed => attributed.Value,
            _ => text.ToString(),
        });

    private bool Sent(InputEvent input) => _held.Exists(held => held.Sent(input));
}
