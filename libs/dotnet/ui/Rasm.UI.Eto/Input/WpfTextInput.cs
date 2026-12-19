using System.Runtime.Versioning;
using System.Windows;
using Eto.Forms;
using Rasm.UI.Editing;
using Rasm.UI.Input;

namespace Rasm.UI.Eto.Input;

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
    private bool _composing;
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

    internal bool SupportsSelectedRangeQuery => false;

    internal bool SupportsClauseAttributes => false;

    internal bool Active => _composing;

    // --- [LIFECYCLE]

    internal Unit Synced(Option<TextSession> next) {
        if (_disposed) return unit;
        bool imeAllowed = next.Exists(static session => !session.Rules.Secret && !session.ReadOnly);
        System.Windows.Input.InputMethod.SetIsInputMethodEnabled(_element, imeAllowed);
        System.Windows.Input.InputMethod.SetIsInputMethodSuspended(_element, !imeAllowed && next.IsSome);
        Option<Key> nextField = next.Map(static session => session.Field);
        bool fieldChanged = _field != nextField;
        bool clearedExternally = !fieldChanged && _composing && next.ForAll(static session => !session.Selection.HasMarkedText);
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
        _composing = false;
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

    private void Updated(System.Windows.Input.TextCompositionEventArgs args) {
        if (_disposed || _suppressing) return;
        Option<TextSession> session = _current();
        if (!session.Exists(static held => !held.ReadOnly && !held.Rules.Secret)) return;
        string composed = args.TextComposition.CompositionText ?? "";
        if (composed.Length is 0) return;
        _active = Some(args.TextComposition);
        _composing = true;
        args.Handled = session.Exists(held => _send(held.Pane, new InputEvent.Composed(composed, composed.Length) {
            Field = held.Field,
            Revision = held.Revision,
        }));
    }

    private void Committed(System.Windows.Input.TextCompositionEventArgs args) {
        if (_disposed) return;
        if (_suppressing) {
            _active = None;
            _composing = false;
            args.Handled = true;
            return;
        }

        bool wasComposing = _composing;
        _active = None;
        _composing = false;
        Option<TextSession> session = _current();
        if (!session.Exists(static held => !held.ReadOnly)) return;
        string text = args.Text ?? "";
        if (text.Length is 1 && char.IsControl(text[0])) return;
        if (text.Length > 0) {
            args.Handled = session.Exists(held => _send(held.Pane, new InputEvent.Inserted(text) {
                Field = held.Field,
                Revision = held.Revision,
                Unmark = wasComposing,
            }));
        } else if (wasComposing) {
            args.Handled = session.Exists(held => _send(held.Pane, new InputEvent.Inserted("") {
                Field = held.Field,
                Revision = held.Revision,
                Unmark = true,
            }));
        }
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
