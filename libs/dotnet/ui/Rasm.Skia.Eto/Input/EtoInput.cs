using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing.Properties;
using Rasm.Skia.Input;

namespace Rasm.Skia.Eto.Input;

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
