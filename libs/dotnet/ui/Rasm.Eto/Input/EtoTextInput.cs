using System.Runtime.Versioning;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Eto.Styling;
using Rasm.Skia.Input;

namespace Rasm.Eto.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class EtoTextInput : IDisposable {
    private readonly Drawable _surface;
    private readonly Func<Option<TextSession>> _current;
    private readonly Func<Key, InputEvent, bool> _send;
    private readonly Func<Option<Key>> _keyboard;
    private readonly Func<TextSession, RectangleF?> _bounds;

    private Option<(Key Pane, Key Field)> _editor;
    private Option<TextSession> _ending;
    private bool _marked;
    private bool _suppressing;

    internal EtoTextInput(
        Drawable surface, Func<Option<TextSession>> current, Func<Option<Key>> keyboard, Func<Key, InputEvent, bool> send,
        Func<TextSession, RectangleF?> bounds) {
        (_surface, _current, _keyboard, _send, _bounds) = (surface, current, keyboard, send, bounds);
        surface.TextInput += Inserted;
        surface.TextComposition += Composed;
        surface.TextInsertionBoundsRequested += Bounded;
    }

    internal Unit Followed(Option<TextSession> next) {
        Option<(Key Pane, Key Field)> editor = next.Map(static session => (session.Pane, session.Field));
        bool retired = editor != _editor || next.ForAll(static session => !session.IsComposing || session.ReadOnly || session.Rules.Secret);
        _editor = editor;
        if (retired) Cancelled();
        if (EtoAppearance.Wpf(_surface)) EnableInputMethod(next.Exists(static session => !session.Rules.Secret && !session.ReadOnly));
        return unit;
    }

    [SupportedOSPlatform("windows")]
    private void EnableInputMethod(bool enabled) {
        if (_surface.ControlObject is System.Windows.DependencyObject element) {
            System.Windows.Input.InputMethod.SetIsInputMethodEnabled(element, enabled);
            System.Windows.Input.InputMethod.SetIsInputMethodSuspended(element, !enabled && _editor.IsSome);
        }
    }

    internal void Cancelled() {
        bool marked = _marked;
        (_marked, _ending) = (false, None);
        if (!marked) return;
        _suppressing = true;
        try {
            _surface.CancelTextComposition();
        } finally {
            _suppressing = false;
        }
    }

    private void Inserted(object? sender, TextInputEventArgs args) {
        if (_suppressing) {
            args.Cancel = true;
            return;
        }

        (_marked, _ending) = (false, None);
        InputEvent.Inserted input = new(args.Text) { Modifiers = Panes.RasterPaneHost.Modifiers(Keyboard.Modifiers) };
        args.Cancel = _current().Match(
            Some: session => !session.ReadOnly && _send(session.Pane, session.Stamp(input with { Unmark = session.IsComposing })),
            None: () => _keyboard().Exists(pane => _send(pane, input)));
    }

    private void Composed(object? sender, TextCompositionEventArgs args) {
        if (_suppressing) {
            args.Handled = true;
            return;
        }

        Option<TextSession> editable = _current().Filter(static session => !session.ReadOnly && !session.Rules.Secret);
        if (args.IsActive) {
            (_marked, _ending) = (editable.IsSome, None);
            args.Handled = editable.Exists(session => _send(session.Pane, session.Stamp(new InputEvent.Composed(args.Text, args.Text.Length))));
        } else {
            _marked = false;
            _ending = editable.Filter(static session => session.IsComposing);
            _ending.Iter(session => ignore(PaneHost.PostUi(() => Ended(session))));
            args.Handled = _ending.IsSome;
        }
    }

    private void Ended(TextSession ended) {
        if (!_ending.Exists(held => ReferenceEquals(held, ended))) return;
        _ending = None;
        _current().Filter(session => session.Pane == ended.Pane && session.Field == ended.Field
            && session.Revision == ended.Revision && session.IsComposing)
            .Iter(session => ignore(_send(session.Pane, new InputEvent.Perform(InputAction.Cancel, new EventTarget.Focused()))));
    }

    private void Bounded(object? sender, TextInsertionBoundsEventArgs args)
        => args.Bounds = _current().Match(Some: _bounds, None: static () => null);

    public void Dispose() {
        _surface.TextInput -= Inserted;
        _surface.TextComposition -= Composed;
        _surface.TextInsertionBoundsRequested -= Bounded;
        Cancelled();
        _editor = None;
        if (EtoAppearance.Wpf(_surface)) EnableInputMethod(enabled: true);
    }
}
