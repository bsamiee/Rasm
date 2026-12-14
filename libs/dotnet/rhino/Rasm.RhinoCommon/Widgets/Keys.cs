using System.Collections.Generic;
using AppKit;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct WidgetKey {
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

    private static readonly FrozenDictionary<KeyboardKey, char> s_characters =
        Run(KeyboardKey.A, KeyboardKey.Z, (char)KeyboardKey.A)
            .Concat(Run(KeyboardKey.Num0, KeyboardKey.Num9, (char)KeyboardKey.Num0))
            .Concat(Run(KeyboardKey.F1, KeyboardKey.F12, (char)NSFunctionKey.F1))
            .Concat([
                (KeyboardKey.Tab, '\t'),
                (KeyboardKey.PageUp, (char)NSFunctionKey.PageUp),
                (KeyboardKey.PageDown, (char)NSFunctionKey.PageDown),
                (KeyboardKey.Home, (char)NSFunctionKey.Home),
                (KeyboardKey.End, (char)NSFunctionKey.End),
                (KeyboardKey.Semicolon, ';'),
                (KeyboardKey.Equal, '='),
                (KeyboardKey.Comma, ','),
                (KeyboardKey.Minus, '-'),
                (KeyboardKey.Period, '.'),
                (KeyboardKey.Slash, '/'),
                (KeyboardKey.Grave, '`'),
                (KeyboardKey.LeftBracket, '['),
                (KeyboardKey.BackSlash, '\\'),
                (KeyboardKey.RightBracket, ']'),
                (KeyboardKey.Quote, '\''),
            ])
            .ToFrozenDictionary(static row => row.Item1, static row => row.Item2);

    private static IEnumerable<(KeyboardKey Key, char Character)> Run(KeyboardKey first, KeyboardKey last, char start)
        => Enumerable.Range(0, last - first + 1).Select(at => (first + at, (char)(start + at)));

    public static Option<WidgetKey> From(KeyboardKey key, ModifierKey modifiers = ModifierKey.None)
        => s_characters.TryGetValue(key, out char character) ? new WidgetKey(character, modifiers) : None;

    internal bool IsSupported
        => (Modifiers & ~ModifierMasks.Supported) is ModifierKey.None
        && (Character is '\t' or '\r' or '\e' or '\u007f' || (!char.IsControl(Character) && !char.IsSurrogate(Character)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModifierMasks {
    private static readonly ImmutableArray<(ModifierKey Key, NSEventModifierMask Mask)> s_masks = [
        (ModifierKey.MacCommand, NSEventModifierMask.CommandKeyMask),
        (ModifierKey.MacControl, NSEventModifierMask.ControlKeyMask),
        (ModifierKey.Shift, NSEventModifierMask.ShiftKeyMask),
        (ModifierKey.Alt, NSEventModifierMask.AlternateKeyMask),
    ];

    internal static ModifierKey Supported { get; } = s_masks.Aggregate(ModifierKey.None, static (all, row) => all | row.Key);

    extension(ModifierKey modifiers) {
        internal NSEventModifierMask AppKitMask
            => s_masks.Aggregate((Held: modifiers, Mask: default(NSEventModifierMask)), static (state, row) => state.Held.HasFlag(row.Key) ? (state.Held, state.Mask | row.Mask) : state).Mask;
    }
}
