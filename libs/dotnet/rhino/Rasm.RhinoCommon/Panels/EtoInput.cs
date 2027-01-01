using System.Runtime.Versioning;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using SkiaSharp;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EtoTextInput : IDisposable {
    private readonly Drawable _surface;
    private readonly Func<Option<TextSession>> _current;
    private readonly Func<InputEvent, bool> _send;
    private readonly Func<Key, SKRect, Option<RectangleF>> _placed;

    private Option<(Key Pane, Key Field)> _editor;
    private Option<TextSession> _ending;
    private bool _marked;
    private bool _suppressing;

    internal bool Composing => _marked || _ending.IsSome;

    public EtoTextInput(Drawable surface, Func<Option<TextSession>> current, Func<InputEvent, bool> send, Func<Key, SKRect, Option<RectangleF>> placed) {
        (_surface, _current, _send, _placed) = (surface, current, send, placed);
        surface.TextComposition += Composed;
        surface.TextInsertionBoundsRequested += Bounded;
    }

    public Unit Follow() {
        Option<TextSession> next = _current();
        Option<(Key Pane, Key Field)> editor = next.Map(static session => (session.Pane, session.Field));
        bool retired = editor != _editor || next.ForAll(static session => !session.IsComposing || session.ReadOnly || session.Rules.Secret);
        _editor = editor;
        if (retired) Cancel();
        if (EtoAppearance.Wpf(_surface)) EnableInputMethod(next.Exists(static session => !session.Rules.Secret && !session.ReadOnly));
        return unit;
    }

    public void Cancel() {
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

    public bool Insert(string text) {
        if (_suppressing) return true;
        (_marked, _ending) = (false, None);
        InputEvent.Inserted input = new(text) { Modifiers = Keyboard.Modifiers.KeyModifiers };
        return _current().Match(
            Some: session => !session.ReadOnly && Sent(session, input with { Unmark = session.IsComposing }),
            None: () => _send(input));
    }

    [SupportedOSPlatform("windows")]
    private void EnableInputMethod(bool enabled) {
        if (_surface.ControlObject is System.Windows.DependencyObject element) {
            System.Windows.Input.InputMethod.SetIsInputMethodEnabled(element, enabled);
            System.Windows.Input.InputMethod.SetIsInputMethodSuspended(element, !enabled && _editor.IsSome);
        }
    }

    private bool Sent(TextSession session, InputEvent.TextInput input) => _send(session.Stamp(input));

    private void Composed(object? sender, TextCompositionEventArgs args) {
        if (_suppressing) {
            args.Handled = true;
            return;
        }

        Option<TextSession> editable = _current().Filter(static session => !session.ReadOnly && !session.Rules.Secret);
        if (args.IsActive) {
            (_marked, _ending) = (editable.IsSome, None);
            args.Handled = editable.Exists(session => Sent(session, new InputEvent.Composed(args.Text, args.Text.Length)));
        } else {
            _marked = false;
            _ending = editable.Filter(static session => session.IsComposing);
            _ending.Iter(session => EtoPaneHost.Main.Post(() => Ended(session)));
            args.Handled = _ending.IsSome;
        }
    }

    private void Ended(TextSession ended) {
        if (!_ending.Exists(held => ReferenceEquals(held, ended))) return;
        _ending = None;
        _current().Filter(session => session.Pane == ended.Pane && session.Field == ended.Field
            && session.Revision == ended.Revision && session.IsComposing)
            .Iter(session => ignore(Sent(session, new InputEvent.TextInput.CancelComposition())));
    }

    private void Bounded(object? sender, TextInsertionBoundsEventArgs args)
        => args.Bounds = (from session in _current()
                          let range = session.Selection.Marked.IfNone(session.Selection.Range)
                          from area in _placed(session.Pane, session.FirstLine(range.Start, range.End))
                          select area).ToNullable();

    public void Dispose() {
        _surface.TextComposition -= Composed;
        _surface.TextInsertionBoundsRequested -= Bounded;
        Cancel();
        _editor = None;
        if (EtoAppearance.Wpf(_surface)) EnableInputMethod(enabled: true);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EtoInput {
    extension(Keys keys) {
        public KeyModifiers KeyModifiers {
            get {
                (Keys primary, Keys alternate) = (Application.Instance.CommonModifier, Application.Instance.AlternateModifier);
                return Held(primary, KeyModifiers.Primary) | Held(alternate, KeyModifiers.Option) | Held(Keys.Shift, KeyModifiers.Shift)
                    | Held(Keys.Control & ~(primary | alternate), KeyModifiers.Control);

                KeyModifiers Held(Keys mask, KeyModifiers flag) => (keys & mask) is Keys.None ? KeyModifiers.None : flag;
            }
        }
    }

    extension(KeyEventArgs args) {
        public Option<(KeyEquivalent Key, KeyModifiers Modifiers)> Stroke
            => Some<KeyEquivalent>(args.Key switch {
                >= Keys.A and <= Keys.Z => (char)('a' + (args.Key - Keys.A)),
                >= Keys.D0 and <= Keys.D9 => (char)('0' + (args.Key - Keys.D0)),
                >= Keys.Keypad0 and <= Keys.Keypad9 => ConsoleKey.NumPad0 + (args.Key - Keys.Keypad0),
                >= Keys.F1 and <= Keys.F12 => ConsoleKey.F1 + (args.Key - Keys.F1),
                >= Keys.F13 and <= Keys.F24 => ConsoleKey.F13 + (args.Key - Keys.F13),
                Keys.ContextMenu => ConsoleKey.Applications,
                Keys.Tab => ConsoleKey.Tab,
                Keys.Enter => ConsoleKey.Enter,
                Keys.Escape => ConsoleKey.Escape,
                Keys.Space => ConsoleKey.Spacebar,
                Keys.Backspace => ConsoleKey.Backspace,
                Keys.Delete => ConsoleKey.Delete,
                Keys.Insert => ConsoleKey.Insert,
                Keys.Home => ConsoleKey.Home,
                Keys.End => ConsoleKey.End,
                Keys.PageUp => ConsoleKey.PageUp,
                Keys.PageDown => ConsoleKey.PageDown,
                Keys.Left => ConsoleKey.LeftArrow,
                Keys.Right => ConsoleKey.RightArrow,
                Keys.Up => ConsoleKey.UpArrow,
                Keys.Down => ConsoleKey.DownArrow,
                Keys.Minus => '-',
                Keys.Subtract => ConsoleKey.Subtract,
                Keys.Add => ConsoleKey.Add,
                Keys.Multiply => ConsoleKey.Multiply,
                Keys.Equal => '=',
                Keys.Comma => ',',
                Keys.Period => '.',
                Keys.Decimal => ConsoleKey.Decimal,
                Keys.Semicolon => ';',
                Keys.Slash => '/',
                Keys.Divide => ConsoleKey.Divide,
                Keys.Grave => '`',
                Keys.LeftBracket => '[',
                Keys.Backslash => '\\',
                Keys.RightBracket => ']',
                Keys.Quote => '\'',
                _ => default,
            }).Filter(static key => key.Value is not null).Map(key => (key, args.Modifiers.KeyModifiers));
    }

    extension(MouseButtons buttons) {
        public Option<PointerButton> Button
            => buttons.HasFlag(MouseButtons.Primary) ? PointerButton.Primary : buttons.HasFlag(MouseButtons.Alternate) ? PointerButton.Secondary
                : buttons.HasFlag(MouseButtons.Middle) ? PointerButton.Auxiliary : None;
    }

    extension(CursorShape shape) {
        public Cursor Cursor
            => Cursors.Cached(shape.Map(
                @default: CursorType.Default, pointer: CursorType.Pointer, text: CursorType.IBeam, crosshair: CursorType.Crosshair, move: CursorType.SizeAll,
                grab: CursorType.Move, grabbing: CursorType.Move, columnResize: CursorType.VerticalSplit, rowResize: CursorType.HorizontalSplit, notAllowed: CursorType.NotAllowed));
    }

    extension(Control owner) {
        public Option<string> Browse(FileRules rules, Option<string> current)
            => owner.Browse(rules, current, None, None, several: false).Head;

        internal Seq<string> Browse(FileRules rules, Option<string> current, Option<string> title, Option<string> folder, bool several) {
            using CommonDialog dialog = rules.Choice.Switch(several,
                open: static CommonDialog (multiple) => new OpenFileDialog { MultiSelect = multiple },
                save: static CommonDialog (_) => new SaveFileDialog(),
                folder: static CommonDialog (_) => new SelectFolderDialog());
            if (dialog is FileDialog file) {
                title.Iter(text => file.Title = text);
                folder.Iter(path => file.Directory = new Uri(path));
                rules.Kinds.Iter(kind => file.Filters.Add(new FileFilter(kind.Name, [.. kind.Extensions.Map(static extension => $".{extension.TrimStart('.')}")])));
                current.Iter(path => file.FileName = path);
            } else if (dialog is SelectFolderDialog selected) {
                title.Iter(text => selected.Title = text);
                (folder || current).Iter(path => selected.Directory = path);
            }

            return dialog.ShowDialog(owner) is DialogResult.Ok ? dialog switch {
                OpenFileDialog open => toSeq(open.Filenames).Strict(),
                FileDialog chosen => Optional(chosen.FileName).ToSeq(),
                SelectFolderDialog picked => Optional(picked.Directory).ToSeq(),
                _ => [],
            } : [];
        }
    }
}
