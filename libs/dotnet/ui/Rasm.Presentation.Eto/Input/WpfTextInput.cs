using System.Runtime.Versioning;
using System.Windows;
using Eto.Forms;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Input;

namespace Rasm.Presentation.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed class WpfTextInput : IDisposable {

    // --- [STATE]

    private readonly UIElement _element;
    private readonly Func<Option<TextSession>> _current;
    private readonly Func<Key, InputEvent, bool> _send;
    private readonly System.Windows.Input.TextCompositionEventHandler _started;
    private readonly System.Windows.Input.TextCompositionEventHandler _updated;
    private readonly System.Windows.Input.TextCompositionEventHandler _committed;
    private Option<System.Windows.Input.TextComposition> _active;
    private Option<Key> _field;
    private bool _suppressing;
    private bool _disposed;

    private WpfTextInput(UIElement element, Func<Option<TextSession>> current, Func<Key, InputEvent, bool> send) {
        (_element, _current, _send) = (element, current, send);
        _started = (_, args) => Updated(args);
        _updated = (_, args) => Updated(args);
        _committed = (_, args) => Committed(args);
        System.Windows.Input.TextCompositionManager.AddPreviewTextInputStartHandler(_element, _started);
        System.Windows.Input.TextCompositionManager.AddPreviewTextInputUpdateHandler(_element, _updated);
        System.Windows.Input.TextCompositionManager.AddPreviewTextInputHandler(_element, _committed);
    }

    internal static Option<WpfTextInput> Attached(Drawable surface, Func<Option<TextSession>> current, Func<Key, InputEvent, bool> send)
        => Optional(surface.ControlObject as UIElement).Map(element => new WpfTextInput(element, current, send));

    // --- [LIFECYCLE]

    internal Unit Synced(Option<TextSession> next) {
        if (_disposed) return unit;
        bool imeAllowed = next.Exists(static session => !session.Rules.Secret && !session.ReadOnly);
        System.Windows.Input.InputMethod.SetIsInputMethodEnabled(_element, imeAllowed);
        System.Windows.Input.InputMethod.SetIsInputMethodSuspended(_element, !imeAllowed && next.IsSome);
        Option<Key> nextField = next.Map(static session => session.Field);
        bool fieldChanged = _field != nextField;
        bool clearedExternally = !fieldChanged && _active.IsSome && next.ForAll(static session => !session.Selection.HasMarkedText);
        if (fieldChanged || clearedExternally) CompleteActive();
        _field = nextField;
        return unit;
    }

    internal Unit Cancelled() {
        if (_disposed) return unit;
        CompleteActive();
        return unit;
    }

    private void CompleteActive() {
        Option<System.Windows.Input.TextComposition> active = _active;
        _active = None;
        active.Iter(composition => {
            _suppressing = true;
            try {
                System.Windows.Input.TextCompositionManager.CompleteComposition(composition);
            } finally {
                _suppressing = false;
            }
        });
    }

    // --- [EVENTS]

    private void Updated(System.Windows.Input.TextCompositionEventArgs args)
        => (from text in Optional(args.TextComposition.CompositionText)
            where !_disposed && !_suppressing && text.Length > 0
            from session in _current().Filter(static held => !held.ReadOnly && !held.Rules.Secret)
            select (Text: text, Session: session)).Iter(held => {
                _active = Some(args.TextComposition);
                args.Handled = _send(held.Session.Pane, new InputEvent.Composed(held.Text, held.Text.Length) {
                    Field = held.Session.Field,
                    Revision = held.Session.Revision,
                });
            });

    private void Committed(System.Windows.Input.TextCompositionEventArgs args) {
        if (_disposed) return;
        if (_suppressing) {
            _active = None;
            args.Handled = true;
            return;
        }

        bool wasComposing = _active.IsSome;
        _active = None;
        Option<string> written = args.Text switch {
            { Length: 1 } text when char.IsControl(text[0]) => None,
            { Length: > 0 } text => Some(text),
            _ => wasComposing ? Some("") : None,
        };
        (from text in written
         from session in _current().Filter(static held => !held.ReadOnly)
         select (Text: text, Session: session)).Iter(held => args.Handled = _send(held.Session.Pane, new InputEvent.Inserted(held.Text) {
             Field = held.Session.Field,
             Revision = held.Session.Revision,
             Unmark = wasComposing,
         }));
    }

    // --- [RELEASE]

    public void Dispose() {
        if (_disposed) return;
        _disposed = true;
        CompleteActive();
        System.Windows.Input.TextCompositionManager.RemovePreviewTextInputStartHandler(_element, _started);
        System.Windows.Input.TextCompositionManager.RemovePreviewTextInputUpdateHandler(_element, _updated);
        System.Windows.Input.TextCompositionManager.RemovePreviewTextInputHandler(_element, _committed);
        System.Windows.Input.InputMethod.SetIsInputMethodEnabled(_element, value: true);
        System.Windows.Input.InputMethod.SetIsInputMethodSuspended(_element, value: false);
    }
}
