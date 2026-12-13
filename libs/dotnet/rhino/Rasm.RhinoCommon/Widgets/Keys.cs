using AppKit;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct WidgetKey {
    private const ModifierKey SupportedModifiers = ModifierKey.MacCommand | ModifierKey.MacControl | ModifierKey.Shift | ModifierKey.Alt;

    public char Character { get; }

    public ModifierKey Modifiers { get; }

    public WidgetKey(char character, ModifierKey modifiers = ModifierKey.None)
        => (Character, Modifiers) = character switch {
            '\n' or '\u0003' => ('\r', modifiers),
            '\b' => ('\u007f', modifiers),
            '\u0019' => ('\t', modifiers | ModifierKey.Shift),
            _ when char.IsAsciiLetter(character) => (char.ToLowerInvariant(character), modifiers),
            _ => (character, modifiers),
        };

    public WidgetKey(NSFunctionKey key, ModifierKey modifiers = ModifierKey.None) : this(checked((char)key), modifiers) { }

    public static Option<WidgetKey> From(KeyboardKey key, ModifierKey modifiers = ModifierKey.None) {
        Option<char> character = key switch {
            (>= KeyboardKey.A and <= KeyboardKey.Z) or (>= KeyboardKey.Num0 and <= KeyboardKey.Num9) => (char)key,
            >= KeyboardKey.F1 and <= KeyboardKey.F12 => (char)(NSFunctionKey.F1 + (key - KeyboardKey.F1)),
            KeyboardKey.Tab => '\t',
            KeyboardKey.PageUp => (char)NSFunctionKey.PageUp,
            KeyboardKey.PageDown => (char)NSFunctionKey.PageDown,
            KeyboardKey.Home => (char)NSFunctionKey.Home,
            KeyboardKey.End => (char)NSFunctionKey.End,
            KeyboardKey.Semicolon => ';',
            KeyboardKey.Equal => '=',
            KeyboardKey.Comma => ',',
            KeyboardKey.Minus => '-',
            KeyboardKey.Period => '.',
            KeyboardKey.Slash => '/',
            KeyboardKey.Grave => '`',
            KeyboardKey.LeftBracket => '[',
            KeyboardKey.BackSlash => '\\',
            KeyboardKey.RightBracket => ']',
            KeyboardKey.Quote => '\'',
            _ => None,
        };
        return character.Map(value => new WidgetKey(value, modifiers));
    }

    internal bool IsSupported
        => (Modifiers & ~SupportedModifiers) is ModifierKey.None
        && (Character is '\t' or '\r' or '\e' or '\u007f' || (!char.IsControl(Character) && !char.IsSurrogate(Character)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModifierMasks {
    extension(ModifierKey modifiers) {
        internal NSEventModifierMask AppKitMask
            => (modifiers.HasFlag(ModifierKey.MacCommand) ? NSEventModifierMask.CommandKeyMask : default)
            | (modifiers.HasFlag(ModifierKey.MacControl) ? NSEventModifierMask.ControlKeyMask : default)
            | (modifiers.HasFlag(ModifierKey.Shift) ? NSEventModifierMask.ShiftKeyMask : default)
            | (modifiers.HasFlag(ModifierKey.Alt) ? NSEventModifierMask.AlternateKeyMask : default);
    }
}
