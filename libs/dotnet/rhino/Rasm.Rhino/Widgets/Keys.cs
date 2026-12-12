using AppKit;
using Rhino.UI;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct WidgetKey {
    public char Character { get; }

    public bool Shift { get; }

    public WidgetKey(char character, bool shift = false) =>
        (Character, Shift) = (character switch {
            '\n' or '\u0003' => '\r',
            '\b' => '\u007f',
            '\u0019' => '\t',
            _ when char.IsAsciiLetter(character) => char.ToLowerInvariant(character),
            _ => character,
        }, shift);

    public WidgetKey(NSFunctionKey key, bool shift = false) : this(checked((char)key), shift) { }

    public static Option<WidgetKey> From(KeyboardKey key, bool shift = false) =>
        key switch {
            (>= KeyboardKey.A and <= KeyboardKey.Z) or (>= KeyboardKey.Num0 and <= KeyboardKey.Num9) => new WidgetKey((char)key, shift),
            >= KeyboardKey.F1 and <= KeyboardKey.F12 => new WidgetKey(NSFunctionKey.F1 + (key - KeyboardKey.F1), shift),
            KeyboardKey.Tab => new WidgetKey('\t', shift),
            KeyboardKey.PageUp => new WidgetKey(NSFunctionKey.PageUp, shift),
            KeyboardKey.PageDown => new WidgetKey(NSFunctionKey.PageDown, shift),
            KeyboardKey.Home => new WidgetKey(NSFunctionKey.Home, shift),
            KeyboardKey.End => new WidgetKey(NSFunctionKey.End, shift),
            KeyboardKey.Semicolon => new WidgetKey(';', shift),
            KeyboardKey.Equal => new WidgetKey('=', shift),
            KeyboardKey.Comma => new WidgetKey(',', shift),
            KeyboardKey.Minus => new WidgetKey('-', shift),
            KeyboardKey.Period => new WidgetKey('.', shift),
            KeyboardKey.Slash => new WidgetKey('/', shift),
            KeyboardKey.Grave => new WidgetKey('`', shift),
            KeyboardKey.LeftBracket => new WidgetKey('[', shift),
            KeyboardKey.BackSlash => new WidgetKey('\\', shift),
            KeyboardKey.RightBracket => new WidgetKey(']', shift),
            KeyboardKey.Quote => new WidgetKey('\'', shift),
            _ => None,
        };

    internal bool IsSupported => Character is '\t' or '\r' or '\e' or '\u007f' || (!char.IsControl(Character) && !char.IsSurrogate(Character));
}
