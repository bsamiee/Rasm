namespace Rasm.Skia.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MacKeys {
    public static Option<KeyEquivalent> Of(string characters, ushort code)
        => Keypad(code) || (characters is [var struck, ..] ? Some(Named(struck)) : None);

    public static Option<KeyEquivalent> Keypad(ushort code)
        => code switch {
            0x41 => Some<KeyEquivalent>(ConsoleKey.Decimal),
            0x43 => Some<KeyEquivalent>(ConsoleKey.Multiply),
            0x45 => Some<KeyEquivalent>(ConsoleKey.Add),
            0x4B => Some<KeyEquivalent>(ConsoleKey.Divide),
            0x4E => Some<KeyEquivalent>(ConsoleKey.Subtract),
            >= 0x52 and <= 0x59 => Some<KeyEquivalent>(ConsoleKey.NumPad0 + (code - 0x52)),
            0x5B or 0x5C => Some<KeyEquivalent>(ConsoleKey.NumPad8 + (code - 0x5B)),
            _ => None,
        };

    public static KeyModifiers Modifiers(ulong flags)
        => Seq((Bit: 17, Flag: KeyModifiers.Shift), (Bit: 18, Flag: KeyModifiers.Control), (Bit: 19, Flag: KeyModifiers.Option), (Bit: 20, Flag: KeyModifiers.Primary))
            .Fold(KeyModifiers.None, (held, modifier) => (flags & (1ul << modifier.Bit)) is 0ul ? held : held | modifier.Flag);

    private static KeyEquivalent Named(char struck)
        => struck switch {
            '\r' or '\u0003' => ConsoleKey.Enter,
            '\t' or '\u0019' => ConsoleKey.Tab,
            '\u001b' => ConsoleKey.Escape,
            ' ' => ConsoleKey.Spacebar,
            '\u007f' => ConsoleKey.Backspace,
            '\uf700' => ConsoleKey.UpArrow,
            '\uf701' => ConsoleKey.DownArrow,
            '\uf702' => ConsoleKey.LeftArrow,
            '\uf703' => ConsoleKey.RightArrow,
            >= '\uf704' and <= '\uf71b' => ConsoleKey.F1 + (struck - '\uf704'),
            '\uf727' => ConsoleKey.Insert,
            '\uf728' => ConsoleKey.Delete,
            '\uf729' => ConsoleKey.Home,
            '\uf72b' => ConsoleKey.End,
            '\uf72c' => ConsoleKey.PageUp,
            '\uf72d' => ConsoleKey.PageDown,
            '\uf735' => ConsoleKey.Applications,
            _ => struck,
        };
}
