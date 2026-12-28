using System.ComponentModel;
using System.Runtime.Versioning;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using SkiaSharp;

namespace Rasm.Skia.Eto;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Text typed into a field drawn on a Drawable, with what an input method composes and the place of its window. Someone else's Drawable gets its own input back when this is disposed")]
public sealed class EtoTextInput : IDisposable {
    private readonly Drawable _surface;
    private readonly Func<Option<TextSession>> _current;
    private readonly Func<InputEvent, bool> _send;
    private readonly Func<Key, SKRect, Option<RectangleF>> _placed;

    private Option<(Key Pane, Key Field)> _editor;
    private Option<TextSession> _ending;
    private bool _marked;
    private bool _suppressing;

    [Description("Reads the field that has the keyboard, sends what is typed with its pane where a field has it, and puts an area of a pane on the Drawable")]
    public EtoTextInput(Drawable surface, Func<Option<TextSession>> current, Func<InputEvent, bool> send, Func<Key, SKRect, Option<RectangleF>> placed) {
        (_surface, _current, _send, _placed) = (surface, current, send, placed);
        surface.TextComposition += Composed;
        surface.TextInsertionBoundsRequested += Bounded;
    }

    [Description("Call it each time the panes show something new")]
    public Unit Follow() {
        Option<TextSession> next = _current();
        Option<(Key Pane, Key Field)> editor = next.Map(static session => (session.Pane, session.Field));
        bool retired = editor != _editor || next.ForAll(static session => !session.IsComposing || session.ReadOnly || session.Rules.Secret);
        _editor = editor;
        if (retired) Cancel();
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

    [Description("Ends what an input method composes, with nothing sent")]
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

    [Description("Hands on the text of a TextInput event, and answers whether the panes took it")]
    public bool Insert(string text) {
        if (_suppressing) return true;
        (_marked, _ending) = (false, None);
        InputEvent.Inserted input = new(text) { Modifiers = Keyboard.Modifiers.KeyModifiers };
        return _current().Match(
            Some: session => !session.ReadOnly && Sent(session, session.Stamp(input with { Unmark = session.IsComposing })),
            None: () => _send(input));
    }

    private bool Sent(TextSession session, InputEvent input) => _send(input with { Pane = session.Pane });

    private void Composed(object? sender, TextCompositionEventArgs args) {
        if (_suppressing) {
            args.Handled = true;
            return;
        }

        Option<TextSession> editable = _current().Filter(static session => !session.ReadOnly && !session.Rules.Secret);
        if (args.IsActive) {
            (_marked, _ending) = (editable.IsSome, None);
            args.Handled = editable.Exists(session => Sent(session, session.Stamp(new InputEvent.Composed(args.Text, args.Text.Length))));
        } else {
            _marked = false;
            _ending = editable.Filter(static session => session.IsComposing);
            _ending.Iter(session => ignore(UiThread.Post(() => Ended(session))));
            args.Handled = _ending.IsSome;
        }
    }

    private void Ended(TextSession ended) {
        if (!_ending.Exists(held => ReferenceEquals(held, ended))) return;
        _ending = None;
        _current().Filter(session => session.Pane == ended.Pane && session.Field == ended.Field
            && session.Revision == ended.Revision && session.IsComposing)
            .Iter(session => ignore(Sent(session, new InputEvent.Perform(InputAction.Cancel))));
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
                return Seq(
                        (Mask: primary, Flag: KeyModifiers.Primary),
                        (Mask: alternate, Flag: KeyModifiers.Option),
                        (Mask: Keys.Shift, Flag: KeyModifiers.Shift),
                        (Mask: Keys.Control & ~(primary | alternate), Flag: KeyModifiers.Control))
                    .Filter(row => (keys & row.Mask) is not Keys.None)
                    .Fold(KeyModifiers.None, static (held, row) => held | row.Flag);
            }
        }
    }

    extension(KeyEventArgs args) {
        public Option<(KeyEquivalent Key, KeyModifiers Modifiers)> Stroke
            => (args.Key switch {
                >= Keys.A and <= Keys.Z => Some<KeyEquivalent>((char)('a' + (args.Key - Keys.A))),
                >= Keys.D0 and <= Keys.D9 => Some<KeyEquivalent>((char)('0' + (args.Key - Keys.D0))),
                >= Keys.Keypad0 and <= Keys.Keypad9 => Some<KeyEquivalent>(ConsoleKey.NumPad0 + (args.Key - Keys.Keypad0)),
                >= Keys.F1 and <= Keys.F12 => Some<KeyEquivalent>(ConsoleKey.F1 + (args.Key - Keys.F1)),
                >= Keys.F13 and <= Keys.F24 => Some<KeyEquivalent>(ConsoleKey.F13 + (args.Key - Keys.F13)),
                Keys.ContextMenu => Some<KeyEquivalent>(ConsoleKey.Applications),
                Keys.Tab => Some<KeyEquivalent>(ConsoleKey.Tab),
                Keys.Enter => Some<KeyEquivalent>(ConsoleKey.Enter),
                Keys.Escape => Some<KeyEquivalent>(ConsoleKey.Escape),
                Keys.Space => Some<KeyEquivalent>(ConsoleKey.Spacebar),
                Keys.Backspace => Some<KeyEquivalent>(ConsoleKey.Backspace),
                Keys.Delete => Some<KeyEquivalent>(ConsoleKey.Delete),
                Keys.Insert => Some<KeyEquivalent>(ConsoleKey.Insert),
                Keys.Home => Some<KeyEquivalent>(ConsoleKey.Home),
                Keys.End => Some<KeyEquivalent>(ConsoleKey.End),
                Keys.PageUp => Some<KeyEquivalent>(ConsoleKey.PageUp),
                Keys.PageDown => Some<KeyEquivalent>(ConsoleKey.PageDown),
                Keys.Left => Some<KeyEquivalent>(ConsoleKey.LeftArrow),
                Keys.Right => Some<KeyEquivalent>(ConsoleKey.RightArrow),
                Keys.Up => Some<KeyEquivalent>(ConsoleKey.UpArrow),
                Keys.Down => Some<KeyEquivalent>(ConsoleKey.DownArrow),
                Keys.Minus => Some<KeyEquivalent>('-'),
                Keys.Subtract => Some<KeyEquivalent>(ConsoleKey.Subtract),
                Keys.Add => Some<KeyEquivalent>(ConsoleKey.Add),
                Keys.Multiply => Some<KeyEquivalent>(ConsoleKey.Multiply),
                Keys.Equal => Some<KeyEquivalent>('='),
                Keys.Comma => Some<KeyEquivalent>(','),
                Keys.Period => Some<KeyEquivalent>('.'),
                Keys.Decimal => Some<KeyEquivalent>(ConsoleKey.Decimal),
                Keys.Semicolon => Some<KeyEquivalent>(';'),
                Keys.Slash => Some<KeyEquivalent>('/'),
                Keys.Divide => Some<KeyEquivalent>(ConsoleKey.Divide),
                Keys.Grave => Some<KeyEquivalent>('`'),
                Keys.LeftBracket => Some<KeyEquivalent>('['),
                Keys.Backslash => Some<KeyEquivalent>('\\'),
                Keys.RightBracket => Some<KeyEquivalent>(']'),
                Keys.Quote => Some<KeyEquivalent>('\''),
                _ => None,
            }).Map(key => (key, args.Modifiers.KeyModifiers));
    }

    extension(MouseButtons buttons) {
        public Option<PointerButton> Button
            => Seq((Held: MouseButtons.Primary, Button: PointerButton.Primary), (Held: MouseButtons.Alternate, Button: PointerButton.Secondary), (Held: MouseButtons.Middle, Button: PointerButton.Auxiliary))
                .Find(row => buttons.HasFlag(row.Held)).Map(static row => row.Button);
    }

    extension(CursorShape shape) {
        public Cursor Cursor
            => Cursors.Cached(shape.Map(
                @default: CursorType.Default, pointer: CursorType.Pointer, text: CursorType.IBeam, crosshair: CursorType.Crosshair, move: CursorType.SizeAll,
                grab: CursorType.Move, grabbing: CursorType.Move, columnResize: CursorType.VerticalSplit, rowResize: CursorType.HorizontalSplit, notAllowed: CursorType.NotAllowed));
    }

    // --- [FILES]

    extension(Control owner) {
        public Option<string> Browse(FileRules rules, Option<string> current)
            => rules.Choice.Switch((Owner: owner, Rules: rules, Current: current),
                open: static state => Filed(state.Owner, new OpenFileDialog(), state.Rules, state.Current),
                save: static state => Filed(state.Owner, new SaveFileDialog(), state.Rules, state.Current),
                folder: static state => Foldered(state.Owner, state.Current));
    }

    private static Option<string> Filed(Control owner, FileDialog dialog, FileRules rules, Option<string> current) {
        using FileDialog shown = dialog;
        rules.Kinds.Iter(kind => shown.Filters.Add(new FileFilter(kind.Name, [.. kind.Extensions.Map(static extension => $".{extension}")])));
        current.Iter(path => shown.FileName = path);
        return shown.ShowDialog(owner) is DialogResult.Ok ? Some(shown.FileName) : None;
    }

    private static Option<string> Foldered(Control owner, Option<string> current) {
        using SelectFolderDialog shown = new();
        current.Iter(path => shown.Directory = path);
        return shown.ShowDialog(owner) is DialogResult.Ok ? Some(shown.Directory) : None;
    }
}
