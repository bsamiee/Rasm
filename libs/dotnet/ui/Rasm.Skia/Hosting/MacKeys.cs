using System.ComponentModel;
using Rasm.Skia.Input;

namespace Rasm.Skia.Hosting;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("What a key event of a Mac means, read from its numbers and text, so code without AppKit reads it by the same table")]
public static class MacKeys {
    private const ulong Shift = 1ul << 17;
    private const ulong Control = 1ul << 18;
    private const ulong Alternate = 1ul << 19;
    private const ulong Command = 1ul << 20;

    [Description("The key an event struck, from its key code, its modifierFlags, its charactersIgnoringModifiers and its characters(byApplyingModifiers:). The last is asked under Command, where a layout without Latin letters types them")]
    public static Option<(KeyEquivalent Key, KeyModifiers Modifiers)> Stroke(ushort code, ulong flags, string? plain, Func<ulong, string?> applying)
        => (Keypad(code) || Optional((flags & Command) is 0ul ? plain : applying(flags & (Command | Shift))).Bind(static typed => toSeq(typed).Head).Map(Named))
            .Map(key => (key, Modifiers(flags)));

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
        => Seq((Bit: Shift, Flag: KeyModifiers.Shift), (Bit: Control, Flag: KeyModifiers.Control), (Bit: Alternate, Flag: KeyModifiers.Option), (Bit: Command, Flag: KeyModifiers.Primary))
            .Filter(row => (flags & row.Bit) is not 0ul).Fold(KeyModifiers.None, static (held, row) => held | row.Flag);

    private static KeyEquivalent Named(char struck)
        => struck switch {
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
            _ => new KeyEquivalent(struck).Canonical,
        };
}
